import test from 'node:test';
import assert from 'node:assert/strict';
import { request } from 'node:http';
import { createApp } from '../src/app.js';

const track = { id: 'same-song', title: 'Same song', artist: 'Test', durationMs: 200000 };
const change = { entryId: 'spotify:uid/second', beforeId: 'spotify:uid/first', revision: 'native:revision/1' };
async function fixture(t, { move, spotify, queueChanges } = {}) {
  let calls = 0;
  let reads = 0;
  let order = ['spotify:uid/first', 'spotify:uid/second'];
  const provider = {
    mode: 'spotify', queueSource: 'native-queue',
    async queue() { reads++; return { revision: 'native:revision/1', capabilities: { reorder: true, source: this.queueSource }, currentlyPlaying: track, items: order.map(id => ({ id, track, addedAt: null })) }; },
    async move(body) { calls++; if (move) return move(body); order = [body.entryId, body.beforeId]; }
  };
  const app = createApp({ provider, spotify: spotify?.(provider), queueChanges, queueCacheMs: 10000, queueSettleDelaysMs: [] });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = `http://127.0.0.1:${app.address().port}`;
  const post = (key = 'move-request-1', body = change, headers = {}) => fetch(base + '/api/queue/move', {
    method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key, ...headers }, body: JSON.stringify(body)
  });
  return { app, base, post, provider, get calls() { return calls; }, get reads() { return reads; } };
}

test('native queue moves the addressed occurrence once across parallel retries', async t => {
  const f = await fixture(t);
  const replies = await Promise.all(Array.from({ length: 6 }, () => f.post()));
  assert.deepEqual(replies.map(r => r.status), [200, 200, 200, 200, 200, 200]);
  assert.equal(f.calls, 1);
  const states = await Promise.all(replies.map(r => r.json()));
  assert.equal(states.filter(s => !s.replayed).length, 1);
  const state = await fetch(f.base + '/api/queue').then(r => r.json());
  assert.deepEqual(state.items.map(item => item.id), [change.entryId, change.beforeId]);
  assert.equal(state.currentlyPlaying.id, track.id);
  assert.equal((await f.post('move-request-1', { ...change, beforeId: null })).status, 409);
});

test('ambiguous dispatched move is remembered and never automatically dispatched twice', async t => {
  const f = await fixture(t, { move() { throw Object.assign(new Error('Ergebnis unklar.'), { status: 503, code: 'BRIDGE_RESULT_UNKNOWN', deliveryUnknown: true }); } });
  for (let i = 0; i < 2; i++) {
    const response = await f.post();
    assert.equal(response.status, 503);
    assert.equal((await response.json()).error.deliveryUnknown, true);
  }
  assert.equal(f.calls, 1);
});

test('native reorder rejects invalid bodies, foreign origins and unsupported providers', async t => {
  const f = await fixture(t);
  assert.equal((await f.post('move-request-2', { ...change, action: 'play' })).status, 400);
  assert.equal((await f.post('move-request-2', { ...change, entryId: '\n' })).status, 400);
  assert.equal((await f.post('move-request-2', { ...change, revision: 'x'.repeat(513) })).status, 400);
  assert.equal((await f.post('move-request-2', change, { Origin: 'https://example.org' })).status, 403);
  const badHostStatus = await new Promise((resolve, reject) => {
    const req = request(f.base + '/api/queue/move', { method: 'POST', headers: { Host: 'example.org' } }, res => { res.resume(); resolve(res.statusCode); });
    req.on('error', reject); req.end();
  });
  assert.equal(badHostStatus, 403);
  assert.equal(f.calls, 0);
  delete f.provider.move;
  assert.equal((await f.post()).status, 501);
});

test('bridge mode forbids a second planning queue even when the bridge is offline', async t => {
  const f = await fixture(t);
  const plan = await fetch(f.base + '/api/plan').then(r => r.json());
  assert.equal(plan.disabled, true);
  assert.deepEqual(plan.items, []);
  for (const path of ['/api/plan', '/api/plan/move', '/api/plan/remove', '/api/plan/send']) {
    const response = await fetch(f.base + path, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{}' });
    assert.equal(response.status, 409);
    assert.equal((await response.json()).error.code, 'NATIVE_QUEUE_ONLY');
  }
});

test('native queue events invalidate the cache without idle provider reads', async t => {
  let notify;
  let disposed = false;
  const f = await fixture(t, { queueChanges: { subscribe(fn) { notify = fn; return () => { disposed = true; }; } } });
  await fetch(f.base + '/api/queue');
  await fetch(f.base + '/api/queue');
  assert.equal(f.reads, 1);
  notify();
  assert.equal(f.reads, 1);
  await fetch(f.base + '/api/queue');
  assert.equal(f.reads, 2);
  f.app.close();
  assert.equal(disposed, true);
});

test('connection replacement after dispatch reports unknown instead of confirmed', async t => {
  let connection;
  const f = await fixture(t, {
    spotify(provider) { connection = { provider, generation: 1 }; return connection; },
    move() { connection.generation++; }
  });
  const response = await f.post();
  assert.equal(response.status, 409);
  const body = await response.json();
  assert.equal(body.error.deliveryUnknown, true);
  assert.equal(f.calls, 1);
});

test('transport reconnect never gives an ambiguous add or move a fresh idempotency scope', async t => {
  let connection;
  const f = await fixture(t, {
    spotify(provider) { connection = { provider, generation: '1:1', requestGeneration: 1 }; return connection; },
    move() { connection.generation = '1:2'; throw Object.assign(new Error('Lost reply'), { status: 503, deliveryUnknown: true }); }
  });
  assert.equal((await f.post()).status, 503);
  connection.generation = '1:3';
  const repeatedMove = await f.post();
  assert.equal(repeatedMove.status, 503);
  assert.equal((await repeatedMove.json()).error.deliveryUnknown, true);
  assert.equal(f.calls, 1);
  let additions = 0;
  f.provider.add = async () => {
    additions++;
    connection.generation = '1:4';
    // The mutation may even return a success snapshot before the connection fence.
    return { id: 'native-added-uid', track, addedAt: new Date().toISOString() };
  };
  const add = () => fetch(f.base + '/api/queue', { method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': 'add-reconnect-key' }, body: JSON.stringify({ trackId: track.id }) });
  assert.equal((await add()).status, 409);
  connection.generation = '1:5';
  const repeatedAdd = await add();
  assert.equal(repeatedAdd.status, 409);
  assert.equal((await repeatedAdd.json()).error.deliveryUnknown, true);
  assert.equal(additions, 1);
});
