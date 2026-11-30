import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';
import { createSpotifyProvider } from '../src/spotify-provider.js';
import { createQueuePolicy } from '../src/queue-policy.js';
import { createPlanningQueue } from '../src/planning-queue.js';

const a = 'A'.repeat(22), b = 'B'.repeat(22), c = 'C'.repeat(22);
const track = id => ({ id, title: id[0], artist: 'Fixture', durationMs: 180000 });
function provider() {
  const writes = [], reads = [];
  return { mode: 'spotify', writes, reads,
    async track(id) { reads.push(id); return track(id); },
    async add(id) { writes.push(id); return { id: 'actual-' + writes.length, track: track(id), addedAt: new Date().toISOString() }; },
    async queue() { return { currentlyPlaying: track(c), items: [] }; }
  };
}
async function fixture(t, options = {}) {
  const live = options.provider ?? provider();
  const app = createApp({ provider: live, queueSettleDelaysMs: [], ...options });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = 'http://127.0.0.1:' + app.address().port;
  let count = 0;
  const request = async (path, body, key = 'request-' + ++count, headers = {}) => {
    const response = await fetch(base + path, { method: body ? 'POST' : 'GET',
      headers: body ? { 'Content-Type': 'application/json', 'Idempotency-Key': key, ...headers } : headers,
      ...(body ? { body: JSON.stringify(body) } : {}) });
    return { status: response.status, body: await response.json() };
  };
  const plan = async () => (await request('/api/plan')).body;
  const add = (id, key) => request('/api/plan', { trackId: id }, key);
  const move = (entryId, beforeId, revision) => request('/api/plan/move', { entryId, beforeId, revision });
  const remove = (entryId, revision) => request('/api/plan/remove', { entryId, revision });
  const send = (entryId, revision, key) => request('/api/plan/send', { entryId, revision }, key);
  return { live, base, request, plan, add, move, remove, send };
}

test('planning add, move and removal change server order without touching Spotify queue or playback', async t => {
  const f = await fixture(t);
  const first = await f.add(a), second = await f.add(b), third = await f.add(c);
  assert.equal(first.status, 201); assert.equal(first.body.item.status, 'pending');
  let state = await f.plan(); assert.equal(state.mode, 'spotify'); assert.equal(state.sessionOnly, true);
  const moved = await f.move(third.body.item.id, first.body.item.id, state.revision);
  assert.equal(moved.status, 200); state = moved.body;
  assert.deepEqual(state.items.map(item => item.track.id), [c, a, b]);
  assert.notEqual(state.revision, (await f.move(third.body.item.id, null, state.revision)).body.revision);
  state = await f.plan();
  const removed = await f.remove(second.body.item.id, state.revision);
  assert.equal(removed.status, 200); assert.deepEqual(removed.body.items.map(item => item.track.id), [a, c]);
  assert.deepEqual(f.live.writes, []); assert.deepEqual(f.live.reads, [a, b, c]);
});

test('planning idempotency is scoped to operation and does not re-add a removed entry', async t => {
  const f = await fixture(t);
  const first = await f.add(a, 'same-add-request');
  assert.equal((await f.add(a, 'same-add-request')).status, 200);
  assert.equal((await f.add(b, 'same-add-request')).body.error.code, 'IDEMPOTENCY_CONFLICT');
  await f.remove(first.body.item.id, (await f.plan()).revision);
  assert.equal((await f.add(a, 'same-add-request')).status, 200);
  assert.equal((await f.plan()).items.length, 0);
  assert.deepEqual(f.live.reads, [a]);
  assert.equal((await f.request('/api/queue', { trackId: a }, 'same-add-request')).status, 201);
});

test('stale parallel edits conflict rather than moving a different occurrence or overriding current order', async t => {
  const f = await fixture(t);
  await f.add(a); await f.add(b); await f.add(a);
  const state = await f.plan();
  const changes = await Promise.all([
    f.move(state.items[2].id, state.items[0].id, state.revision), // invalid adjacency
    f.move(state.items[1].id, null, state.revision) // invalid adjacency
  ]);
  assert.ok(changes.every(result => result.status === 409));
  await f.add(c);
  const changed = await f.plan();
  const edits = await Promise.all([
    f.move(changed.items[3].id, changed.items[0].id, changed.revision),
    f.remove(changed.items[3].id, changed.revision)
  ]);
  assert.equal(edits.filter(result => result.status === 200).length, 1);
  assert.equal(edits.filter(result => result.body.error?.code === 'PLAN_CONFLICT').length, 1);
  assert.equal((await f.remove('missing-entry', (await f.plan()).revision)).status, 404);
});

test('duplicate policy protects additions and reorder/removal adjacency while allowing A B A', async t => {
  const f = await fixture(t);
  await f.add(a);
  assert.equal((await f.add(a)).body.error.code, 'CONSECUTIVE_DUPLICATE');
  await f.add(b); await f.add(a);
  const state = await f.plan();
  assert.equal((await f.move(state.items[2].id, state.items[1].id, state.revision)).body.error.code, 'CONSECUTIVE_DUPLICATE');
  assert.equal((await f.remove(state.items[1].id, state.revision)).body.error.code, 'CONSECUTIVE_DUPLICATE');
  assert.deepEqual((await f.plan()).items.map(item => item.track.id), [a, b, a]);
});

test('sending requires the expected head and replay never sends the next item', async t => {
  const f = await fixture(t);
  await f.add(a); await f.add(b);
  const state = await f.plan();
  assert.equal((await f.send(state.items[1].id, state.revision)).body.error.code, 'PLAN_NOT_FIRST');
  const first = await f.send(state.items[0].id, state.revision, 'head-send-request');
  assert.equal(first.status, 201); assert.equal(first.body.item.track.id, a);
  assert.equal((await f.send(state.items[0].id, state.revision, 'head-send-request')).status, 200);
  assert.equal((await f.send(state.items[0].id, state.revision, 'another-send-key')).status, 200);
  assert.equal((await f.send(state.items[1].id, (await f.plan()).revision, 'another-send-key')).body.error.code, 'IDEMPOTENCY_CONFLICT');
  assert.equal((await f.send(state.items[1].id, (await f.plan()).revision, 'head-send-request')).body.error.code, 'IDEMPOTENCY_CONFLICT');
  assert.deepEqual(f.live.writes, [a]);
  assert.deepEqual((await f.plan()).items.map(item => item.track.id), [b]);
});

test('two clients concurrently sending the same expected head produce one external write', async t => {
  const f = await fixture(t);
  await f.add(a); await f.add(b);
  const state = await f.plan();
  const results = await Promise.all([
    f.send(state.items[0].id, state.revision, 'parallel-send-one'),
    f.send(state.items[0].id, state.revision, 'parallel-send-two')
  ]);
  assert.deepEqual(results.map(result => result.status).sort(), [200, 201]);
  assert.deepEqual(f.live.writes, [a]);
});

test('unknown handoff remains locked and is never repeated or bypassed', async t => {
  const f = await fixture(t);
  f.live.add = async id => { f.live.writes.push(id); throw Object.assign(new Error('Lost acknowledgement'), { status: 502, code: 'SPOTIFY_TIMEOUT', deliveryUnknown: true }); };
  await f.add(a); await f.add(b); await f.add(c);
  let state = await f.plan(); const head = state.items[0];
  const failed = await f.send(head.id, state.revision, 'unknown-head-send');
  assert.equal(failed.status, 502); assert.equal(failed.body.error.deliveryUnknown, true);
  assert.equal((await f.send(head.id, state.revision, 'unknown-head-send')).body.error.deliveryUnknown, true);
  assert.equal((await f.send(head.id, state.revision, 'new-unknown-head-key')).body.error.deliveryUnknown, true);
  state = await f.plan(); assert.equal(state.items[0].status, 'unknown');
  assert.equal((await f.remove(head.id, state.revision)).body.error.code, 'PLAN_ENTRY_LOCKED');
  assert.equal((await f.move(state.items[1].id, head.id, state.revision)).body.error.code, 'PLAN_ENTRY_LOCKED');
  assert.equal((await f.send(state.items[1].id, state.revision)).body.error.code, 'PLAN_NOT_FIRST');
  assert.deepEqual(f.live.writes, [a]);
});

test('known handoff failure permits a deliberate retry with the refreshed revision', async t => {
  const f = await fixture(t); const add = f.live.add;
  let rejected = true;
  f.live.add = async id => { if (rejected) { rejected = false; throw Object.assign(new Error('No device'), { status: 404, code: 'SPOTIFY_NOT_FOUND' }); } return add(id); };
  await f.add(a); let state = await f.plan(); const head = state.items[0];
  assert.equal((await f.send(head.id, state.revision, 'retry-after-known')).status, 404);
  state = await f.plan(); assert.equal(state.items[0].status, 'pending');
  assert.equal((await f.send(head.id, state.revision, 'retry-after-known')).status, 201);
  assert.deepEqual(f.live.writes, [a]);
});

test('direct and planned handoffs share the same consecutive-duplicate guard', async t => {
  const f = await fixture(t); await f.add(a);
  await f.request('/api/queue', { trackId: a });
  let state = await f.plan();
  assert.equal((await f.send(state.items[0].id, state.revision)).body.error.code, 'CONSECUTIVE_DUPLICATE');
  await f.request('/api/queue', { trackId: b }); state = await f.plan();
  assert.equal((await f.send(state.items[0].id, state.revision)).status, 201);
  assert.deepEqual(f.live.writes, [a, b, a]);
});

test('sending status is visible during the external request and metadata lookup cannot resurrect an old plan', async t => {
  const live = provider();
  const spotify = { provider: live, generation: 1 };
  const f = await fixture(t, { spotify });
  let release, started;
  const entered = new Promise(resolve => { started = resolve; });
  live.track = async id => { started(); await new Promise(resolve => { release = resolve; }); return track(id); };
  const pending = f.add(a); await entered;
  spotify.generation++;
  assert.equal((await f.plan()).items.length, 0);
  release(); assert.equal((await pending).body.error.code, 'CONNECTION_CHANGED');
  assert.equal((await f.plan()).items.length, 0);
  live.track = async id => track(id); await f.add(b);
  const state = await f.plan(); let sendingStarted;
  const sending = new Promise(resolve => { sendingStarted = resolve; });
  const add = live.add;
  live.add = async id => { sendingStarted(); await new Promise(resolve => { release = resolve; }); return add(id); };
  const handoff = f.send(state.items[0].id, state.revision); await sending;
  assert.equal((await f.plan()).items[0].status, 'sending');
  spotify.generation++;
  assert.equal((await f.plan()).items.length, 0);
  release();
  const result = await handoff;
  assert.equal(result.body.error.code, 'CONNECTION_CHANGED'); assert.equal(result.body.error.deliveryUnknown, true);
  assert.equal((await f.plan()).items.length, 0); assert.deepEqual(live.writes, [b]);
});

test('planning accepts only loopback same-origin requests and exact bodies', async t => {
  const f = await fixture(t);
  assert.equal((await f.request('/api/plan', { trackId: a }, 'cross-origin-request', { Origin: 'https://evil.example' })).status, 403);
  assert.equal((await f.request('/api/plan', { trackId: a }, 'same-origin-request', { Origin: f.base })).status, 201);
  assert.equal((await f.request('/api/plan', { trackId: b, metadata: track(b) })).status, 400);
  assert.equal((await f.request('/api/plan/move', { entryId: 'x', beforeId: null, revision: 'x', other: 1 })).status, 400);
});

test('Spotify track metadata lookup uses read-only GET and safely reuses mapped data for a later append', async () => {
  const calls = [];
  const live = createSpotifyProvider({ auth: { getAccessToken: async () => 'fixture-token' }, fetchImpl: async (url, options) => {
    const path = new URL(url).pathname; calls.push([options.method, path]);
    if (options.method === 'GET' && path === '/v1/tracks/' + a) return new Response(JSON.stringify({ id: a, type: 'track', name: 'Fixture', duration_ms: 180000, artists: [{ name: 'Fixture' }] }), { status: 200 });
    if (options.method === 'POST' && path === '/v1/me/player/queue') return new Response(null, { status: 204 });
    throw new Error('Forbidden or unexpected request');
  } });
  assert.equal((await live.track(a)).id, a);
  assert.deepEqual(calls, [['GET', '/v1/tracks/' + a]]);
  await live.add(a);
  assert.deepEqual(calls, [['GET', '/v1/tracks/' + a], ['POST', '/v1/me/player/queue']]);
});


test('policy disabled permits repeated planning entries and enabling it protects subsequent changes', async t => {
  const policy = createQueuePolicy({ file: null });
  const f = await fixture(t, { queuePolicy: policy });
  policy.set(false);
  await f.add(a); await f.add(a); await f.add(b);
  let state = await f.plan(); assert.equal(state.preventConsecutiveDuplicates, false);
  assert.equal((await f.move(state.items[2].id, state.items[1].id, state.revision)).status, 200);
  state = await f.plan();
  assert.equal((await f.remove(state.items[1].id, state.revision)).status, 200);
  policy.set(true);
  assert.equal((await f.add(a)).body.error.code, 'CONSECUTIVE_DUPLICATE');
});

test('OAuth callback cannot replace an account between append preparation and Spotify dispatch', async t => {
  const live = provider(); let account = 'old', enter, release;
  const entered = new Promise(resolve => { enter = resolve; });
  const gate = new Promise(resolve => { release = resolve; });
  const accounts = [];
  const add = live.add;
  live.add = async id => { enter(); await gate; accounts.push(account); return add(id); };
  const spotify = {
    provider: live, generation: 1,
    async callback(req, res) { account = 'new'; this.generation++; res.writeHead(303, { Location: '/' }); res.end(); }
  };
  const f = await fixture(t, { spotify }); await f.add(a);
  const state = await f.plan();
  const sending = f.send(state.items[0].id, state.revision); await entered;
  const callback = fetch(f.base + '/auth/spotify/callback', { redirect: 'manual' });
  const first = await Promise.race([callback.then(() => 'callback'), new Promise(resolve => setTimeout(() => resolve('waiting'), 30))]);
  assert.equal(first, 'waiting'); assert.equal(account, 'old');
  release(); assert.equal((await sending).status, 201);
  assert.equal((await callback).status, 303); assert.equal(account, 'new');
  assert.deepEqual(accounts, ['old']); assert.equal((await f.plan()).items.length, 0);
});


test('all accepted entries remain sendable when addition and replay-alias limits are full', () => {
  const plan = createPlanningQueue({ preventDuplicates: () => false, onChange() {} });
  for (let i = 0; i < 1000; i++) plan.add(track(a), 'addition-' + i);
  assert.throws(() => plan.add(track(a), 'overflow-addition'), cause => cause.code === 'PLAN_CAPACITY');
  let state = plan.snapshot();
  const head = plan.prepareSend(state.items[0].id, state.revision);
  plan.beginSend(head.id);
  const receipt = { id: 'first-confirmed', track: head.track, addedAt: head.addedAt };
  plan.finishSend('first-key', head.id, state.revision, receipt);
  for (let i = 0; i < 1000; i++) assert.equal(plan.previousSend('alias-' + i, head.id, state.revision).id, receipt.id);
  assert.throws(() => plan.previousSend('overflow-alias', head.id, state.revision), cause => cause.code === 'PLAN_CAPACITY');
  while ((state = plan.snapshot()).items.length) {
    const entry = plan.prepareSend(state.items[0].id, state.revision);
    plan.beginSend(entry.id);
    plan.finishSend('original-' + entry.id, entry.id, state.revision, { id: entry.id, track: entry.track, addedAt: entry.addedAt });
  }
  assert.equal(plan.snapshot().items.length, 0);
});
