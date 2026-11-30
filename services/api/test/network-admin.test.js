import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { createApp } from '../src/app.js';
import { createLocalRuntime } from '../src/local-runtime.js';

const failure = (status, code, message = code) => Object.assign(new Error(message), { status, code });
const actions = ['enable', 'pair', 'revoke', 'disable'];
const ownerCookie = 'eventq_owner=PUBLIC-TEST-OWNER';
async function fixture(t, { owner = true, locked = false, available = true, onAuthorization } = {}) {
  const calls = [];
  const state = { enabled: true, active: true, address: '192.168.50.10', clients: 1, pendingTickets: 0,
    certificate: { fingerprint: 'PUBLIC-FINGERPRINT' }, networks: [{ address: '192.168.50.10', prefixLength: 24 }] };
  let pairing = { ticket: 'a'.repeat(43), joinUrl: 'https://192.168.50.10:8788/join#ticket=' + 'a'.repeat(43), expiresAt: 300000 };
  const lanControl = {
    async status() { calls.push(['status']); return state; },
    async rootCertificate() { calls.push(['certificate']); return Buffer.from('PUBLIC ROOT CERTIFICATE'); },
    async enable(address) { calls.push(['enable', address]); return state; },
    async pair() { calls.push(['pair']); return pairing; },
    async revoke() { calls.push(['revoke']); return state; },
    async disable() { calls.push(['disable']); return { ...state, enabled: false, active: false }; }
  };
  const spotify = { generation: 1, auth: { requireOwner(req) {
    if (!owner || req.headers.cookie !== ownerCookie) throw failure(401, 'ORGANIZER_REQUIRED');
  } } };
  const protection = { status: () => ({ configured: true, locked }), refresh: async () => ({ configured: true, locked }),
    requireUnlocked() { if (locked) throw failure(423, 'PARTY_PROTECTION_LOCKED'); onAuthorization?.(); } };
  const app = createApp({ spotify, protection, ...(available ? { lanControl } : {}) });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => { app.closeAllConnections(); return new Promise(resolve => app.close(resolve)); });
  const port = app.address().port;
  const origin = `http://127.0.0.1:${port}`;
  function request(path, { method = 'GET', headers = {}, body } = {}) {
    return new Promise((resolve, reject) => {
      const req = http.request({ hostname: '127.0.0.1', port, path, method, headers, agent: false }, response => {
        const chunks = [];
        response.on('data', chunk => chunks.push(chunk));
        response.once('error', reject);
        response.once('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve({ status: response.statusCode, headers: response.headers, text, json: () => JSON.parse(text) });
        });
      });
      req.once('error', reject); req.end(body);
    });
  }
  const post = (action, body = action === 'enable' ? { address: '192.168.50.10' } : {}, headers = {}) => request('/api/lan/' + action, {
    method: 'POST', headers: { Origin: origin, Cookie: ownerCookie, 'X-Event-Q-Organizer': '1', 'Content-Type': 'application/json', ...headers }, body: JSON.stringify(body)
  });
  return { app, calls, origin, request, post, setLocked: value => { locked = value; },
    setPairing: value => { pairing = value; } };
}

test('local setup documents contain no pairing credentials or external script/QR service', async t => {
  const { request, calls } = await fixture(t);
  const page = await request('/network');
  assert.equal(page.status, 200);
  assert.match(page.headers['content-type'], /^text\/html/);
  assert.match(page.text, /id="network"/);
  assert.match(page.text, /Keine Zertifikatswarnung übergehen/);
  assert.doesNotMatch(page.text, /<script[^>]+src=["']https?:|<img[^>]+src=["']https?:/i);
  const script = await request('/network.js');
  assert.equal(script.status, 200);
  assert.match(script.headers['content-type'], /^text\/javascript/);
  assert.doesNotMatch(script.text, /https?:\/\/|localStorage|sessionStorage|innerHTML|console\./);
  assert.match(script.text, /X-Event-Q-Organizer/);
  assert.match(script.text, /clearPairing/);
  assert.equal(calls.length, 0);
});

test('network status and public CA download are loopback reads, and no private TLS file has a route', async t => {
  const { request, calls } = await fixture(t, { owner: false, locked: true });
  const status = await request('/api/lan');
  assert.equal(status.status, 200);
  assert.equal(status.json().active, true);
  assert.equal(status.headers['cache-control'], 'no-store');
  const certificate = await request('/api/lan/certificate');
  assert.equal(certificate.status, 200);
  assert.equal(certificate.text, 'PUBLIC ROOT CERTIFICATE');
  assert.equal(certificate.headers['content-type'], 'application/pkix-cert');
  assert.match(certificate.headers['content-disposition'], /^attachment; filename="Event-Q-WLAN\.cer"$/);
  assert.equal(certificate.headers['cache-control'], 'no-store');
  for (const path of ['/api/lan/server.pfx', '/api/lan/passphrase', '/api/lan/root.key', '/.local/lan/server.pfx']) assert.equal((await request(path)).status, 404);
  assert.deepEqual(calls, [['status'], ['certificate']]);
});

test('every WLAN mutation requires the current Spotify owner even with correct local CSRF headers', async t => {
  const { post, calls } = await fixture(t, { owner: false });
  for (const action of actions) {
    const response = await post(action);
    assert.equal(response.status, 401, action);
    assert.equal(response.json().error.code, 'ORGANIZER_REQUIRED');
  }
  assert.deepEqual(calls, []);
});

test('stale or missing owner cookies cannot create, revoke or disable guest sessions', async t => {
  const { post, calls } = await fixture(t);
  for (const Cookie of ['', 'eventq_owner=STALE', 'eventq_guest=PUBLIC-TEST-OWNER']) {
    for (const action of actions) assert.equal((await post(action, undefined, { Cookie })).status, 401);
  }
  assert.deepEqual(calls, []);
});

test('locked protection blocks all WLAN mutations for an otherwise valid Spotify owner', async t => {
  const { post, calls, setLocked } = await fixture(t, { locked: true });
  for (const action of actions) assert.equal((await post(action)).status, 423, action);
  assert.deepEqual(calls, []);
  setLocked(false);
  assert.equal((await post('enable')).status, 200);
  assert.deepEqual(calls, [['enable', '192.168.50.10']]);
});

test('locking protection while a chunked management body is pending prevents the eventual action', async t => {
  let authorizationChecked;
  const checked = new Promise(resolve => { authorizationChecked = resolve; });
  const { origin, calls, setLocked } = await fixture(t, { onAuthorization: authorizationChecked });
  let finishBody;
  const response = new Promise((resolve, reject) => {
    const req = http.request(origin + '/api/lan/enable', { method: 'POST', headers: {
      Origin: origin, Cookie: ownerCookie, 'X-Event-Q-Organizer': '1', 'Content-Type': 'application/json'
    } }, res => { res.resume(); res.once('end', () => resolve(res.statusCode)); });
    req.once('error', reject);
    req.write('{"address":');
    finishBody = () => req.end('"192.168.50.10"}');
  });
  await checked;
  setLocked(true);
  finishBody();
  assert.equal(await response, 423);
  assert.deepEqual(calls, []);
});

test('exact same-origin and explicit organizer marker reject CSRF before any management action', async t => {
  const { post, calls, origin } = await fixture(t);
  for (const headers of [
    { Origin: '' }, { Origin: 'https://evil.example' }, { Origin: origin.replace('127.0.0.1', 'localhost') },
    { Origin: origin.replace('http:', 'https:') }, { 'X-Event-Q-Organizer': '' }, { 'X-Event-Q-Organizer': 'true' }
  ]) for (const action of actions) assert.equal((await post(action, undefined, headers)).status, 403, JSON.stringify(headers) + action);
  assert.deepEqual(calls, []);
});

test('foreign Host or browser Origin cannot read local network administration or its certificate', async t => {
  const { request, post, calls } = await fixture(t);
  for (const path of ['/network', '/network.js', '/api/lan', '/api/lan/certificate']) {
    assert.equal((await request(path, { headers: { Host: '192.168.50.10:8787' } })).status, 403, path);
    assert.equal((await request(path, { headers: { Origin: 'https://evil.example' } })).status, 403, path);
  }
  for (const action of actions) assert.equal((await post(action, undefined, { Host: 'evil.example' })).status, 403);
  assert.deepEqual(calls, []);
});

test('management request schemas reject extra privileged values and malformed JSON without invoking control', async t => {
  const { request, post, calls, origin } = await fixture(t);
  for (const body of [null, [], '192.168.50.10', {}, { address: 123 }, { address: '192.168.50.10', port: 80 }, { address: '192.168.50.10', tls: { key: 'PRIVATE' } }]) {
    assert.equal((await post('enable', body)).status, 400);
  }
  for (const action of ['pair', 'revoke', 'disable']) for (const body of [null, [], { ticket: 'ARBITRARY' }, { all: true }]) assert.equal((await post(action, body)).status, 400);
  const headers = { Origin: origin, Cookie: ownerCookie, 'X-Event-Q-Organizer': '1', 'Content-Type': 'application/json' };
  assert.equal((await request('/api/lan/enable', { method: 'POST', headers, body: '{' })).status, 400);
  assert.equal((await request('/api/lan/pair', { method: 'POST', headers: { ...headers, 'Content-Type': 'text/plain' }, body: '{}' })).status, 415);
  assert.equal((await request('/api/lan/enable', { method: 'POST', headers, body: JSON.stringify({ address: 'x'.repeat(1100) }) })).status, 413);
  assert.deepEqual(calls, []);
});

test('authorized routes call only their intended action and generate QR locally from the one-time join URL', async t => {
  const { post, calls, setPairing } = await fixture(t);
  t.mock.method(globalThis, 'fetch', async () => { throw new Error('QR creation cannot make an external fetch.'); });
  assert.equal((await post('enable')).status, 200);
  const paired = await post('pair');
  assert.equal(paired.status, 200);
  const first = paired.json();
  assert.equal(first.joinUrl, 'https://192.168.50.10:8788/join#ticket=' + 'a'.repeat(43));
  assert.match(first.qrSvg, /^<svg\s/);
  assert.match(first.qrSvg, /<path|<rect/);
  assert.doesNotMatch(first.qrSvg, /<script|<image|href=|onload=|foreignObject/i);
  assert.equal(paired.headers['cache-control'], 'no-store');
  setPairing({ ticket: 'b'.repeat(43), joinUrl: 'https://192.168.50.10:8788/join#ticket=' + 'b'.repeat(43), expiresAt: 310000 });
  const second = (await post('pair')).json();
  assert.notEqual(second.qrSvg, first.qrSvg);
  assert.equal((await post('revoke')).status, 200);
  assert.equal((await post('disable')).json().active, false);
  assert.deepEqual(calls, [['enable', '192.168.50.10'], ['pair'], ['pair'], ['revoke'], ['disable']]);
});

test('missing management service fails closed and unsupported methods never become actions', async t => {
  const { request, post, calls } = await fixture(t, { available: false });
  for (const path of ['/api/lan', '/api/lan/certificate']) assert.equal((await request(path)).status, 503);
  for (const action of actions) assert.equal((await post(action)).status, 503);
  assert.equal((await request('/api/lan/enable')).status, 404);
  assert.equal((await request('/api/lan/pair', { method: 'DELETE' })).status, 404);
  assert.deepEqual(calls, []);
});

test('local runtime starts configured WLAN only after loopback listen and closes it with protection', async t => {
  const previousClientId = process.env.SPOTIFY_CLIENT_ID;
  process.env.SPOTIFY_CLIENT_ID = '';
  t.after(() => { if (previousClientId === undefined) delete process.env.SPOTIFY_CLIENT_ID; else process.env.SPOTIFY_CLIENT_ID = previousClientId; });
  const calls = [];
  const lanControl = { async startConfigured() { calls.push('start'); }, async close() { calls.push('close'); } };
  const protection = { close() { calls.push('protection-close'); } };
  const app = createLocalRuntime({ mode: 'demo', desktop: false, lanControl, protection });
  assert.deepEqual(calls, []);
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  assert.deepEqual(calls, ['start']);
  await new Promise(resolve => app.close(resolve));
  assert.deepEqual(calls, ['start', 'close', 'protection-close']);
});

test('runtime close callback waits for LAN shutdown after the loopback listener has closed', async t => {
  const previousClientId = process.env.SPOTIFY_CLIENT_ID;
  process.env.SPOTIFY_CLIENT_ID = '';
  t.after(() => { if (previousClientId === undefined) delete process.env.SPOTIFY_CLIENT_ID; else process.env.SPOTIFY_CLIENT_ID = previousClientId; });
  let releaseLan;
  const pendingLan = new Promise(resolve => { releaseLan = resolve; });
  t.after(() => releaseLan());
  const app = createLocalRuntime({ mode: 'demo', desktop: false, protection: { close() {} },
    lanControl: { async startConfigured() {}, close() { return pendingLan; } }
  });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  const backendClosed = once(app, 'close');
  let callbackCompleted = false;
  const closed = new Promise(resolve => {
    const returned = app.close(cause => { callbackCompleted = true; resolve(cause); });
    assert.equal(returned, app);
  });
  await backendClosed;
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(callbackCompleted, false);
  releaseLan();
  assert.equal(await closed, null);
  assert.equal(callbackCompleted, true);
});

test('WLAN startup failure leaves the loopback runtime alive and logs a fixed local setup message', async t => {
  const previousClientId = process.env.SPOTIFY_CLIENT_ID;
  process.env.SPOTIFY_CLIENT_ID = '';
  t.after(() => { if (previousClientId === undefined) delete process.env.SPOTIFY_CLIENT_ID; else process.env.SPOTIFY_CLIENT_ID = previousClientId; });
  const errors = [];
  t.mock.method(console, 'error', message => { errors.push(message); });
  const app = createLocalRuntime({ mode: 'demo', desktop: false,
    lanControl: { async startConfigured() { throw new Error('PRIVATE PFX AND SECRET'); }, async close() {} },
    protection: { status: () => ({ locked: false }), close() {} }
  });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  await new Promise(resolve => setImmediate(resolve));
  const response = await fetch(`http://127.0.0.1:${app.address().port}/health`);
  assert.equal(response.status, 200);
  assert.equal(errors.length, 1);
  assert.match(errors[0], /\/network/);
  assert.equal(errors[0].includes('PRIVATE'), false);
});
