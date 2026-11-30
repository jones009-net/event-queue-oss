import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { EventEmitter } from 'node:events';
import { createApp } from '../src/app.js';
import { createQueueEvents } from '../src/queue-events.js';

async function fixture(t, options = {}) {
  const app = createApp(options);
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  return { app, base: `http://127.0.0.1:${app.address().port}` };
}

function subscribe(base, headers = {}) {
  return new Promise((resolve, reject) => {
    const outgoing = http.get(base + '/api/queue/events', { headers }, incoming => {
      const frames = [];
      const waiting = [];
      let buffer = '';
      let ended = false;
      const finished = new Promise(done => incoming.once('end', () => { ended = true; done(); }));
      incoming.setEncoding('utf8');
      incoming.on('data', data => {
        buffer += data;
        let boundary;
        while ((boundary = buffer.indexOf('\n\n')) !== -1) {
          const frame = buffer.slice(0, boundary);
          buffer = buffer.slice(boundary + 2);
          const waiter = waiting.shift();
          if (waiter) waiter(frame); else frames.push(frame);
        }
      });
      resolve({
        incoming, outgoing, finished,
        next() {
          if (frames.length) return Promise.resolve(frames.shift());
          if (ended) return Promise.reject(new Error('SSE ended'));
          return new Promise((done, fail) => {
            const deadline = setTimeout(() => fail(new Error('SSE event did not arrive')), 1500);
            waiting.push(value => { clearTimeout(deadline); done(value); });
          });
        },
        close() { outgoing.destroy(); incoming.destroy(); }
      });
    });
    outgoing.once('error', reject);
  });
}

function parse(frame) {
  return { id: frame.match(/^id: (.+)$/m)?.[1], event: frame.match(/^event: (.+)$/m)?.[1],
    data: frame.match(/^data: (.+)$/m)?.[1] };
}

const post = (base, key, trackId = 'demo-1') => fetch(base + '/api/queue', {
  method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': key },
  body: JSON.stringify({ trackId })
});

test('SSE immediately invalidates, broadcasts additions and does not rebroadcast a replay', async t => {
  const { base } = await fixture(t);
  const first = await subscribe(base);
  const second = await subscribe(base);
  t.after(() => { first.close(); second.close(); });
  const initial = parse(await first.next());
  assert.equal(first.incoming.headers['content-type'], 'text/event-stream; charset=utf-8');
  assert.equal(initial.event, 'queue-changed');
  assert.equal(initial.data, '{}');
  assert.equal(parse(await second.next()).id, initial.id);
  assert.equal((await post(base, 'sse-request-1')).status, 201);
  const changed = parse(await first.next());
  assert.notEqual(changed.id, initial.id);
  assert.equal(parse(await second.next()).id, changed.id);
  assert.equal((await post(base, 'sse-request-1')).status, 200);
  const reconnect = await subscribe(base, { 'Last-Event-ID': initial.id });
  t.after(() => reconnect.close());
  assert.equal(parse(await reconnect.next()).id, changed.id);
  assert.equal((await fetch(base + '/api/queue').then(r => r.json())).items.length, 1);
});

test('heartbeats never read the provider and foreign origins or hosts stay blocked', async t => {
  let reads = 0;
  const provider = { mode: 'spotify', async queue() { reads++; throw new Error('Unexpected queue read'); },
    async playback() { reads++; throw new Error('Unexpected playback read'); } };
  const { base } = await fixture(t, { provider, queueEventsOptions: { heartbeatMs: 10 } });
  const stream = await subscribe(base);
  t.after(() => stream.close());
  await stream.next();
  assert.equal(await stream.next(), ': keepalive');
  assert.equal(reads, 0);
  assert.equal((await fetch(base + '/api/queue/events', { headers: { Origin: 'https://evil.example' } })).status, 403);
  const hostileHost = await new Promise((resolve, reject) => {
    const request = http.get(base + '/api/queue/events', { headers: { Host: 'evil.example' } }, response => { response.resume(); resolve(response.statusCode); });
    request.once('error', reject);
  });
  assert.equal(hostileHost, 403);
});

test('uncertain delivery triggers read reconciliation once without retrying the mutation', async t => {
  let writes = 0;
  const provider = { mode: 'spotify', async add() {
    writes++;
    throw Object.assign(new Error('Delivery unclear'), { status: 502, code: 'SPOTIFY_TIMEOUT', deliveryUnknown: true });
  } };
  const { base } = await fixture(t, { provider });
  const stream = await subscribe(base);
  t.after(() => stream.close());
  const initial = parse(await stream.next());
  assert.equal((await post(base, 'sse-unknown-request')).status, 502);
  const changed = parse(await stream.next());
  assert.notEqual(changed.id, initial.id);
  assert.equal((await post(base, 'sse-unknown-request')).status, 502);
  const reconnect = await subscribe(base);
  t.after(() => reconnect.close());
  assert.equal(parse(await reconnect.next()).id, changed.id);
  assert.equal(writes, 1);
});

test('configuration, disconnect, callback and device changes invalidate existing listeners', async t => {
  const provider = { mode: 'spotify', async setDevice() { return { selectedDeviceId: 'device' }; } };
  const spotify = {
    provider, generation: 0, auth: { requireOwner() {} },
    status: () => ({ mode: 'spotify', configured: true, connected: true, owner: true }),
    configure() { this.generation++; }, disconnect() { this.generation++; },
    async callback(req, res) { this.generation++; res.writeHead(303, { Location: '/' }); res.end(); }
  };
  const { base } = await fixture(t, { spotify });
  const stream = await subscribe(base, { Origin: base });
  t.after(() => stream.close());
  let prior = parse(await stream.next()).id;
  const change = async (path, body) => {
    const response = await fetch(base + path, {
      method: 'POST', headers: { Origin: base, 'Content-Type': 'application/json', 'X-Event-Q-Organizer': '1' },
      body: JSON.stringify(body)
    });
    assert.equal(response.status, 200);
    const event = parse(await stream.next());
    assert.notEqual(event.id, prior);
    assert.equal(event.data, '{}');
    prior = event.id;
  };
  await change('/api/spotify/config', { clientId: '1'.repeat(32) });
  await change('/api/spotify/device', { deviceId: 'device' });
  await change('/api/spotify/disconnect', {});
  assert.equal((await fetch(base + '/auth/spotify/callback', { redirect: 'manual' })).status, 303);
  const callbackEvent = parse(await stream.next());
  assert.notEqual(callbackEvent.id, prior);
  assert.equal(callbackEvent.data, '{}');
});

test('closing the server terminates live event streams instead of hanging shutdown', async t => {
  const { app, base } = await fixture(t);
  const stream = await subscribe(base);
  await stream.next();
  await new Promise(resolve => app.close(resolve));
  await stream.finished;
  assert.equal(stream.incoming.complete, true);
});

test('client capacity and backpressure bound event resources', () => {
  const hub = createQueueEvents({ maxClients: 1 });
  const req = new EventEmitter();
  const response = (accept = true) => Object.assign(new EventEmitter(), {
    destroyed: false, writableEnded: false, frames: [],
    writeHead() {}, setTimeout() {}, flushHeaders() {},
    write(frame) { this.frames.push(frame); return accept; },
    destroy() { this.destroyed = true; this.emit('close'); },
    end() { this.writableEnded = true; this.emit('close'); }
  });
  const first = response();
  hub.subscribe(req, first);
  assert.throws(() => hub.subscribe(new EventEmitter(), response()), { code: 'QUEUE_EVENTS_CAPACITY' });
  first.destroy();
  const slow = response(false);
  hub.subscribe(new EventEmitter(), slow);
  assert.equal(slow.destroyed, true);
  const last = response();
  hub.subscribe(new EventEmitter(), last);
  hub.invalidate();
  assert.equal(last.frames.length, 2);
  hub.close();
  assert.equal(last.writableEnded, true);
  assert.throws(() => hub.subscribe(new EventEmitter(), response()), { code: 'QUEUE_EVENTS_CLOSED' });
});

const liveTrack = { id: 'A'.repeat(22), title: 'Fixture', artist: 'Artist', durationMs: 120000 };
const entry = number => ({ id: 'entry-' + number, track: liveTrack, addedAt: '2026-11-15T00:00:00Z' });

test('Spotify mutation bursts share two settling invalidations without any provider polling', async t => {
  let reads = 0;
  let writes = 0;
  const provider = { mode: 'spotify', async add() { writes++; return entry(writes); },
    async queue() { reads++; return { currentlyPlaying: null, items: [] }; } };
  const { base } = await fixture(t, { provider, queueSettleDelaysMs: [100, 200] });
  const stream = await subscribe(base);
  t.after(() => stream.close());
  await stream.next();
  await Promise.all([post(base, 'settle-request-1'), post(base, 'settle-request-2', 'demo-2')]);
  const immediate = [parse(await stream.next()), parse(await stream.next())];
  assert.ok(immediate[0].id.endsWith(':1'));
  assert.ok(immediate[1].id.endsWith(':2'));
  const settled = [parse(await stream.next()), parse(await stream.next())];
  assert.ok(settled[0].id.endsWith(':3'));
  assert.ok(settled[1].id.endsWith(':4'));
  const reconnect = await subscribe(base);
  t.after(() => reconnect.close());
  assert.equal(parse(await reconnect.next()).id, settled[1].id);
  assert.equal(reads, 0);
  assert.equal(writes, 2);
});

test('queue reads share a short cache and stale in-flight results cannot replace post-mutation cache', async t => {
  let reads = 0;
  let writes = 0;
  let release;
  let entered;
  const started = new Promise(resolve => { entered = resolve; });
  const initialRead = new Promise(resolve => { release = resolve; });
  const provider = {
    mode: 'spotify',
    async queue() {
      reads++;
      if (reads === 1) { entered(); return initialRead; }
      return { currentlyPlaying: null, items: [entry(writes)] };
    },
    async add() { writes++; return entry(writes); }
  };
  const { base } = await fixture(t, { provider });
  const old = fetch(base + '/api/queue').then(r => r.json());
  await started;
  const shared = fetch(base + '/api/queue').then(r => r.json());
  // The concurrent read waits on the same provider call. Completing the HTTP
  // mutation guarantees the server has invalidated that call before a new read.
  assert.equal((await post(base, 'cache-request-1')).status, 201);
  const fresh = await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(fresh.items[0].id, 'entry-1');
  release({ currentlyPlaying: null, items: [] });
  await Promise.all([old, shared]);
  const cached = await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(cached.items[0].id, 'entry-1');
  assert.equal(reads, 2);
});

test('simultaneous queue readers use one provider request and reuse its fresh sample', async t => {
  let reads = 0;
  const provider = { mode: 'spotify', async queue() {
    reads++;
    await new Promise(resolve => setTimeout(resolve, 25));
    return { currentlyPlaying: null, items: [] };
  } };
  const { base } = await fixture(t, { provider });
  await Promise.all(Array.from({ length: 8 }, () => fetch(base + '/api/queue').then(r => r.json())));
  assert.equal(reads, 1);
  await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(reads, 1);
});

test('existing playback reads invalidate queue only when track or device changes after baseline', async t => {
  let track = liveTrack;
  let deviceId = 'first-device';
  let reads = 0;
  const provider = {
    mode: 'spotify',
    async queue() { reads++; return { currentlyPlaying: track, items: [] }; },
    async playback() { return { currentlyPlaying: track, device: { id: deviceId }, isPlaying: true, progressMs: 1000, timestamp: 1 }; }
  };
  const { base } = await fixture(t, { provider });
  const stream = await subscribe(base);
  t.after(() => stream.close());
  const initial = parse(await stream.next());
  await fetch(base + '/api/playback').then(r => r.json());
  await fetch(base + '/api/queue').then(r => r.json());
  await fetch(base + '/api/playback').then(r => r.json());
  await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(reads, 1);
  track = { ...liveTrack, id: 'B'.repeat(22) };
  await fetch(base + '/api/playback').then(r => r.json());
  const changedTrack = parse(await stream.next());
  assert.notEqual(changedTrack.id, initial.id);
  await fetch(base + '/api/queue').then(r => r.json());
  assert.equal(reads, 2);
  deviceId = 'second-device';
  await fetch(base + '/api/playback').then(r => r.json());
  assert.notEqual(parse(await stream.next()).id, changedTrack.id);
});

test('queue Retry-After survives mutation invalidations and resumes from one deadline event', async t => {
  let reads = 0;
  let writes = 0;
  const provider = {
    mode: 'spotify',
    async queue() {
      reads++;
      if (reads === 1) throw Object.assign(new Error('Quota limited'), {
        status: 429, code: 'SPOTIFY_RATE_LIMITED', retryAfterSeconds: 1
      });
      return { currentlyPlaying: null, items: [entry(writes)] };
    },
    async add() { writes++; return entry(writes); }
  };
  const { base } = await fixture(t, {
    provider, queueCacheMs: 1, queueSettleDelaysMs: [10, 20]
  });
  const stream = await subscribe(base);
  t.after(() => stream.close());
  await stream.next();
  const limited = await fetch(base + '/api/queue');
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get('retry-after'), '1');
  assert.equal((await post(base, 'backoff-request-1')).status, 201);
  await stream.next(); // Immediate mutation invalidation.
  assert.equal((await fetch(base + '/api/queue')).status, 429);
  await stream.next(); // Two eventual-consistency retries must honor backoff too.
  await stream.next();
  assert.equal((await fetch(base + '/api/queue')).status, 429);
  assert.equal(reads, 1);
  await stream.next(); // One notification when Retry-After expires.
  const recovered = await fetch(base + '/api/queue');
  assert.equal(recovered.status, 200);
  assert.equal((await recovered.json()).items[0].id, 'entry-1');
  assert.equal(reads, 2);
});
