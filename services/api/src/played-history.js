import { randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const defaultFile = fileURLToPath(new URL('../../../.local/played-history.json', import.meta.url));
const modes = ['demo', 'spotify'];
const MAX_PLAY_COUNT = 1000000;
const trackIdPattern = /^[A-Za-z0-9_-]{1,100}$/;
const uuidPattern = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const fail = (code, message, status = 503) => Object.assign(new Error(message), { status, code });
const exact = (value, keys) => value && typeof value === 'object' && !Array.isArray(value) &&
  Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const isoDate = value => typeof value === 'string' && value.length === 24 &&
  Number.isFinite(Date.parse(value)) && new Date(value).toISOString() === value;
const progress = value => Number.isInteger(value) && value >= 0 && value <= 86400000 ? value : null;

function atomicWrite(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  const temporary = file + '.' + randomUUID() + '.tmp';
  try {
    writeFileSync(temporary, JSON.stringify(value) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(temporary, file);
  } finally {
    try { unlinkSync(temporary); } catch (cause) { if (cause.code !== 'ENOENT') throw cause; }
  }
}

/** Evening-wide observations, separate from requests. No Spotify commands or polling. */
export function createPlayedHistory({ file = defaultFile, now = Date.now, maxTracks = 2000, writeImpl = atomicWrite } = {}) {
  if (typeof now !== 'function' || typeof writeImpl !== 'function' ||
      !Number.isInteger(maxTracks) || maxTracks < 1 || maxTracks > 2000) throw new TypeError('Invalid history options.');
  const timestamp = () => {
    const value = now();
    if (!Number.isFinite(value) || !Number.isFinite(new Date(value).getTime())) throw new TypeError('Invalid history clock.');
    return new Date(value).toISOString();
  };
  const empty = () => ({ eventId: randomUUID(), startedAt: timestamp(), revision: randomUUID(), items: [], current: null });
  let saved = { version: 2, modes: { demo: empty(), spotify: empty() } };
  const capacityErrors = new Set();
  let storageError = false;
  let dirty = false;
  let lastWriteAttempt = -Infinity;
  const validateBucket = (bucket, version) => {
    if (!exact(bucket, ['eventId', 'startedAt', 'revision', 'items', 'current']) ||
        typeof bucket.eventId !== 'string' || !uuidPattern.test(bucket.eventId) ||
        typeof bucket.revision !== 'string' || !uuidPattern.test(bucket.revision) ||
        !isoDate(bucket.startedAt) || !Array.isArray(bucket.items) || bucket.items.length > maxTracks) return false;
    const ids = new Set();
    for (const item of bucket.items) {
      if (!exact(item, version === 1 ? ['trackId', 'lastPlayedAt'] : ['trackId', 'lastPlayedAt', 'playCount', 'countIsMinimum']) ||
          typeof item.trackId !== 'string' || !trackIdPattern.test(item.trackId) ||
          !isoDate(item.lastPlayedAt) || Date.parse(item.lastPlayedAt) < Date.parse(bucket.startedAt) || ids.has(item.trackId) ||
          version === 2 && (!Number.isSafeInteger(item.playCount) || item.playCount < 1 || item.playCount > MAX_PLAY_COUNT ||
            typeof item.countIsMinimum !== 'boolean')) return false;
      ids.add(item.trackId);
    }
    const current = bucket.current;
    return current === null || exact(current, ['trackId', 'seenPlaying', 'progressMs']) &&
      typeof current.trackId === 'string' && trackIdPattern.test(current.trackId) && typeof current.seenPlaying === 'boolean' &&
      (current.progressMs === null || progress(current.progressMs) !== null) &&
      (!current.seenPlaying || ids.has(current.trackId));
  };
  if (file != null) {
    try {
      if (statSync(file).size > 1000000) throw new Error('History exceeds size limit');
      const stored = JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
      if (!exact(stored, ['version', 'modes']) || ![1, 2].includes(stored.version) ||
          !exact(stored.modes, modes) || !modes.every(mode => validateBucket(stored.modes[mode], stored.version))) throw new Error('Invalid history');
      // Version 1 retained the last play only. Preserve those protective marks
      // without inventing a total: one is a lower bound, not an exact count.
      // Keep the old file untouched until the next meaningful write or reset.
      saved = stored.version === 2 ? stored : { version: 2, modes: Object.fromEntries(modes.map(mode => [mode, {
        ...stored.modes[mode],
        items: stored.modes[mode].items.map(item => ({ ...item, playCount: 1, countIsMinimum: true }))
      }])) };
    } catch (cause) {
      if (cause.code !== 'ENOENT') throw new Error('Der gespeicherte Abendverlauf ist ungültig. Er wurde nicht zurückgesetzt.');
    }
  }
  const requireMode = mode => {
    if (!modes.includes(mode)) throw new TypeError('Invalid history mode.');
    return saved.modes[mode];
  };
  const flush = () => {
    if (!dirty) return false;
    const wasFailed = storageError;
    lastWriteAttempt = now();
    try {
      if (file != null) writeImpl(file, saved);
      dirty = false; storageError = false;
    } catch {
      storageError = true;
    }
    return storageError !== wasFailed;
  };
  const snapshot = mode => {
    const bucket = requireMode(mode);
    if (storageError) throw fail('HISTORY_UNAVAILABLE', 'Der Abendverlauf konnte nicht sicher gespeichert werden. Markierungen können unvollständig sein.');
    if (capacityErrors.has(mode)) throw fail('HISTORY_CAPACITY', 'Der Abendverlauf ist voll. Weitere Wiedergaben können nicht sicher erfasst werden.');
    return { mode, eventId: bucket.eventId, startedAt: bucket.startedAt, revision: bucket.revision,
      items: bucket.items.map(item => ({ ...item })), persistent: file != null };
  };
  return Object.freeze({
    snapshot,
    eventId: mode => requireMode(mode).eventId,
    observe(mode, state) {
      const bucket = requireMode(mode);
      const id = state?.currentlyPlaying?.id;
      let changed = false;
      if (typeof id === 'string' && trackIdPattern.test(id)) {
        const position = progress(state.progressMs);
        if (bucket.current?.trackId !== id) {
          bucket.current = { trackId: id, seenPlaying: false, progressMs: position };
        }
        const current = bucket.current;
        const restarted = current.seenPlaying && state.isPlaying === true && position !== null && position < 10000 &&
          current.progressMs !== null && current.progressMs - position >= 10000;
        if (state.isPlaying === true && (!current.seenPlaying || restarted)) {
          const previous = bucket.items.find(item => item.trackId === id);
          if (!previous && bucket.items.length >= maxTracks) {
            changed = !capacityErrors.has(mode);
            capacityErrors.add(mode);
          } else {
            const at = new Date(Math.max(Date.parse(timestamp()), Date.parse(bucket.startedAt),
              previous ? Date.parse(previous.lastPlayedAt) : 0)).toISOString();
            if (previous) {
              previous.lastPlayedAt = at;
              if (previous.playCount < MAX_PLAY_COUNT) previous.playCount++;
              else previous.countIsMinimum = true;
            } else {
              bucket.items.push({ trackId: id, lastPlayedAt: at, playCount: 1, countIsMinimum: false });
            }
            current.seenPlaying = true;
            bucket.revision = randomUUID(); dirty = true; changed = true;
          }
        }
        // Keep playing progress for restart detection; pause/resume alone is no new play.
        if (state.isPlaying === true) current.progressMs = position;
      }
      if (dirty && (changed || now() - lastWriteAttempt >= 10000)) changed = flush() || changed;
      return changed;
    },
    reset(mode, expectedEventId) {
      const bucket = requireMode(mode);
      if (expectedEventId !== bucket.eventId) throw fail('HISTORY_CONFLICT', 'Der Abend wurde inzwischen neu begonnen. Bitte den aktuellen Stand laden.', 409);
      const next = { version: 2, modes: { ...saved.modes, [mode]: empty() } };
      // A failed reset must never clear protective in-memory marks.
      try { if (file != null) writeImpl(file, next); }
      catch { throw fail('HISTORY_UNAVAILABLE', 'Der neue Abend konnte nicht gespeichert werden. Der bisherige Verlauf bleibt erhalten.'); }
      saved = next; capacityErrors.delete(mode); dirty = false; storageError = false;
      return snapshot(mode);
    }
  });
}
