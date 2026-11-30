import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import { basename, join, resolve, sep } from 'node:path';
import { tmpdir } from 'node:os';
import { createPlayedHistory } from '../src/played-history.js';
import { createApp } from '../src/app.js';

const a = 'A'.repeat(22), b = 'B'.repeat(22), c = 'C'.repeat(22);
const start = Date.parse('2026-11-14T22:59:00.000Z');
const track = id => ({ id, title: id[0], artist: 'Fixture', durationMs: 180000 });
const playback = (id, isPlaying = true, progressMs = 1000) => ({ currentlyPlaying: id ? track(id) : null, isPlaying, progressMs, device: null, timestamp: null });
const deferred = () => { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; };
async function temporary(t) {
  const folder = await mkdtemp(join(tmpdir(), 'event-q-history-test-'));
  t.after(async () => {
    const target = resolve(folder);
    if (!target.startsWith(resolve(tmpdir()) + sep) || !basename(target).startsWith('event-q-history-test-')) throw new Error('Unsafe history-test cleanup target');
    await rm(target, { recursive: true, force: true });
  });
  return folder;
}
async function fixture(t, options = {}) {
  const app = createApp(options);
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = 'http://127.0.0.1:' + app.address().port;
  const get = path => fetch(base + path).then(async response => ({ status: response.status, body: await response.json() }));
  const post = (path, body, headers = {}) => fetch(base + path, {
    method: 'POST', headers: { 'Content-Type': 'application/json', Origin: base, 'X-Event-Q-Organizer': '1', ...headers }, body: JSON.stringify(body)
  }).then(async response => ({ status: response.status, body: await response.json() }));
  return { base, get, post };
}
function provider(mode = 'spotify') {
  const writes = [];
  return { mode, writes, sample: playback(null, false, null),
    async playback() { return this.sample; },
    async search() { return [track(a), track(b)]; },
    async track(id) { return track(id); },
    async queue() { return { currentlyPlaying: track(a), items: [] }; },
    async add(id) { writes.push(id); return { id: 'receipt-' + writes.length, track: track(id), addedAt: new Date(start).toISOString() }; }
  };
}

test('only observed running playback marks a track; pause/resume and repeated samples keep its first time', () => {
  let time = start;
  const history = createPlayedHistory({ file: null, now: () => time });
  const eventId = history.eventId('spotify');
  assert.equal(history.observe('spotify', playback(a, false, 20000)), false);
  assert.deepEqual(history.snapshot('spotify').items, []);
  assert.equal(history.observe('spotify', playback(a, true, 21000)), true);
  const first = history.snapshot('spotify');
  assert.equal(first.items[0].lastPlayedAt, new Date(start).toISOString());
  time += 30000;
  assert.equal(history.observe('spotify', playback(a, true, 51000)), false);
  assert.equal(history.observe('spotify', playback(a, false, 51000)), false);
  time += 30000;
  assert.equal(history.observe('spotify', playback(a, true, 52000)), false);
  assert.equal(history.observe('spotify', playback(null, false, null)), false);
  assert.equal(history.observe('spotify', playback(a, true, 53000)), false);
  assert.deepEqual(history.snapshot('spotify'), first);
  assert.equal(history.eventId('spotify'), eventId);
});

test('returning to a played song or restarting the same ID updates last-play time, without marking paused-only songs', () => {
  let time = start;
  const history = createPlayedHistory({ file: null, now: () => time });
  history.observe('spotify', playback(a, true, 50000));
  time += 30000;
  history.observe('spotify', playback(b, true, 1000));
  time += 30000;
  history.observe('spotify', playback(a, true, 1000));
  assert.equal(history.snapshot('spotify').items.find(item => item.trackId === a).lastPlayedAt, new Date(time).toISOString());
  time += 50000;
  history.observe('spotify', playback(a, true, 51000));
  time += 1000;
  history.observe('spotify', playback(a, true, 5000));
  assert.equal(history.snapshot('spotify').items.find(item => item.trackId === a).lastPlayedAt, new Date(time).toISOString());
  const beforePause = history.snapshot('spotify');
  history.observe('spotify', playback(c, false, 0));
  assert.equal(history.snapshot('spotify').items.some(item => item.trackId === c), false);
  assert.deepEqual(history.snapshot('spotify').items, beforePause.items);
});

test('evening survives midnight and restart; persisted current occurrence avoids a spurious continuation timestamp', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start;
  const first = createPlayedHistory({ file, now: () => time });
  first.observe('spotify', playback(a));
  const saved = first.snapshot('spotify');
  time += 8 * 60 * 60 * 1000;
  first.observe('spotify', playback(a, true, 30000));
  const restored = createPlayedHistory({ file, now: () => time });
  assert.deepEqual(restored.snapshot('spotify'), saved);
  assert.equal(restored.observe('spotify', playback(a, true, 35000)), false);
  assert.deepEqual(restored.snapshot('spotify'), saved);
  assert.equal(saved.persistent, true);
  assert.deepEqual((await readdir(folder)), ['history.json']);
});

test('history persists only changes, isolates Demo, and new evening changes only its selected mode', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start, writes = 0;
  const history = createPlayedHistory({ file, now: () => time, writeImpl: () => { writes++; } });
  history.observe('spotify', playback(a));
  for (let i = 0; i < 20; i++) { time += 5000; history.observe('spotify', playback(a, true, i * 5000 + 1000)); }
  assert.equal(writes, 1);
  assert.deepEqual(history.snapshot('demo').items, []);
  history.observe('demo', playback(b));
  assert.equal(writes, 2);
  const live = history.snapshot('spotify'), demo = history.snapshot('demo');
  const next = history.reset('spotify', live.eventId);
  assert.equal(writes, 3);
  assert.notEqual(next.eventId, live.eventId); assert.deepEqual(next.items, []);
  assert.deepEqual(history.snapshot('demo'), demo);
  assert.throws(() => history.reset('spotify', live.eventId), cause => cause.code === 'HISTORY_CONFLICT');
});

test('corrupt, oversized, duplicate and coerced persisted IDs fail closed without replacing the saved file', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  const history = createPlayedHistory({ file, now: () => start });
  history.observe('spotify', playback(a));
  const valid = JSON.parse(await readFile(file, 'utf8'));
  for (const mutation of [
    value => { value.modes.spotify.items[0].trackId = 123; },
    value => { value.modes.spotify.items.push(value.modes.spotify.items[0]); },
    value => { value.modes.spotify.current.trackId = [a]; },
    value => { value.modes.spotify.eventId = [value.modes.spotify.eventId]; },
    value => { value.modes.spotify.items[0].lastPlayedAt = 'yesterday'; },
    value => { value.token = 'should-not-be-accepted'; }
  ]) {
    const invalid = structuredClone(valid); mutation(invalid);
    const content = JSON.stringify(invalid); await writeFile(file, content);
    assert.throws(() => createPlayedHistory({ file }), /ungültig/);
    assert.equal(await readFile(file, 'utf8'), content);
  }
  await writeFile(file, 'x'.repeat(1000001));
  assert.throws(() => createPlayedHistory({ file }), /ungültig/);
});

test('failed observation storage is visible and retried conservatively without losing the first timestamp', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start, attempts = 0, broken = true;
  const history = createPlayedHistory({ file, now: () => time, writeImpl: () => { attempts++; if (broken) throw new Error('disk unavailable'); } });
  assert.equal(history.observe('spotify', playback(a)), true);
  assert.throws(() => history.snapshot('spotify'), cause => cause.code === 'HISTORY_UNAVAILABLE');
  time += 5000; history.observe('spotify', playback(a, true, 6000)); assert.equal(attempts, 1);
  broken = false; time += 5000;
  assert.equal(history.observe('spotify', playback(a, true, 11000)), true);
  assert.equal(attempts, 2);
  assert.equal(history.snapshot('spotify').items[0].lastPlayedAt, new Date(start).toISOString());
});

test('failed reset retains the previous event and protective marks; capacity never silently evicts', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let broken = false;
  const history = createPlayedHistory({ file, maxTracks: 2, now: () => start, writeImpl: () => { if (broken) throw new Error('disk full'); } });
  history.observe('spotify', playback(a));
  const before = history.snapshot('spotify'); broken = true;
  assert.throws(() => history.reset('spotify', before.eventId), cause => cause.code === 'HISTORY_UNAVAILABLE');
  assert.deepEqual(history.snapshot('spotify'), before);
  broken = false; history.observe('spotify', playback(b)); history.observe('spotify', playback(c));
  assert.throws(() => history.snapshot('spotify'), cause => cause.code === 'HISTORY_CAPACITY');
  assert.deepEqual(history.reset('spotify', before.eventId).items, []);
});

test('search, queue acknowledgments, planning and paused playback do not imply a played song', async t => {
  const live = provider(); const f = await fixture(t, { provider: live });
  await f.get('/api/tracks?q=fixture'); await f.get('/api/queue');
  const response = await fetch(f.base + '/api/queue', { method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': 'native-request' }, body: JSON.stringify({ trackId: a }) });
  assert.equal(response.status, 201);
  assert.equal((await f.post('/api/plan', { trackId: b }, { 'Idempotency-Key': 'planning-request' })).status, 201);
  live.sample = playback(a, false, 20000); assert.equal((await f.get('/api/playback')).status, 200);
  assert.deepEqual((await f.get('/api/history')).body.items, []);
  live.sample = playback(a, true, 20000); assert.equal((await f.get('/api/playback')).status, 200);
  assert.deepEqual((await f.get('/api/history')).body.items.map(item => item.trackId), [a]);
  assert.deepEqual(live.writes, [a]);
});

test('an older concurrent playback response cannot overwrite the newer observed track', async t => {
  const firstEntered = deferred(), secondEntered = deferred(), first = deferred(), second = deferred();
  let calls = 0;
  const live = provider();
  live.playback = () => { calls++; if (calls === 1) { firstEntered.resolve(); return first.promise; } secondEntered.resolve(); return second.promise; };
  const f = await fixture(t, { provider: live });
  const older = f.get('/api/playback'); await firstEntered.promise;
  const newer = f.get('/api/playback'); await secondEntered.promise;
  second.resolve(playback(b)); await newer;
  first.resolve(playback(a)); await older;
  assert.deepEqual((await f.get('/api/history')).body.items.map(item => item.trackId), [b]);
  assert.equal(calls, 2);
});

test('an in-flight pre-reset observation cannot repopulate the new evening', async t => {
  const entered = deferred(), result = deferred();
  const live = provider('demo'); live.playback = () => { entered.resolve(); return result.promise; };
  const f = await fixture(t, { provider: live });
  const before = (await f.get('/api/history')).body;
  const pending = f.get('/api/playback'); await entered.promise;
  const reset = await f.post('/api/history/reset', { eventId: before.eventId });
  assert.equal(reset.status, 200);
  result.resolve(playback(a)); await pending;
  const history = (await f.get('/api/history')).body;
  assert.notEqual(history.eventId, before.eventId); assert.deepEqual(history.items, []);
  live.sample = playback(a); live.playback = async () => live.sample;
  await f.get('/api/playback');
  assert.deepEqual((await f.get('/api/history')).body.items.map(item => item.trackId), [a]);
});

test('old account responses are ignored, while event-wide Spotify history survives reauthentication', async t => {
  const entered = deferred(), result = deferred();
  const live = provider(); live.sample = playback(a);
  const spotify = { generation: 1, provider: live };
  const f = await fixture(t, { spotify });
  await f.get('/api/playback'); const before = (await f.get('/api/history')).body;
  live.playback = () => { entered.resolve(); return result.promise; };
  const pending = f.get('/api/playback'); await entered.promise;
  const replacement = provider(); replacement.sample = playback(b);
  spotify.provider = replacement; spotify.generation++;
  await f.get('/api/playback'); result.resolve(playback(c)); await pending;
  const history = (await f.get('/api/history')).body;
  assert.equal(history.eventId, before.eventId); assert.deepEqual(history.items.map(item => item.trackId), [a, b]);
});

test('new-evening reset is same-origin, owner-enforced and idempotent by expected event, without queue/player mutations', async t => {
  const live = provider('demo'); live.sample = playback(a);
  const f = await fixture(t, { provider: live });
  await f.get('/api/playback'); const before = (await f.get('/api/history')).body;
  assert.equal((await f.post('/api/history/reset', { eventId: before.eventId }, { Origin: 'https://foreign.example' })).status, 403);
  assert.equal((await f.post('/api/history/reset', { eventId: before.eventId }, { 'X-Event-Q-Organizer': '0' })).status, 403);
  assert.equal((await f.post('/api/history/reset', { eventId: before.eventId, other: 1 })).status, 400);
  const reset = await f.post('/api/history/reset', { eventId: before.eventId });
  assert.equal(reset.status, 200); assert.deepEqual(reset.body.items, []);
  assert.equal((await f.post('/api/history/reset', { eventId: before.eventId })).body.error.code, 'HISTORY_CONFLICT');
  assert.deepEqual(live.writes, []);
  const secured = provider();
  const spotify = { generation: 1, provider: secured, auth: { requireOwner(req) { if (req.headers.cookie !== 'fixture-owner=yes') throw Object.assign(new Error('Owner required'), { status: 401, code: 'ORGANIZER_REQUIRED' }); } } };
  const owner = await fixture(t, { spotify }); const event = (await owner.get('/api/history')).body.eventId;
  assert.equal((await owner.post('/api/history/reset', { eventId: event })).status, 401);
  assert.equal((await owner.post('/api/history/reset', { eventId: event }, { Cookie: 'fixture-owner=yes' })).status, 200);
  assert.deepEqual(secured.writes, []);
});

test('history storage trouble does not interrupt playback reads and still supplies reset recovery metadata', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let broken = true;
  const history = createPlayedHistory({ file, now: () => start, writeImpl: () => { if (broken) throw new Error('write failed'); } });
  const live = provider('demo'); live.sample = playback(a);
  const f = await fixture(t, { provider: live, playedHistory: history });
  const played = await f.get('/api/playback'); assert.equal(played.status, 200); assert.equal(played.body.isPlaying, true);
  const unavailable = await f.get('/api/history'); assert.equal(unavailable.status, 503); assert.equal(unavailable.body.error.code, 'HISTORY_UNAVAILABLE');
  assert.equal(unavailable.body.error.eventId, history.eventId('demo'));
  broken = false;
  assert.equal((await f.post('/api/history/reset', { eventId: unavailable.body.error.eventId })).status, 200);
  assert.deepEqual((await f.get('/api/history')).body.items, []);
});

test('organizer exposes explicit evening controls and confirmation without unsafe HTML insertion', async t => {
  const f = await fixture(t);
  const page = await fetch(f.base + '/organizer').then(response => response.text());
  const script = await fetch(f.base + '/organizer.js').then(response => response.text());
  assert.match(page, /5 · Abendverlauf/); assert.match(page, /Erfasst nur, solange Event-Q geöffnet ist/);
  assert.match(page, /Neuen Abend beginnen/); assert.match(script, /if \(!confirm\(/);
  assert.match(script, /eventId: expectedEvent/); assert.doesNotMatch(script, /innerHTML/);
});

test('play counts advance once per observed occurrence, never for polls, requests or pause/resume', () => {
  let time = start;
  const history = createPlayedHistory({ file: null, now: () => time });
  history.observe('spotify', playback(a, false, 1000));
  assert.deepEqual(history.snapshot('spotify').items, []);
  history.observe('spotify', playback(a, true, 1000));
  const item = id => history.snapshot('spotify').items.find(entry => entry.trackId === id);
  assert.equal(item(a).playCount, 1); assert.equal(item(a).countIsMinimum, false);
  for (let i = 0; i < 10; i++) {
    time += 5000;
    history.observe('spotify', playback(a, true, 6000 + i * 5000));
  }
  history.observe('spotify', playback(a, false, 51000));
  time += 5000; history.observe('spotify', playback(a, true, 52000));
  history.observe('spotify', playback(null, false, null));
  assert.equal(item(a).playCount, 1);
  time += 5000; history.observe('spotify', playback(b));
  time += 5000; history.observe('spotify', playback(a));
  assert.equal(item(a).playCount, 2); assert.equal(item(b).playCount, 1);
  assert.equal(item(a).lastPlayedAt, new Date(time).toISOString());
  history.observe('spotify', playback(a, true, 50000));
  time += 5000; history.observe('spotify', playback(a, true, 2000));
  assert.equal(item(a).playCount, 3);
  history.observe('spotify', playback(a, true, 2000));
  history.observe('spotify', playback(a, false, 2000));
  history.observe('spotify', playback(a, true, 3000));
  assert.equal(item(a).playCount, 3); assert.equal(item(a).countIsMinimum, false);
});

test('version 2 counts survive restart without recounting a continued occurrence', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start;
  const history = createPlayedHistory({ file, now: () => time });
  history.observe('spotify', playback(a));
  time += 1000; history.observe('spotify', playback(b));
  time += 1000; history.observe('spotify', playback(a));
  const before = history.snapshot('spotify');
  assert.equal(JSON.parse(await readFile(file, 'utf8')).version, 2);
  const restored = createPlayedHistory({ file, now: () => time });
  assert.deepEqual(restored.snapshot('spotify'), before);
  time += 1000;
  assert.equal(restored.observe('spotify', playback(a, true, 6000)), false);
  assert.equal(restored.snapshot('spotify').items.find(item => item.trackId === a).playCount, 2);
  time += 1000; restored.observe('spotify', playback(b));
  time += 1000; restored.observe('spotify', playback(a));
  const after = createPlayedHistory({ file, now: () => time }).snapshot('spotify');
  assert.equal(after.items.find(item => item.trackId === a).playCount, 3);
  assert.equal(after.items.find(item => item.trackId === a).countIsMinimum, false);
  assert.deepEqual(await readdir(folder), ['history.json']);
});

test('version 1 migration preserves times and current occurrence and exposes honest minimum counts until a new evening', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start;
  const seed = createPlayedHistory({ file, now: () => time });
  seed.observe('demo', playback(c));
  seed.observe('spotify', playback(a));
  time += 1000; seed.observe('spotify', playback(b));
  time += 1000; seed.observe('spotify', playback(a));
  const legacy = JSON.parse(await readFile(file, 'utf8'));
  legacy.version = 1;
  for (const mode of ['demo', 'spotify']) {
    legacy.modes[mode].items = legacy.modes[mode].items.map(({ trackId, lastPlayedAt }) => ({ trackId, lastPlayedAt }));
  }
  const legacyContent = JSON.stringify(legacy);
  await writeFile(file, legacyContent);
  const migrated = createPlayedHistory({ file, now: () => time });
  const before = migrated.snapshot('spotify');
  assert.equal(before.eventId, legacy.modes.spotify.eventId);
  assert.equal(before.startedAt, legacy.modes.spotify.startedAt);
  assert.deepEqual(before.items.map(({ trackId, lastPlayedAt }) => ({ trackId, lastPlayedAt })), legacy.modes.spotify.items);
  assert.ok(before.items.every(item => item.playCount === 1 && item.countIsMinimum));
  assert.equal(await readFile(file, 'utf8'), legacyContent);
  time += 1000;
  assert.equal(migrated.observe('spotify', playback(a, true, 6000)), false);
  assert.equal(await readFile(file, 'utf8'), legacyContent);
  time += 1000; migrated.observe('spotify', playback(b));
  time += 1000; migrated.observe('spotify', playback(a));
  const upgraded = JSON.parse(await readFile(file, 'utf8'));
  assert.equal(upgraded.version, 2);
  const repeated = migrated.snapshot('spotify').items.find(item => item.trackId === a);
  assert.equal(repeated.playCount, 2); assert.equal(repeated.countIsMinimum, true);
  assert.equal(repeated.lastPlayedAt, new Date(time).toISOString());
  const oldDemo = migrated.snapshot('demo');
  migrated.reset('spotify', before.eventId);
  time += 1000; migrated.observe('spotify', playback(a));
  assert.deepEqual(migrated.snapshot('demo'), oldDemo);
  const fresh = migrated.snapshot('spotify').items[0];
  assert.equal(fresh.playCount, 1); assert.equal(fresh.countIsMinimum, false);
});

test('stored play counts and minimum flags require strict bounded version 2 values', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  const seed = createPlayedHistory({ file, now: () => start }); seed.observe('spotify', playback(a));
  const valid = JSON.parse(await readFile(file, 'utf8'));
  const mutations = [
    ...[0, -1, 1.5, '2', null, 1000001, Number.MAX_SAFE_INTEGER + 1].map(value => stored => { stored.modes.spotify.items[0].playCount = value; }),
    stored => { stored.modes.spotify.items[0].countIsMinimum = 'false'; },
    stored => { delete stored.modes.spotify.items[0].countIsMinimum; },
    stored => { delete stored.modes.spotify.items[0].playCount; },
    stored => { stored.version = '2'; },
    stored => { stored.version = 3; },
    stored => { stored.version = 1; }
  ];
  for (const mutate of mutations) {
    const invalid = structuredClone(valid); mutate(invalid);
    const content = JSON.stringify(invalid); await writeFile(file, content);
    assert.throws(() => createPlayedHistory({ file }), /ungültig/);
    assert.equal(await readFile(file, 'utf8'), content);
  }
});

test('the bounded counter saturates honestly instead of overflowing or claiming an exact total', async t => {
  const folder = await temporary(t), file = join(folder, 'history.json');
  let time = start;
  const seed = createPlayedHistory({ file, now: () => time }); seed.observe('spotify', playback(a));
  const stored = JSON.parse(await readFile(file, 'utf8'));
  stored.modes.spotify.items[0].playCount = 1000000;
  await writeFile(file, JSON.stringify(stored));
  const history = createPlayedHistory({ file, now: () => time });
  time += 1000; history.observe('spotify', playback(b));
  time += 1000; history.observe('spotify', playback(a));
  const capped = history.snapshot('spotify').items.find(item => item.trackId === a);
  assert.equal(capped.playCount, 1000000); assert.equal(capped.countIsMinimum, true);
  assert.equal(capped.lastPlayedAt, new Date(time).toISOString());
  history.observe('spotify', playback(a, true, 2000));
  const restored = createPlayedHistory({ file, now: () => time }).snapshot('spotify').items.find(item => item.trackId === a);
  assert.deepEqual(restored, capped);
});
