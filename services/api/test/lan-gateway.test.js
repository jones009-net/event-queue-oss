import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import https from 'node:https';
import { checkServerIdentity } from 'node:tls';
import { once } from 'node:events';
import { createLanGateway, isPrivateLanAddress } from '../src/lan-gateway.js';
import { createApp } from '../src/app.js';
import { key, cert, pfx, passphrase } from './lan-test-fixture.js';

const address = '192.168.50.10';
async function fixture(t, { backend, ...options } = {}) {
  const seen = [];
  const app = backend ?? http.createServer(async (req, res) => {
    let body = '';
    for await (const chunk of req) body += chunk;
    seen.push({ method: req.method, path: req.url, headers: req.headers, body });
    res.writeHead(200, { 'Content-Type': 'application/json', 'Set-Cookie': 'eventq_owner=PRIVATE', Authorization: 'Bearer PRIVATE', Location: '/organizer' });
    res.end(JSON.stringify(req.url === '/api/connection' ? {
      mode: 'spotify', configured: true, connected: true, owner: true, clientId: 'PRIVATE', redirectUri: 'PRIVATE', scopes: ['PRIVATE'], desktopBridge: { secret: 'PRIVATE' }, queueSource: 'native-queue'
    } : { mode: 'spotify', items: [], canEdit: true, access_token: 'PRIVATE', nested: { secret: 'PRIVATE', good: true } }));
  });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  const gateway = createLanGateway({ address, prefixLength: 24, tls: { key, cert }, backendPort: app.address().port, ...options });
  let peer = '192.168.50.20';
  // A real TLS connection stays on loopback. Only address metadata is replaced.
  // No LAN port or Windows firewall is opened; device trust needs a separate check.
  gateway.server.prependListener('request', req => {
    Object.defineProperty(req.socket, 'localAddress', { value: address, configurable: true });
    Object.defineProperty(req.socket, 'remoteAddress', { value: peer, configurable: true });
  });
  await new Promise(resolve => gateway.server.listen(0, '127.0.0.1', resolve));
  const port = gateway.server.address().port;
  const origin = `https://${address}:${port}`;
  function request(path, { method = 'GET', headers = {}, body } = {}) {
    return new Promise((resolve, reject) => {
      const req = https.request({ hostname: '127.0.0.1', port, path, method, ca: cert,
        // Validate the actual TLS endpoint independently of the HTTP Host header
        // that these application-layer host/origin tests deliberately vary.
        checkServerIdentity: (_servername, peerCertificate) => checkServerIdentity('127.0.0.1', peerCertificate),
        headers: { Host: `${address}:${port}`, ...headers }, agent: false }, response => {
        assert.equal(response.socket.authorized, true);
        const chunks = [];
        response.on('data', chunk => chunks.push(chunk));
        response.on('error', reject);
        response.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve({ status: response.statusCode, headers: response.headers, text, json: () => JSON.parse(text) });
        });
      });
      req.once('error', reject);
      req.end(body);
    });
  }
  async function pair() {
    const ticket = gateway.createPairingTicket();
    const response = await request('/pair', { method: 'POST', headers: { Origin: origin, 'Content-Type': 'application/json' }, body: JSON.stringify({ ticket: ticket.ticket }) });
    assert.equal(response.status, 200);
    return response.headers['set-cookie'][0].split(';')[0];
  }
  t.after(async () => { await gateway.stop(); app.closeAllConnections(); await new Promise(resolve => app.close(resolve)); });
  return { gateway, app, seen, request, pair, origin, port, setPeer: value => { peer = value; } };
}

test('requires TLS credentials, explicit private IPv4 and subnet, never wildcard or overlay addresses', () => {
  for (const value of ['10.0.0.2', '172.16.0.2', '172.31.255.1', '192.168.1.2']) assert.equal(isPrivateLanAddress(value), true);
  for (const value of ['0.0.0.0', '127.0.0.1', '169.254.1.2', '100.64.1.2', '172.32.1.2', '8.8.8.8', '::1', '::ffff:192.168.1.2']) {
    assert.equal(isPrivateLanAddress(value), false);
    assert.throws(() => createLanGateway({ address: value, prefixLength: 24, tls: { key, cert } }), TypeError);
  }
  assert.throws(() => createLanGateway({ address, prefixLength: 24 }), TypeError);
  assert.throws(() => createLanGateway({ address, tls: { key, cert } }), TypeError);
  assert.throws(() => createLanGateway({ address: '192.168.50.0', prefixLength: 24, tls: { key, cert } }), TypeError);
});

test('accepts protected PFX credentials and rejects a wrong PFX passphrase', async t => {
  const { request, pair } = await fixture(t, { tls: { pfx, passphrase } });
  const cookie = await pair();
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie } })).status, 200);
  assert.throws(() => createLanGateway({ address, prefixLength: 24, tls: { pfx, passphrase: 'wrong' } }));
});

test('plain HTTP cannot exchange pairing credentials or reach the backend', async t => {
  const { port, seen } = await fixture(t);
  const result = await new Promise(resolve => {
    const request = http.request({ hostname: '127.0.0.1', port, method: 'POST', path: '/pair', headers: { Host: `${address}:${port}`, 'Content-Type': 'application/json' } }, response => {
      response.resume(); resolve(response.statusCode);
    });
    request.once('error', () => resolve(null));
    request.end('{"ticket":"' + 'a'.repeat(43) + '"}');
  });
  assert.notEqual(result, 200);
  assert.equal(seen.length, 0);
});

test('TLS rejects the gateway certificate when its test CA is not trusted', async t => {
  const { port } = await fixture(t);
  await assert.rejects(new Promise((resolve, reject) => {
    const request = https.get({ hostname: '127.0.0.1', port, path: '/join', ca: [], agent: false,
      headers: { Host: `${address}:${port}` } }, response => { response.resume(); resolve(); });
    request.once('error', reject);
  }), cause => cause.code === 'DEPTH_ZERO_SELF_SIGNED_CERT' || cause.code === 'SELF_SIGNED_CERT_IN_CHAIN');
});

test('unauthenticated bootstrap contains no Spotify state and fragment is exchanged only over TLS', async t => {
  const { gateway, request, origin, seen } = await fixture(t);
  const ticket = gateway.createPairingTicket();
  assert.match(ticket.joinUrl, /^https:\/\/192\.168\.50\.10:\d+\/join#ticket=[A-Za-z0-9_-]{43}$/);
  assert.equal((await request('/')).headers.location, '/join');
  assert.equal((await request('/join')).status, 200);
  const script = await request('/join.js');
  assert.match(script.text, /history\.replaceState/);
  assert.match(script.text, /method:'POST'/);
  assert.doesNotMatch(script.text, /localStorage|sessionStorage/);
  assert.equal((await request('/join?ticket=' + ticket.ticket)).status, 401);
  assert.equal((await request('/api/queue')).status, 401);
  assert.equal(seen.length, 0);
  const pairRequest = headers => request('/pair', { method: 'POST', headers: { 'Content-Type': 'application/json', ...headers }, body: JSON.stringify({ ticket: ticket.ticket }) });
  assert.equal((await pairRequest({})).status, 403);
  assert.equal((await pairRequest({ Origin: 'https://evil.example' })).status, 403);
  const response = await pairRequest({ Origin: origin });
  assert.equal(response.status, 200);
  assert.match(response.headers['set-cookie'][0], /; Secure; HttpOnly; SameSite=Strict$/);
  assert.equal(response.text.includes(ticket.ticket), false);
  assert.equal((await pairRequest({ Origin: origin })).status, 401);
});

test('host, actual private source subnet and browser Origin are enforced before authentication', async t => {
  const { request, pair, origin, setPeer } = await fixture(t);
  const cookie = await pair();
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie, Host: 'evil.example' } })).status, 403);
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie, Origin: 'https://evil.example' } })).status, 403);
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie, Origin: origin, 'Sec-Fetch-Site': 'cross-site' } })).status, 403);
  for (const peer of ['8.8.8.8', '127.0.0.1', '100.64.1.2', '192.168.51.20', '::ffff:192.168.50.20', '192.168.50.255']) {
    setPeer(peer);
    assert.equal((await request('/api/queue', { headers: { Cookie: cookie, 'X-Forwarded-For': '192.168.50.20' } })).status, 403);
  }
});

test('shared pairing links allow only the exact cross-site top-level landing document', async t => {
  const { request, pair, origin, gateway, seen } = await fixture(t);
  const navigation = { 'Sec-Fetch-Site': 'cross-site', 'Sec-Fetch-Mode': 'navigate', 'Sec-Fetch-Dest': 'document' };
  const landing = await request('/join', { headers: navigation });
  assert.equal(landing.status, 200);
  assert.match(landing.headers['content-type'], /^text\/html/);
  assert.equal(landing.headers['set-cookie'], undefined);
  for (const path of ['/join.js', '/join?ticket=arbitrary', '/join/', '/a/../join', '/%6aoin']) {
    assert.equal((await request(path, { headers: navigation })).status, 403, path);
  }
  for (const headers of [
    { ...navigation, 'Sec-Fetch-Mode': 'cors' },
    { ...navigation, 'Sec-Fetch-Dest': 'iframe' },
    { 'Sec-Fetch-Site': 'cross-site' },
    { ...navigation, Origin: 'https://foreign.example' }
  ]) assert.equal((await request('/join', { headers })).status, 403);
  const cookie = await pair();
  assert.equal((await request('/api/queue', { headers: { ...navigation, Cookie: cookie } })).status, 403);
  const ticket = gateway.createPairingTicket();
  const body = JSON.stringify({ ticket: ticket.ticket });
  const headers = { ...navigation, Origin: origin, 'Content-Type': 'application/json' };
  assert.equal((await request('/pair', { method: 'POST', headers, body })).status, 403);
  assert.equal((await request('/pair', { method: 'POST', headers: { Origin: origin, 'Content-Type': 'application/json' }, body })).status, 200);
  assert.equal(seen.length, 0);
});

test('allowlisted guest reads strip owner state, configuration, secrets and all backend auth headers', async t => {
  const { pair, request, seen } = await fixture(t);
  const cookie = await pair();
  const connection = await request('/api/connection', { headers: { Cookie: cookie + '; eventq_owner=PRIVATE', Authorization: 'Bearer PRIVATE', 'X-Event-Q-Organizer': '1' } });
  assert.equal(connection.status, 200);
  assert.equal(connection.json().owner, false);
  assert.deepEqual(connection.json().capabilities, { organizer: false, editLibrary: false, manageNetwork: false });
  assert.equal(JSON.stringify(connection.json()).includes('PRIVATE'), false);
  for (const header of ['set-cookie', 'authorization', 'location']) assert.equal(connection.headers[header], undefined);
  for (const header of ['cookie', 'authorization', 'origin', 'x-event-q-organizer']) assert.equal(seen[0].headers[header], undefined);
  assert.match(seen[0].headers.host, /^127\.0\.0\.1:\d+$/);
  const library = await request('/api/library', { headers: { Cookie: cookie } });
  assert.equal(library.json().canEdit, false);
  assert.equal(library.text.includes('PRIVATE'), false);
  assert.equal((await request('/api/playlists/demo-list/tracks?offset=0', { headers: { Cookie: cookie } })).status, 200);
  assert.equal((await request('/api/tracks/demo-track/radio?offset=0', { headers: { Cookie: cookie } })).status, 200);
});

test('organizer, OAuth, guard, bridge, library writes and unknown proxy destinations are never forwarded', async t => {
  const { pair, request, origin, seen } = await fixture(t);
  const cookie = await pair();
  for (const path of ['/organizer', '/organizer.js', '/protection', '/protection.js', '/auth/spotify/start', '/auth/spotify/callback', '/api/protection', '/api/spotify/devices', '/api/bridge', '/health']) {
    assert.equal((await request(path, { headers: { Cookie: cookie } })).status, 404, path);
  }
  for (const path of ['/api/spotify/config', '/api/protection/unlock', '/api/history/reset', '/api/library/add', '/api/library/visibility', '/api/library/remove', '/api/queue/policy', '/api/player/next', '/api/plan/send']) {
    assert.equal((await request(path, { method: 'POST', headers: { Cookie: cookie, Origin: origin, 'Content-Type': 'application/json', 'X-Event-Q-Organizer': '1', 'X-Event-Q-Library': '1' }, body: '{}' })).status, 404, path);
  }
  for (const path of ['/api/queue?destination=http://evil.example', '/api/tracks?q=a&q=b', '/api/queue/../spotify/devices', '/api/%73potify/devices', '//evil.example/api/queue']) {
    assert.equal((await request(path, { headers: { Cookie: cookie } })).status, 400, path);
  }
  assert.equal(seen.length, 0);
});

test('real loopback guest queue route retains idempotency and never changes playback', async t => {
  const app = createApp();
  const { pair, request, origin } = await fixture(t, { backend: app });
  const firstCookie = await pair();
  const secondCookie = await pair();
  const post = (cookie, trackId, idempotency = 'same-key-123456') => request('/api/queue', { method: 'POST',
    headers: { Cookie: cookie, Origin: origin, 'Content-Type': 'application/json', 'Idempotency-Key': idempotency }, body: JSON.stringify({ trackId }) });
  const before = (await request('/api/playback', { headers: { Cookie: firstCookie } })).json();
  assert.equal((await post(firstCookie, 'demo-1')).status, 201);
  assert.equal((await post(firstCookie, 'demo-1')).status, 200);
  // The same incoming key from another guest is a distinct logical request.
  assert.equal((await post(secondCookie, 'demo-2')).status, 201);
  const queue = (await request('/api/queue', { headers: { Cookie: firstCookie } })).json();
  assert.deepEqual(queue.items.map(item => item.track.id), ['demo-1', 'demo-2']);
  const after = (await request('/api/playback', { headers: { Cookie: firstCookie } })).json();
  assert.equal(after.trackId, before.trackId);
  assert.equal(after.isPlaying, before.isPlaying);
  assert.equal((await request('/api/queue', { method: 'POST', headers: { Cookie: firstCookie, 'Content-Type': 'application/json', 'Idempotency-Key': 'valid-key-12345' }, body: '{"trackId":"demo-3"}' })).status, 403);
});

test('backend errors are sanitized and ambiguous writes are sent once with no automatic retry', async t => {
  let attempts = 0;
  const backend = http.createServer((req, res) => {
    attempts++;
    if (req.method === 'POST') { req.resume(); req.once('end', () => res.destroy()); return; }
    res.writeHead(409, { 'Content-Type': 'application/json', 'Set-Cookie': 'PRIVATE' });
    res.end(JSON.stringify({ mode: 'spotify', error: { code: 'QUEUE_CONFLICT', message: 'PRIVATE /secret/path token=PRIVATE', deliveryUnknown: true } }));
  });
  const { request, pair, origin } = await fixture(t, { backend });
  const cookie = await pair();
  const read = await request('/api/queue', { headers: { Cookie: cookie } });
  assert.equal(read.status, 409);
  assert.equal(read.json().error.code, 'QUEUE_CONFLICT');
  assert.equal(read.text.includes('PRIVATE'), false);
  const response = await request('/api/queue', { method: 'POST', headers: { Cookie: cookie, Origin: origin, 'Content-Type': 'application/json', 'Idempotency-Key': 'once-only-1234' }, body: '{"trackId":"demo-1"}' });
  assert.equal(response.status, 502);
  assert.equal(response.json().error.deliveryUnknown, true);
  assert.equal(attempts, 2);
});

test('guest move and remove preserve revision bodies and namespace write keys without privileged headers', async t => {
  const { pair, request, seen, origin } = await fixture(t);
  const cookie = await pair();
  for (const [path, body] of [
    ['/api/queue/move', { entryId: 'spotify:uid:one', beforeId: 'spotify:uid:two', revision: 'revision-one' }],
    ['/api/queue/remove', { entryId: 'spotify:uid:one', revision: 'revision-two' }]
  ]) {
    const response = await request(path, { method: 'POST', headers: { Cookie: cookie, Origin: origin,
      'Content-Type': 'application/json', 'Idempotency-Key': 'same-write-key-123', 'X-Event-Q-Organizer': '1' }, body: JSON.stringify(body) });
    assert.equal(response.status, 200);
    const forwarded = seen.at(-1);
    assert.equal(forwarded.path, path);
    assert.deepEqual(JSON.parse(forwarded.body), body);
    assert.match(forwarded.headers['idempotency-key'], /^[a-f0-9]{64}$/);
    assert.equal(forwarded.headers['x-event-q-organizer'], undefined);
    assert.equal(forwarded.headers.cookie, undefined);
    assert.equal(forwarded.headers.origin, undefined);
  }
  assert.equal(seen[0].headers['idempotency-key'], seen[1].headers['idempotency-key']);
});

test('malformed pairing bodies are throttled and stale tickets cannot establish sessions', async t => {
  let at = 1000;
  const { request, gateway, origin } = await fixture(t, { now: () => at, ticketTtlMs: 1000, pairingsPerMinute: 2 });
  const stale = gateway.createPairingTicket();
  at += 1001;
  const post = body => request('/pair', { method: 'POST', headers: { Origin: origin, 'Content-Type': 'application/json' }, body });
  assert.equal((await post(JSON.stringify({ ticket: stale.ticket }))).status, 401);
  assert.equal((await post('{')).status, 400);
  assert.equal((await post('{')).status, 429);
  assert.equal(gateway.status().clients, 0);
});

test('SSE is forwarded immediately, and revocation closes the stream and invalidates all tickets', async t => {
  const app = createApp();
  const { pair, request, gateway, port } = await fixture(t, { backend: app });
  const cookie = await pair();
  const pendingTicket = gateway.createPairingTicket();
  const stream = https.request({ hostname: '127.0.0.1', port, path: '/api/queue/events', ca: cert,
    headers: { Host: `${address}:${port}`, Cookie: cookie }, agent: false });
  stream.end();
  const [response] = await once(stream, 'response');
  assert.equal(response.statusCode, 200);
  assert.equal(response.socket.authorized, true);
  assert.match(response.headers['content-type'], /^text\/event-stream/);
  response.setEncoding('utf8');
  const [frame] = await once(response, 'data');
  assert.match(frame, /event: queue-changed/);
  const closed = new Promise(resolve => { response.once('close', resolve); response.on('error', () => {}); });
  gateway.revokeAll();
  await closed;
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie } })).status, 401);
  assert.equal(gateway.status().pendingTickets, 0);
  assert.equal(gateway.status().clients, 0);
  assert.ok(pendingTicket.ticket);
});

test('sessions and pairing expire, and gateway stop revokes credentials permanently', async t => {
  let at = 1000;
  const { request, pair, gateway } = await fixture(t, { now: () => at, sessionTtlMs: 10000, ticketTtlMs: 1000 });
  const cookie = await pair();
  const stale = gateway.createPairingTicket();
  at += 10001;
  assert.equal((await request('/api/queue', { headers: { Cookie: cookie } })).status, 401);
  assert.equal(gateway.status().pendingTickets, 0);
  await gateway.stop();
  assert.throws(() => gateway.createPairingTicket(), { code: 'GATEWAY_STOPPED' });
  assert.equal(gateway.status().active, false);
  assert.ok(stale.ticket);
});
