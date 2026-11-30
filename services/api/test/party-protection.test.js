import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmdirSync, unlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createPartyProtection } from '../src/party-protection.js';

const PASSWORD = 'Test-event-password-2026';
const NEXT_PASSWORD = 'Changed-event-password-2026';
const WRONG = 'Incorrect-event-password';

function fixture(t, options = {}) {
  const directory = mkdtempSync(join(tmpdir(), 'event-q-party-test-'));
  const file = join(directory, 'party-protection.json');
  const instances = [];
  const create = extra => {
    const value = createPartyProtection({ file, ...options, ...extra });
    instances.push(value);
    return value;
  };
  const protection = create();
  t.after(() => {
    for (const instance of instances) instance.close();
    // This fixture creates only files, never subdirectories. Avoid recursive
    // removal of any computed Windows path during test cleanup.
    for (const name of readdirSync(directory)) unlinkSync(join(directory, name));
    rmdirSync(directory);
  });
  return { file, directory, protection, create };
}

test('unconfigured state is explicit; setup persists only scrypt data before activation', async t => {
  const { protection, file, directory } = fixture(t);
  assert.equal(protection.status().configured, false);
  assert.equal(protection.status().locked, false);
  assert.equal(protection.requireUnlocked(), undefined);
  assert.throws(() => protection.lock(), { code: 'PARTY_PROTECTION_NOT_CONFIGURED' });
  const events = [];
  protection.subscribe(value => events.push(value));
  assert.equal(await protection.configure(PASSWORD), undefined);
  const saved = readFileSync(file, 'utf8');
  assert.equal(saved.includes(PASSWORD), false);
  const value = JSON.parse(saved);
  assert.deepEqual(Object.keys(value).sort(), ['algorithm', 'hash', 'parameters', 'salt', 'version']);
  assert.equal(value.algorithm, 'scrypt');
  assert.deepEqual(value.parameters, { N: 32768, r: 8, p: 1, keyLength: 64 });
  assert.equal(Buffer.from(value.salt, 'base64url').length, 32);
  assert.equal(Buffer.from(value.hash, 'base64url').length, 64);
  assert.deepEqual(readdirSync(directory), ['party-protection.json']);
  assert.equal(events.length, 1);
  assert.equal(events[0].configured, true);
  assert.equal(events[0].locked, false);
  protection.lock();
  assert.equal(protection.status().locked, true);
  assert.throws(() => protection.requireUnlocked(), { status: 423, code: 'PARTY_PROTECTION_LOCKED' });
});

test('restart loads the credential locked, verifies passwords and returns no secret', async t => {
  const { protection, create } = fixture(t);
  await protection.configure(PASSWORD);
  const restarted = create();
  assert.equal(restarted.status().configured, true);
  assert.equal(restarted.status().locked, true);
  await assert.rejects(restarted.unlock(WRONG), { status: 401, code: 'PARTY_PASSWORD_INCORRECT' });
  assert.equal(restarted.status().locked, true);
  assert.equal(await restarted.unlock(PASSWORD), undefined);
  assert.equal(restarted.status().locked, false);
  assert.equal(restarted.requireUnlocked(), undefined);
  const publicValue = JSON.stringify(restarted.status());
  for (const secret of [PASSWORD, 'salt', 'hash', 'parameters']) assert.equal(publicValue.includes(secret), false);
});

test('password input is bounded by Unicode character count and UTF-8 bytes', async t => {
  const { protection } = fixture(t);
  for (const password of [null, 123, '', '1234567', 'x'.repeat(129), '😀'.repeat(33), '1234567\ud800', '1234567\0']) {
    await assert.rejects(protection.configure(password), { status: 400, code: 'INVALID_PARTY_PASSWORD' });
    assert.equal(protection.status().configured, false);
  }
  const unicodePassword = '😀'.repeat(8);
  await protection.configure(unicodePassword);
  protection.lock();
  await protection.unlock(unicodePassword);
  assert.equal(protection.status().locked, false);
});

test('wrong-password throttle is bounded and survives explicit locking', async t => {
  let timestamp = 100000;
  const { protection } = fixture(t, { now: () => timestamp, maxFailedAttempts: 2, retryWindowMs: 1000 });
  await protection.configure(PASSWORD);
  protection.lock();
  await assert.rejects(protection.unlock(WRONG), { code: 'PARTY_PASSWORD_INCORRECT' });
  await assert.rejects(protection.unlock(WRONG), { code: 'PARTY_PASSWORD_INCORRECT' });
  protection.lock();
  await assert.rejects(protection.unlock(PASSWORD), { status: 429, code: 'PARTY_PROTECTION_THROTTLED', retryAfter: 1 });
  assert.equal(protection.status().locked, true);
  timestamp += 1001;
  await protection.unlock(PASSWORD);
  assert.equal(protection.status().locked, false);
});

test('identical checks share one flight; another password cannot borrow its successful result', async t => {
  const { protection } = fixture(t);
  await protection.configure(PASSWORD);
  protection.lock();
  const first = protection.unlock(PASSWORD);
  const duplicate = protection.unlock(PASSWORD);
  assert.equal(first, duplicate);
  await assert.rejects(protection.unlock(WRONG), { code: 'PARTY_PROTECTION_BUSY', status: 429 });
  await first;
  assert.equal(protection.status().locked, false);
});

test('explicit lock invalidates an already-running successful password check', async t => {
  const { protection } = fixture(t);
  await protection.configure(PASSWORD);
  protection.lock();
  const pending = protection.unlock(PASSWORD);
  const rejected = assert.rejects(pending, { code: 'PARTY_PROTECTION_CHANGED', status: 423 });
  await Promise.resolve(); // Allow scrypt to begin before the explicit lock.
  protection.lock();
  await rejected;
  assert.equal(protection.status().locked, true);
});

test('unlock lease expires and notifies guards without requiring a browser action', async t => {
  let timestamp = 100000;
  const { protection } = fixture(t, { now: () => timestamp, unlockLeaseMs: 1000 });
  const events = [];
  protection.subscribe(value => events.push(value));
  await protection.configure(PASSWORD);
  protection.lock();
  await protection.unlock(PASSWORD);
  const initial = protection.status();
  assert.equal(initial.unlockedUntil, timestamp + 1000);
  timestamp += 1001;
  assert.throws(() => protection.requireUnlocked(), { code: 'PARTY_PROTECTION_LOCKED' });
  assert.equal(protection.status().unlockedUntil, null);
  assert.notEqual(protection.status().revision, initial.revision);
  assert.equal(events.at(-1).locked, true);
});

test('first setup remains unactivated until explicit lock; a later unlock uses the normal lease', async t => {
  let timestamp = 100000;
  const { protection } = fixture(t, { now: () => timestamp });
  await protection.configure(PASSWORD);
  assert.equal(protection.status().configured, true);
  assert.equal(protection.status().locked, false);
  assert.equal(protection.status().unlockedUntil, null);
  timestamp += 6 * 60 * 1000;
  assert.equal(protection.status().locked, false);
  protection.lock();
  assert.equal(protection.status().locked, true);
  await protection.unlock(PASSWORD);
  assert.equal(protection.status().unlockedUntil, timestamp + 5 * 60 * 1000);
  timestamp += 5 * 60 * 1000 + 1;
  assert.equal(protection.status().locked, true);
});

test('password changes require unlocked state and current password, then persist across restart', async t => {
  const { protection, file, create } = fixture(t);
  await protection.configure(PASSWORD);
  protection.lock();
  await assert.rejects(protection.configure(NEXT_PASSWORD, { currentPassword: PASSWORD }), { code: 'PARTY_PROTECTION_LOCKED' });
  await protection.unlock(PASSWORD);
  const before = readFileSync(file, 'utf8');
  await assert.rejects(protection.configure(NEXT_PASSWORD, { currentPassword: WRONG }), { code: 'PARTY_PASSWORD_INCORRECT' });
  assert.equal(readFileSync(file, 'utf8'), before);
  await protection.configure(NEXT_PASSWORD, { currentPassword: PASSWORD });
  const restarted = create();
  await assert.rejects(restarted.unlock(PASSWORD), { code: 'PARTY_PASSWORD_INCORRECT' });
  await restarted.unlock(NEXT_PASSWORD);
  assert.equal(restarted.status().locked, false);
});

test('locking during a password change prevents a late credential commit', async t => {
  const { protection, file } = fixture(t);
  await protection.configure(PASSWORD);
  const original = readFileSync(file, 'utf8');
  const pending = protection.configure(NEXT_PASSWORD, { currentPassword: PASSWORD });
  const rejected = assert.rejects(pending, { code: 'PARTY_PROTECTION_CHANGED', status: 423 });
  await Promise.resolve();
  protection.lock();
  await rejected;
  assert.equal(protection.status().locked, true);
  assert.equal(readFileSync(file, 'utf8'), original);
});

test('failed disk commit preserves the previous credential and guard', async t => {
  let failWrites = false;
  const { protection, create, file } = fixture(t, { writeImpl(path, value) {
    if (failWrites) throw new Error(PASSWORD + ' must never reach an API error');
    writeFileSync(path, JSON.stringify(value));
  } });
  await protection.configure(PASSWORD);
  const original = readFileSync(file, 'utf8');
  failWrites = true;
  await assert.rejects(protection.configure(NEXT_PASSWORD, { currentPassword: PASSWORD }), error => {
    assert.equal(error.code, 'PARTY_PROTECTION_STORAGE');
    assert.equal(error.message.includes(PASSWORD), false);
    return true;
  });
  assert.equal(protection.status().configured, true);
  assert.equal(protection.status().storageError, true);
  assert.equal(readFileSync(file, 'utf8'), original);
  protection.lock();
  await protection.unlock(PASSWORD);
  const restarted = create();
  assert.equal(restarted.status().locked, true);
  await assert.rejects(restarted.unlock(NEXT_PASSWORD), { code: 'PARTY_PASSWORD_INCORRECT' });
  await restarted.unlock(PASSWORD);
});

test('setup cannot activate a password that was not actually saved and verified', async t => {
  const { protection } = fixture(t, { writeImpl() {} });
  await assert.rejects(protection.configure(PASSWORD), { code: 'PARTY_PROTECTION_STORAGE' });
  assert.equal(protection.status().configured, false);
  assert.equal(protection.status().locked, false);
  assert.equal(protection.status().storageError, true);
});

test('malformed or oversized credential file fails closed and rejects attacker-chosen scrypt costs', async t => {
  const { protection, file } = fixture(t);
  await protection.configure(PASSWORD);
  const valid = JSON.parse(readFileSync(file, 'utf8'));
  for (const saved of [{ ...valid, parameters: { ...valid.parameters, N: 2 ** 30 } },
    { ...valid, password: PASSWORD }, { ...valid, hash: 'invalid' }, [], 'x'.repeat(5000)]) {
    writeFileSync(file, typeof saved === 'string' ? saved : JSON.stringify(saved));
    assert.throws(() => createPartyProtection({ file }), { code: 'PARTY_PROTECTION_STORAGE', status: 503 });
  }
});

test('closing locks the controller, cancels pending checks and isolates listener failures', async t => {
  const { protection } = fixture(t);
  const events = [];
  protection.subscribe(() => { throw new Error('UI listener failure'); });
  const unsubscribe = protection.subscribe(value => events.push(value));
  await protection.configure(PASSWORD);
  assert.equal(protection.status().locked, false);
  const pending = protection.unlock(PASSWORD);
  const rejected = assert.rejects(pending, { code: 'PARTY_PROTECTION_CLOSED' });
  await Promise.resolve();
  protection.close();
  await rejected;
  assert.equal(protection.status().locked, true);
  assert.equal(events.at(-1).locked, true);
  unsubscribe();
  await assert.rejects(protection.unlock(PASSWORD), { code: 'PARTY_PROTECTION_CLOSED' });
  assert.throws(() => protection.requireUnlocked(), { code: 'PARTY_PROTECTION_CLOSED' });
});
