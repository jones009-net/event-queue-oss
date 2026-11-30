import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';

const a = 'A'.repeat(22), b = 'B'.repeat(22);
const track = id => ({ id, title: id[0], artist: 'Fixture', durationMs: 200000 });
const removal = { entryId: 'native:second/occurrence', revision: 'native:revision/1' };
async function fixture(t, options = {}) {
  const app = createApp({ queueSettleDelaysMs: [], ...options });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = 'http://127.0.0.1:' + app.address().port;
  const post = (path, body, key = 'native-change-request', headers = {}) => fetch(base + path, {
    method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key, ...headers }, body: JSON.stringify(body)
  });
  return { base, post };
}

test('remove addresses one actual occurrence, keeps playing song and invalidates cached queue once', async t => {
  let edits = 0, reads = 0;
  let ids = ['native:first/occurrence', removal.entryId];
  const provider = {
    mode: 'spotify', queueSource: 'native-queue',
    async queue() { reads++; return { currentlyPlaying: track(b), items: ids.map(id => ({ id, track: track(a) })) }; },
    async remove(body) { assert.deepEqual(body, removal); edits++; ids = ids.filter(id => id !== body.entryId); },
    async move() { throw new Error('Must not move'); }
  };
  const f = await fixture(t, { provider, queueCacheMs: 10000 });
  await fetch(f.base + '/api/queue');
  const replies = await Promise.all(Array.from({ length: 8 }, () => f.post('/api/queue/remove', removal)));
  assert.deepEqual(replies.map(r => r.status), Array(8).fill(200));
  const bodies = await Promise.all(replies.map(r => r.json()));
  assert.equal(bodies.filter(body => !body.replayed).length, 1);
  assert.equal(edits, 1);
  const state = await fetch(f.base + '/api/queue').then(r => r.json());
  assert.equal(reads, 2);
  assert.deepEqual(state.items.map(item => item.id), ['native:first/occurrence']);
  assert.equal(state.currentlyPlaying.id, b);
  // A shared key cannot silently replay a different kind of edit.
  assert.equal((await f.post('/api/queue/move', { ...removal, beforeId: null })).status, 409);
});

test('remove rejects malformed/stale/unsupported changes and foreign origins before dispatch', async t => {
  let calls = 0;
  const provider = { mode: 'spotify', async remove() { calls++; throw Object.assign(new Error('Stale'), { status: 409, code: 'QUEUE_CONFLICT' }); } };
  const f = await fixture(t, { provider });
  for (const body of [{ ...removal, beforeId: null }, { ...removal, entryId: '\n' }, { ...removal, revision: 'x'.repeat(513) }, {}]) {
    assert.equal((await f.post('/api/queue/remove', body)).status, 400);
  }
  assert.equal((await f.post('/api/queue/remove', removal, 'origin-rejection', { Origin: 'https://other.example' })).status, 403);
  assert.equal(calls, 0);
  const rejected = await f.post('/api/queue/remove', removal);
  assert.equal(rejected.status, 409);
  assert.equal((await rejected.json()).error.code, 'QUEUE_CONFLICT');
  delete provider.remove;
  assert.equal((await f.post('/api/queue/remove', removal)).status, 501);
});

test('ambiguous remove stays unknown over transport reconnect and is not sent again', async t => {
  let calls = 0;
  const provider = { mode: 'spotify', queueSource: 'native-queue', async remove() {
    calls++; connection.generation = '1:2';
    throw Object.assign(new Error('Reply lost'), { status: 503, code: 'BRIDGE_DELIVERY_UNKNOWN', deliveryUnknown: true });
  } };
  const connection = { provider, generation: '1:1', requestGeneration: 1 };
  const f = await fixture(t, { spotify: connection });
  for (let i = 0; i < 2; i++) {
    const r = await f.post('/api/queue/remove', removal);
    assert.equal(r.status, 503);
    assert.equal((await r.json()).error.deliveryUnknown, true);
    connection.generation = '1:3';
  }
  assert.equal(calls, 1);
});

test('connection change after remove acknowledgement is unknown and memoized', async t => {
  let calls = 0;
  const provider = { mode: 'spotify', async remove() { calls++; connection.generation++; } };
  const connection = { provider, generation: 1, requestGeneration: 1 };
  const f = await fixture(t, { spotify: connection });
  for (let i = 0; i < 2; i++) {
    const r = await f.post('/api/queue/remove', removal);
    assert.equal(r.status, 409);
    assert.equal((await r.json()).error.deliveryUnknown, true);
  }
  assert.equal(calls, 1);
});

test('song radio is a paginated in-window read without queue or playback commands', async t => {
  const reads = [];
  const provider = { mode: 'spotify', async radio(id, { offset }) {
    reads.push([id, offset]);
    return { seedTrackId: id, title: 'Real radio fixture', items: [track(b)], nextOffset: offset === 0 ? 50 : null };
  }, async add() { throw new Error('Radio must not enqueue'); }, async playback() { throw new Error('Radio must not start or change playback'); } };
  const f = await fixture(t, { provider });
  for (const offset of [0, 50]) {
    const r = await fetch(f.base + `/api/tracks/${a}/radio?offset=${offset}`);
    assert.equal(r.status, 200);
    const value = await r.json();
    assert.equal(value.mode, 'spotify'); assert.equal(value.seedTrackId, a);
    assert.equal(value.items[0].id, b);
  }
  assert.deepEqual(reads, [[a, 0], [a, 50]]);
  for (const query of ['offset=-1', 'offset=100001', 'offset=0&offset=50', 'offset=0.2']) {
    assert.equal((await fetch(f.base + `/api/tracks/${a}/radio?${query}`)).status, 400);
  }
  assert.equal((await fetch(f.base + '/api/tracks/bad%20id/radio')).status, 400);
  assert.equal(reads.length, 2);
  delete provider.radio;
  assert.equal((await fetch(f.base + `/api/tracks/${a}/radio`)).status, 501);
});

test('radio cannot return a prior-account result after connection change', async t => {
  let release, started;
  const began = new Promise(resolve => { started = resolve; });
  const provider = { mode: 'spotify', async radio() { started(); return new Promise(resolve => { release = resolve; }); } };
  const connection = { provider, generation: 1 };
  const f = await fixture(t, { spotify: connection });
  const reply = fetch(f.base + `/api/tracks/${a}/radio`);
  await began;
  connection.generation++;
  release({ seedTrackId: a, title: 'Old account', items: [track(b)], nextOffset: null });
  const result = await reply;
  assert.equal(result.status, 409);
  assert.equal((await result.json()).error.code, 'CONNECTION_CHANGED');
});

test('native duplicate policy reaches the authoritative boundary after remove/move instead of stale request memory', async t => {
  let tail = null, sequence = 0;
  const flags = [];
  const provider = {
    mode: 'spotify', queueSource: 'native-queue',
    async add(id, policy) {
      flags.push(policy.preventConsecutiveDuplicates);
      if (policy.preventConsecutiveDuplicates && id === tail) throw Object.assign(new Error('Adjacent duplicate'), { status: 409, code: 'CONSECUTIVE_DUPLICATE' });
      tail = id; return { id: 'native-' + ++sequence, track: track(id) };
    },
    async remove() { tail = null; }
  };
  const f = await fixture(t, { provider });
  const add = key => f.post('/api/queue', { trackId: a }, key);
  const parallel = await Promise.all([add('first-native-add'), add('double-native-add')]);
  assert.deepEqual(parallel.map(r => r.status).sort((a, b) => a - b), [201, 409]);
  assert.equal(sequence, 1);
  assert.equal((await f.post('/api/queue/remove', removal)).status, 200);
  assert.equal((await add('after-removal-add')).status, 201);
  assert.deepEqual(flags, [true, true, true]);
});
