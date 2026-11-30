import { createHmac, randomBytes, randomUUID, scrypt, timingSafeEqual } from 'node:crypto';
import { closeSync, fsyncSync, mkdirSync, openSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const DEFAULT_FILE = fileURLToPath(new URL('../../../.local/party-protection.json', import.meta.url));
const PARAMETERS = Object.freeze({ N: 32768, r: 8, p: 1, keyLength: 64 });
const MAX_FILE_BYTES = 4096;
const exact = (value, keys) => value !== null && typeof value === 'object' && !Array.isArray(value) &&
  Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const fail = (status, code, message, extra = {}) => Object.assign(new Error(message), { status, code, ...extra });
const storageFailure = () => fail(503, 'PARTY_PROTECTION_STORAGE', 'Das Schutzpasswort konnte nicht sicher gespeichert oder gelesen werden. Die bisherige Sperre bleibt erhalten.');
const changed = () => fail(423, 'PARTY_PROTECTION_CHANGED', 'Der Schutz wurde inzwischen gesperrt oder verändert. Bitte erneut entsperren.');

function validatePassword(password) {
  if (typeof password !== 'string' || password.length > 128 || !password.isWellFormed() ||
      password.includes('\0') || [...password].length < 8 || Buffer.byteLength(password, 'utf8') > 128) {
    throw fail(400, 'INVALID_PARTY_PASSWORD', 'Das Passwort muss mindestens 8 Zeichen und höchstens 128 UTF-8-Bytes lang sein.');
  }
}

function encodedBytes(value, length) {
  return typeof value === 'string' && /^[A-Za-z0-9_-]+$/.test(value) &&
    Buffer.from(value, 'base64url').length === length && Buffer.from(value, 'base64url').toString('base64url') === value;
}

function validateCredential(value) {
  if (!exact(value, ['version', 'algorithm', 'parameters', 'salt', 'hash']) || value.version !== 1 || value.algorithm !== 'scrypt' ||
      !exact(value.parameters, Object.keys(PARAMETERS)) || Object.keys(PARAMETERS).some(key => value.parameters[key] !== PARAMETERS[key]) ||
      !encodedBytes(value.salt, 32) || !encodedBytes(value.hash, PARAMETERS.keyLength)) throw storageFailure();
  return { version: 1, algorithm: 'scrypt', parameters: { ...PARAMETERS }, salt: value.salt, hash: value.hash };
}

function readCredential(file) {
  if (file === null) return null;
  try {
    const info = statSync(file);
    if (!info.isFile() || info.size > MAX_FILE_BYTES) throw storageFailure();
    return validateCredential(JSON.parse(readFileSync(file, 'utf8')));
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw storageFailure();
  }
}

/** Synchronous atomic commit; a failed replacement never clears the old guard. */
function atomicWrite(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  const temporary = file + '.' + randomUUID() + '.tmp';
  let descriptor;
  try {
    descriptor = openSync(temporary, 'wx', 0o600);
    writeFileSync(descriptor, JSON.stringify(value) + '\n', 'utf8');
    fsyncSync(descriptor);
    closeSync(descriptor);
    descriptor = undefined;
    renameSync(temporary, file);
  } finally {
    if (descriptor !== undefined) closeSync(descriptor);
    try { unlinkSync(temporary); } catch { /* Do not replace the original storage failure. */ }
  }
}

function derive(password, salt) {
  return new Promise((resolveHash, reject) => {
    scrypt(password, salt, PARAMETERS.keyLength, { N: PARAMETERS.N, r: PARAMETERS.r, p: PARAMETERS.p, maxmem: 64 * 1024 * 1024 },
      (error, hash) => error ? reject(fail(503, 'PARTY_PROTECTION_UNAVAILABLE', 'Das Schutzpasswort konnte nicht geprüft werden.')) : resolveHash(hash));
  });
}

/**
 * Local player protection state, separate from Spotify credentials and OS login.
 * The caller must authorize setup/change endpoints and enforce same-origin writes.
 * writeImpl is a synchronous atomic writer; file:null is for isolated tests only.
 */
export function createPartyProtection({
  file = DEFAULT_FILE,
  now = Date.now,
  writeImpl = atomicWrite,
  unlockLeaseMs = 5 * 60 * 1000,
  maxFailedAttempts = 5,
  retryWindowMs = 60 * 1000
} = {}) {
  if (!(file === null || typeof file === 'string' && file.length > 0) || typeof now !== 'function' || typeof writeImpl !== 'function' ||
      !Number.isInteger(unlockLeaseMs) || unlockLeaseMs < 1000 || unlockLeaseMs > 60 * 60 * 1000 ||
      !Number.isInteger(maxFailedAttempts) || maxFailedAttempts < 1 || maxFailedAttempts > 10 ||
      !Number.isInteger(retryWindowMs) || retryWindowMs < 1000 || retryWindowMs > 60 * 60 * 1000) throw new TypeError('Invalid party protection options.');
  const path = file === null ? null : resolve(file);
  let credential = readCredential(path);
  let locked = credential !== null; // Every configured process starts protected.
  let revision = randomUUID();
  let unlockedUntil = null;
  let storageError = false;
  let epoch = 0;
  let leaseTimer;
  let closed = false;
  let flight = null;
  let failedAt = [];
  let blockedUntil = 0;
  const flightKey = randomBytes(32);
  const listeners = new Set();
  const clock = () => {
    const value = now();
    if (!Number.isSafeInteger(value) || value < 0) throw new TypeError('Invalid party protection clock.');
    return value;
  };
  const publicStatus = () => Object.freeze({ configured: credential !== null, locked, revision, unlockedUntil, storageError });

  function emit() {
    const value = publicStatus();
    for (const listener of [...listeners]) {
      try { listener(value); } catch { /* A guard listener must not invalidate a committed state. */ }
    }
  }
  function clearTimer() {
    clearTimeout(leaseTimer);
    leaseTimer = undefined;
  }
  function applyLock() {
    const stateChanged = locked !== (credential !== null) || unlockedUntil !== null;
    epoch++;
    locked = credential !== null;
    unlockedUntil = null;
    clearTimer();
    if (stateChanged) { revision = randomUUID(); emit(); }
  }
  function expire() {
    if (credential && !locked && unlockedUntil !== null && clock() >= unlockedUntil) applyLock();
  }
  function requireOpen() {
    if (closed) throw fail(503, 'PARTY_PROTECTION_CLOSED', 'Der lokale Schutz wird beendet.');
    expire();
  }
  function requireUnlocked() {
    requireOpen();
    if (credential && locked) throw fail(423, 'PARTY_PROTECTION_LOCKED', 'Der Player-Schutz ist aktiv. Zuerst mit dem Schutzpasswort entsperren.');
  }
  function requireConfigured() {
    if (!credential) throw fail(409, 'PARTY_PROTECTION_NOT_CONFIGURED', 'Zuerst ein Schutzpasswort in der Einrichtung speichern.');
  }
  function checkEpoch(expected) {
    requireOpen();
    if (epoch !== expected) throw changed();
  }
  function checkThrottle() {
    const timestamp = clock();
    failedAt = failedAt.filter(value => timestamp - value < retryWindowMs);
    if (blockedUntil > timestamp) throw fail(429, 'PARTY_PROTECTION_THROTTLED', 'Zu viele fehlgeschlagene Versuche. Bitte kurz warten.',
      { retryAfter: Math.ceil((blockedUntil - timestamp) / 1000) });
  }
  function incorrectPassword() {
    const timestamp = clock();
    failedAt = failedAt.filter(value => timestamp - value < retryWindowMs);
    failedAt.push(timestamp);
    if (failedAt.length > maxFailedAttempts) failedAt.shift();
    if (failedAt.length >= maxFailedAttempts) blockedUntil = timestamp + retryWindowMs;
    throw fail(401, 'PARTY_PASSWORD_INCORRECT', 'Das Schutzpasswort ist nicht korrekt.');
  }
  async function verify(password, expected) {
    const hash = await derive(password, Buffer.from(credential.salt, 'base64url'));
    let matches;
    try { matches = timingSafeEqual(hash, Buffer.from(credential.hash, 'base64url')); }
    finally { hash.fill(0); }
    checkEpoch(expected);
    if (!matches) incorrectPassword();
  }
  function beginLease(withLease = true) {
    epoch++;
    locked = false;
    unlockedUntil = withLease ? clock() + unlockLeaseMs : null;
    failedAt = [];
    blockedUntil = 0;
    revision = randomUUID();
    clearTimer();
    if (withLease) scheduleRemainingLease();
    emit();
  }
  function scheduleRemainingLease() {
    clearTimer();
    if (unlockedUntil === null || locked || closed) return;
    leaseTimer = setTimeout(() => { if (!closed) { expire(); if (!locked) scheduleRemainingLease(); } }, Math.max(1, unlockedUntil - clock()));
    leaseTimer.unref();
  }
  function singleFlight(kind, inputs, operation) {
    const digest = createHmac('sha256', flightKey).update(JSON.stringify([kind, ...inputs])).digest();
    if (flight) {
      const same = flight.kind === kind && timingSafeEqual(digest, flight.digest);
      digest.fill(0);
      return same ? flight.promise : Promise.reject(fail(429, 'PARTY_PROTECTION_BUSY', 'Eine Passwortprüfung läuft bereits. Bitte kurz warten.', { retryAfter: 1 }));
    }
    const expected = epoch;
    const pending = { kind, digest, promise: null };
    pending.promise = Promise.resolve().then(() => { checkEpoch(expected); return operation(expected); }).finally(() => {
      if (flight === pending) flight = null;
      digest.fill(0);
    });
    flight = pending;
    return pending.promise;
  }
  function configure(password, { currentPassword } = {}) {
    try {
      requireUnlocked();
      validatePassword(password);
      if (credential) { validatePassword(currentPassword); checkThrottle(); }
    } catch (error) { return Promise.reject(error); }
    return singleFlight('configure', [password, currentPassword ?? null], async expected => {
      const firstConfiguration = credential === null;
      if (credential) await verify(currentPassword, expected);
      const salt = randomBytes(32);
      const hash = await derive(password, salt);
      const saved = { version: 1, algorithm: 'scrypt', parameters: { ...PARAMETERS }, salt: salt.toString('base64url'), hash: hash.toString('base64url') };
      hash.fill(0);
      salt.fill(0);
      checkEpoch(expected);
      if (path !== null) {
        try {
          const result = writeImpl(path, saved);
          if (result && typeof result.then === 'function') {
            Promise.resolve(result).catch(() => {});
            throw storageFailure();
          }
          const verified = readCredential(path);
          if (!verified || verified.salt !== saved.salt ||
              !timingSafeEqual(Buffer.from(verified.hash, 'base64url'), Buffer.from(saved.hash, 'base64url'))) throw storageFailure();
        } catch {
          storageError = true;
          revision = randomUUID();
          emit();
          throw storageFailure();
        }
      }
      // No listener/native guard can see a configured lock until the complete
      // credential has been atomically saved and read back successfully.
      credential = saved;
      storageError = false;
      // Saving a first password prepares the guard without activating it later
      // on a timer. The UI must explicitly call lock(); a restart still locks.
      beginLease(!firstConfiguration);
    });
  }
  function unlock(password) {
    try { requireOpen(); requireConfigured(); validatePassword(password); checkThrottle(); }
    catch (error) { return Promise.reject(error); }
    return singleFlight('unlock', [password], async expected => {
      await verify(password, expected);
      beginLease();
    });
  }
  return Object.freeze({
    configure, unlock, requireUnlocked,
    status() { if (!closed) expire(); return publicStatus(); },
    lock() { requireOpen(); requireConfigured(); applyLock(); },
    subscribe(listener) {
      if (typeof listener !== 'function' || closed) throw new TypeError('Invalid party protection listener.');
      if (listeners.size >= 64) throw new Error('Party protection listener limit reached.');
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    close() {
      if (closed) return;
      applyLock();
      closed = true;
      clearTimer();
      listeners.clear();
      flightKey.fill(0);
    }
  });
}
