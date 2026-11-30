import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';
import { createSpotifyProvider } from '../src/providers.js';

async function fixture(t) {
  const app = createApp();
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = `http://127.0.0.1:${app.address().port}`;
  const post = (key, trackId, extras = {}) => fetch(`${base}/api/queue`, {
    method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
    body: JSON.stringify({ trackId, ...extras })
  });
  return { base, post };
}

test('search filters tracks and never changes queue', async t => {
  const { base } = await fixture(t);
  const search = await fetch(`${base}/api/tracks?q=afterglow`).then(r => r.json());
  assert.equal(search.mode, 'demo');
  assert.deepEqual(search.tracks.map(t => t.id), ['demo-3']);
  assert.deepEqual((await fetch(`${base}/api/queue`).then(r => r.json())).items, []);
});

test('parallel retries create exactly one item and preserve current playback', async t => {
  const { base, post } = await fixture(t);
  const responses = await Promise.all(Array.from({ length: 8 }, () => post('request-0001', 'demo-1')));
  assert.equal(responses.filter(r => r.status === 201).length, 1);
  assert.equal(responses.filter(r => r.status === 200).length, 7);
  const queue = await fetch(`${base}/api/queue`).then(r => r.json());
  assert.equal(queue.items.length, 1);
  assert.equal(queue.currentlyPlaying, null);
  assert.equal((await post('request-0001', 'demo-2')).status, 409);
});

test('valid additions retain request order', async t => {
  const { base, post } = await fixture(t);
  for (const id of ['demo-3', 'demo-1', 'demo-2']) assert.equal((await post(`request-${id}`, id)).status, 201);
  const queue = await fetch(`${base}/api/queue`).then(r => r.json());
  assert.deepEqual(queue.items.map(item => item.track.id), ['demo-3', 'demo-1', 'demo-2']);
});

test('rejects malformed requests, unsupported controls and browser origins', async t => {
  const { base, post } = await fixture(t);
  assert.equal((await post('short', 'demo-1')).status, 400);
  assert.equal((await post('request-extra', 'demo-1', { action: 'play' })).status, 400);
  assert.equal((await post('request-unknown', 'missing')).status, 404);
  assert.equal((await fetch(`${base}/api/player/next`, { method: 'POST' })).status, 404);
  assert.equal((await fetch(`${base}/api/queue`, { headers: { Origin: 'https://example.com' } })).status, 403);
  assert.equal((await fetch(`${base}/api/queue`, { method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': 'request-large' }, body: JSON.stringify({ trackId: 'x'.repeat(2000) }) })).status, 413);
});

test('Spotify mode cannot silently fall back to demo', () => {
  assert.throws(createSpotifyProvider, /not configured/);
});
