import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { join, resolve, sep } from 'node:path';
import { tmpdir } from 'node:os';
import { createApp } from '../src/app.js';
import { createQueuePolicy } from '../src/queue-policy.js';

const a = 'A'.repeat(22);
const b = 'B'.repeat(22);
const c = 'C'.repeat(22);
const x = 'X'.repeat(22);
const track = id => ({ id, title: id[0], artist: 'Fixture', durationMs: 120000 });
const entry = (id, count) => ({ id: 'entry-' + count, track: track(id), addedAt: '2026-11-15T00:00:00Z' });

async function fixture(t, options = {}) {
  const app = createApp({ queuePolicy: createQueuePolicy({ file: null }), ...options });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = 'http://127.0.0.1:' + app.address().port;
  const post = (key, id) => fetch(base + '/api/queue', {
    method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
    body: JSON.stringify({ trackId: id })
  });
  const policy = (value, headers = {}) => fetch(base + '/api/queue/policy', {
    method: 'POST', headers: { 'Content-Type': 'application/json', Origin: base, 'X-Event-Q-Organizer': '1', ...headers },
    body: JSON.stringify({ preventConsecutiveDuplicates: value })
  });
  return { base, post, policy };
}

function provider() {
  const calls = [];
  return {
    calls, mode: 'spotify',
    async add(id) { calls.push(id); return entry(id, calls.length); },
    async queue() { return { currentlyPlaying: null, items: calls.map((id, index) => entry(id, index)) }; }
  };
}

test('default protects A,A while A,B,A stays allowed and replay does not change the latest request', async t => {
  const live = provider();
  const { base, post } = await fixture(t, { provider: live });
  assert.equal((await fetch(base + '/api/queue/policy').then(r => r.json())).preventConsecutiveDuplicates, true);
  assert.equal((await post('first-a-request', a)).status, 201);
  const rejected = await post('second-a-request', a);
  assert.equal(rejected.status, 409);
  assert.equal((await rejected.json()).error.code, 'CONSECUTIVE_DUPLICATE');
  assert.equal((await post('first-b-request', b)).status, 201);
  const replay = await post('first-a-request', a);
  assert.equal(replay.status, 200);
  assert.equal((await replay.json()).replayed, true);
  assert.equal((await post('second-b-request', b)).status, 409);
  assert.equal((await post('third-a-request', a)).status, 201);
  assert.deepEqual(live.calls, [a, b, a]);
  const queue = await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(queue.preventConsecutiveDuplicates, true);
});

test('parallel windows with distinct keys add the same song exactly once', async t => {
  const live = provider();
  const { post } = await fixture(t, { provider: live });
  const responses = await Promise.all(Array.from({ length: 12 }, (_, i) => post('parallel-duplicate-' + i, a)));
  assert.equal(responses.filter(response => response.status === 201).length, 1);
  assert.equal(responses.filter(response => response.status === 409).length, 11);
  assert.deepEqual(live.calls, [a]);
});

test('known failed intervening request does not let the previous title be sent again', async t => {
  const live = provider();
  const add = live.add;
  live.add = async id => {
    if (id === b) throw Object.assign(new Error('Known rejection'), { status: 403, code: 'REJECTED' });
    return add(id);
  };
  const { post } = await fixture(t, { provider: live });
  assert.equal((await post('known-first-request', a)).status, 201);
  assert.equal((await post('known-failed-request', b)).status, 403);
  assert.equal((await post('known-duplicate-request', a)).status, 409);
  assert.equal((await post('known-different-request', c)).status, 201);
  assert.equal((await post('known-repeat-later', a)).status, 201);
  assert.deepEqual(live.calls, [a, c, a]);
});

test('unknown result keeps both possible tails blocked without retrying a mutation', async t => {
  const live = provider();
  const add = live.add;
  let uncertainCalls = 0;
  live.add = async id => {
    if (id === b) {
      uncertainCalls++;
      throw Object.assign(new Error('Acknowledgement lost'), { status: 502, code: 'SPOTIFY_TIMEOUT', deliveryUnknown: true });
    }
    return add(id);
  };
  const { post } = await fixture(t, { provider: live });
  assert.equal((await post('uncertain-first-a', a)).status, 201);
  assert.equal((await post('uncertain-b-request', b)).status, 502);
  assert.equal((await post('uncertain-b-request', b)).status, 502);
  assert.equal((await post('uncertain-other-a', a)).status, 409);
  const rejected = await post('uncertain-other-b', b);
  const body = await rejected.json();
  assert.equal(rejected.status, 409);
  assert.equal(body.error.code, 'CONSECUTIVE_DUPLICATE');
  assert.match(body.error.message, /möglicherweise/);
  assert.equal(body.error.deliveryUnknown, undefined);
  assert.equal(uncertainCalls, 1);
  assert.equal((await post('uncertain-confirm-c', c)).status, 201);
  assert.equal((await post('uncertain-now-a', a)).status, 201);
});

test('demo setting needs exact origin and marker, validates booleans and can be toggled', async t => {
  const { base, post, policy } = await fixture(t);
  assert.equal((await policy(false, { Origin: 'https://evil.example' })).status, 403);
  assert.equal((await policy(false, { Origin: '' })).status, 403);
  assert.equal((await policy(false, { 'X-Event-Q-Organizer': '' })).status, 403);
  assert.equal((await policy('false')).status, 400);
  assert.equal((await policy(false)).status, 200);
  assert.equal((await post('disabled-request-one', 'demo-1')).status, 201);
  assert.equal((await post('disabled-request-two', 'demo-1')).status, 201);
  assert.equal((await policy(true)).status, 200);
  assert.equal((await post('enabled-request-three', 'demo-1')).status, 409);
  const status = await fetch(base + '/api/connection').then(r => r.json());
  assert.equal(status.preventConsecutiveDuplicates, true);
});

test('Spotify setting requires owner and successful connection or device changes reset history', async t => {
  const live = provider();
  live.setDevice = async () => ({ selectedDeviceId: 'device-two' });
  const spotify = {
    provider: live, generation: 1,
    auth: { requireOwner(req) {
      if (req.headers.cookie !== 'fixture-owner=1') throw Object.assign(new Error('Owner required'), { status: 401, code: 'ORGANIZER_REQUIRED' });
    } },
    status: () => ({ mode: 'spotify', configured: true, connected: true, owner: true }),
    async callback(req, res) { this.generation++; res.writeHead(303, { Location: '/' }); res.end(); },
    configure() { this.generation++; }, disconnect() { this.generation++; }
  };
  const { base, post, policy } = await fixture(t, { spotify });
  assert.equal((await policy(false)).status, 401);
  assert.equal((await policy(false, { Cookie: 'fixture-owner=1' })).status, 200);
  assert.equal((await policy(true, { Cookie: 'fixture-owner=1' })).status, 200);
  const organizer = path => fetch(base + path, {
    method: 'POST', headers: { Origin: base, 'X-Event-Q-Organizer': '1', 'Content-Type': 'application/json', Cookie: 'fixture-owner=1' },
    body: JSON.stringify(path.endsWith('/device') ? { deviceId: 'device-two' } : path.endsWith('/config') ? { clientId: '1'.repeat(32) } : {})
  });
  assert.equal((await post('scoped-first-request', a)).status, 201);
  assert.equal((await post('scoped-duplicate-request', a)).status, 409);
  assert.equal((await organizer('/api/spotify/device')).status, 200);
  assert.equal((await post('scoped-after-device', a)).status, 201);
  assert.equal((await fetch(base + '/auth/spotify/callback', { redirect: 'manual' })).status, 303);
  assert.equal((await post('scoped-after-login', a)).status, 201);
  assert.equal((await organizer('/api/spotify/config')).status, 200);
  assert.equal((await post('scoped-after-config', a)).status, 201);
  assert.equal((await organizer('/api/spotify/disconnect')).status, 200);
  assert.equal((await post('scoped-after-logout', a)).status, 201);
});

test('existing playback reads release a completed request but not an unrelated earlier transition', async t => {
  let current = x;
  const live = provider();
  live.playback = async () => ({ currentlyPlaying: track(current), device: { id: 'device' }, isPlaying: true, progressMs: 1000, timestamp: 1 });
  const { base, post } = await fixture(t, { provider: live });
  const observe = async id => { current = id; await fetch(base + '/api/playback').then(r => r.json()); };
  await observe(x);
  assert.equal((await post('completion-first-a', a)).status, 201);
  await observe(b); // Another queued song has played before A; A is still pending.
  assert.equal((await post('completion-too-early-a', a)).status, 409);
  await observe(a);
  await observe(b);
  assert.equal((await post('completion-later-a', a)).status, 201);
});

test('an already playing matching title must be followed by a later observed occurrence before release', async t => {
  let current = a;
  const live = provider();
  live.playback = async () => ({ currentlyPlaying: track(current), device: { id: 'device' }, isPlaying: true, progressMs: 1000, timestamp: 1 });
  const { base, post } = await fixture(t, { provider: live });
  const observe = async id => { current = id; await fetch(base + '/api/playback').then(r => r.json()); };
  await observe(a);
  assert.equal((await post('already-current-a', a)).status, 201);
  await observe(b);
  assert.equal((await post('already-still-pending', a)).status, 409);
  await observe(a);
  await observe(c);
  assert.equal((await post('already-completed-now', a)).status, 201);
});

test('only the preference persists and invalid saved settings fail closed', async t => {
  const directory = await mkdtemp(join(tmpdir(), 'event-q-policy-'));
  const file = join(directory, 'queue-settings.json');
  t.after(async () => {
    assert.ok(resolve(directory).startsWith(resolve(tmpdir()) + sep));
    assert.ok(directory.includes('event-q-policy-'));
    await rm(directory, { recursive: true, force: true });
  });
  const first = createQueuePolicy({ file });
  assert.equal(first.status().preventConsecutiveDuplicates, true);
  first.set(false);
  assert.deepEqual(JSON.parse(await readFile(file, 'utf8')), { preventConsecutiveDuplicates: false });
  assert.equal(createQueuePolicy({ file }).status().preventConsecutiveDuplicates, false);
  assert.equal(createQueuePolicy({ file: null }).status().preventConsecutiveDuplicates, true);
  await writeFile(file, '{"preventConsecutiveDuplicates":"false"}');
  assert.throws(() => createQueuePolicy({ file }), /ungültig/);
});
