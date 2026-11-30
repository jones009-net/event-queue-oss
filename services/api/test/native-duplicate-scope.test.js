import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';

const A = 'A'.repeat(22), B = 'B'.repeat(22);
const track = id => ({ id, title: id[0], artist: 'Fixture', durationMs: 180000, source: 'spotify' });

async function fixture(t, { lateConnectionChange = false } = {}) {
  let calls = 0, deviceId = 'desktop-one';
  const provider = { mode: 'spotify', queueSource: 'native-queue',
    async queue() { return { currentlyPlaying: track(B), items: [] }; },
    async playback() { return { currentlyPlaying: track(B), isPlaying: true, progressMs: 1000, device: { id: deviceId }, timestamp: 1 }; },
    async add() {
      calls++;
      if (calls === 1 && lateConnectionChange) spotify.generation = 'oauth-1:bridge-2';
      else if (calls === 1) throw Object.assign(new Error('Unknown fixture append'), {
        status: 503, code: 'BRIDGE_DELIVERY_UNKNOWN', deliveryUnknown: true
      });
      return { id: 'native-new-occurrence', track: track(A), addedAt: new Date().toISOString() };
    }
  };
  const spotify = { provider, generation: 'oauth-1:bridge-1', requestGeneration: 1 };
  const app = createApp({ spotify, queueSettleDelaysMs: [] });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = `http://127.0.0.1:${app.address().port}`;
  const post = key => fetch(base + '/api/queue', { method: 'POST', headers: {
    'Content-Type': 'application/json', 'Idempotency-Key': key
  }, body: JSON.stringify({ trackId: A }) });
  return { spotify, post, base, get calls() { return calls; }, setDevice: id => { deviceId = id; } };
}

test('uncertain native add remains blocked under a new key after transport reconnect and fresh playback read', async t => {
  const f = await fixture(t);
  await fetch(f.base + '/api/playback');
  const first = await f.post('unknown-before-reconnect');
  assert.equal(first.status, 503);
  assert.equal((await first.json()).error.deliveryUnknown, true);
  f.spotify.generation = 'oauth-1:bridge-2';
  await fetch(f.base + '/api/playback');
  const duplicate = await f.post('different-key-after-reconnect');
  assert.equal(duplicate.status, 409);
  assert.equal((await duplicate.json()).error.code, 'CONSECUTIVE_DUPLICATE');
  assert.equal(f.calls, 1);
  const sameKey = await f.post('unknown-before-reconnect');
  assert.equal(sameKey.status, 503);
  assert.equal((await sameKey.json()).error.deliveryUnknown, true);
  assert.equal(f.calls, 1);
  f.spotify.requestGeneration = 2;
  f.spotify.generation = 'oauth-2:bridge-2';
  assert.equal((await f.post('new-oauth-request')).status, 201);
  assert.equal(f.calls, 2);
});

test('a real observed device change still resets the uncertain scope across a bridge reconnect', async t => {
  const f = await fixture(t);
  await fetch(f.base + '/api/playback');
  assert.equal((await f.post('unknown-old-device')).status, 503);
  f.spotify.generation = 'oauth-1:bridge-2';
  f.setDevice('desktop-two');
  await fetch(f.base + '/api/playback');
  assert.equal((await f.post('different-real-device')).status, 201);
  assert.equal(f.calls, 2);
});

test('a late acknowledgement after transport change records an uncertain candidate before returning', async t => {
  const f = await fixture(t, { lateConnectionChange: true });
  const first = await f.post('late-confirmation-key');
  assert.equal(first.status, 409);
  assert.equal((await first.json()).error.deliveryUnknown, true);
  const repeat = await f.post('different-key-after-late-confirmation');
  assert.equal(repeat.status, 409);
  assert.equal((await repeat.json()).error.code, 'CONSECUTIVE_DUPLICATE');
  assert.equal(f.calls, 1);
});
