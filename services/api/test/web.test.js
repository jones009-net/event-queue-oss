import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtemp, mkdir, rm, writeFile, symlink } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve, sep } from 'node:path';
import { createApp } from '../src/app.js';

async function webFixture(t) {
  const root = await mkdtemp(join(tmpdir(), 'event-q-web-'));
  const web = join(root, 'web');
  await mkdir(web);
  await writeFile(join(web, 'index.html'), '<!doctype html><title>Event-Q test</title>');
  await writeFile(join(web, 'main.dart.js'), 'console.log("local demo");');
  await writeFile(join(web, 'engine.wasm'), new Uint8Array([0, 97, 115, 109]));
  await writeFile(join(web, '.hidden'), 'not public');
  await writeFile(join(root, 'secret.txt'), 'outside web root');
  const app = createApp({ webDirectory: web });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(async () => {
    await new Promise(resolve => app.close(resolve));
    assert.ok(resolve(root).startsWith(resolve(tmpdir()) + sep));
    assert.ok(root.includes('event-q-web-'));
    await rm(root, { recursive: true, force: true });
  });
  const port = app.address().port;
  return { root, web, port, base: `http://127.0.0.1:${port}` };
}

function rawRequest(port, path, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path, headers }, res => {
      const chunks = [];
      res.on('data', chunk => chunks.push(chunk));
      res.on('end', () => resolve({ status: res.statusCode, body: Buffer.concat(chunks).toString('utf8') }));
    });
    req.once('error', reject);
    req.end();
  });
}

test('web build serves local HTML, JavaScript and Wasm with correct MIME and cache rules', async t => {
  const { base } = await webFixture(t);
  assert.deepEqual(await fetch(`${base}/health`).then(r => r.json()), { status: 'ok', mode: 'demo', web: true });
  const html = await fetch(base);
  assert.equal(html.status, 200);
  assert.match(html.headers.get('content-type'), /text\/html/);
  assert.equal(html.headers.get('cache-control'), 'no-store');
  assert.equal(html.headers.get('x-frame-options'), 'DENY');
  assert.match(await html.text(), /Event-Q test/);
  const js = await fetch(`${base}/main.dart.js`);
  assert.match(js.headers.get('content-type'), /(?:text|application)\/javascript/);
  assert.equal(js.headers.get('cache-control'), 'no-cache');
  assert.equal(js.headers.get('access-control-allow-origin'), null);
  const wasm = await fetch(`${base}/engine.wasm`, { method: 'HEAD' });
  assert.equal(wasm.status, 200);
  assert.equal(wasm.headers.get('content-type'), 'application/wasm');
  assert.equal(await wasm.text(), '');
});

test('same-origin browser POST adds once, foreign origins and forged hosts remain denied', async t => {
  const { base, port } = await webFixture(t);
  const post = (origin, key = 'web-request-1', host) => fetch(`${base}/api/queue`, {
    method: 'POST',
    headers: { Origin: origin, 'Content-Type': 'application/json', 'Idempotency-Key': key, ...(host ? { Host: host } : {}) },
    body: JSON.stringify({ trackId: 'demo-2' })
  });
  assert.equal((await post(base)).status, 201);
  assert.equal((await post(base)).status, 200);
  assert.equal((await post('http://evil.example', 'web-foreign')).status, 403);
  assert.equal((await post('null', 'web-file-origin')).status, 403);
  assert.equal((await post(`http://127.0.0.1:${port + 1}`, 'web-other-port')).status, 403);
  // Raw HTTP verifies Host cannot authorize an attacker-controlled origin.
  assert.equal((await rawRequest(port, '/health', { Host: 'evil.example', Origin: 'http://evil.example' })).status, 403);
  assert.equal((await rawRequest(port, '/health', { Host: `localhost:${port}`, Origin: `http://localhost:${port}` })).status, 200);
  const queue = await fetch(`${base}/api/queue`).then(r => r.json());
  assert.equal(queue.items.length, 1);
  assert.equal(queue.currentlyPlaying, null);
});

test('SPA fallback is limited to document routes and never hides missing API or assets', async t => {
  const { base } = await webFixture(t);
  assert.equal((await fetch(`${base}/wishes`, { headers: { Accept: 'text/html' } })).status, 200);
  assert.equal((await fetch(`${base}/wishes`)).status, 404);
  assert.equal((await fetch(`${base}/missing.js`, { headers: { Accept: 'text/html' } })).status, 404);
  assert.equal((await fetch(`${base}/api/missing`, { headers: { Accept: 'text/html' } })).status, 404);
  assert.equal((await fetch(`${base}/health/missing`, { headers: { Accept: 'text/html' } })).status, 404);
  assert.equal((await fetch(`${base}/main.dart.js`, { method: 'POST' })).status, 404);
});

test('encoded traversal, hidden files and junctions cannot expose repository files', async t => {
  const { root, web, port } = await webFixture(t);
  for (const path of ['/../secret.txt', '/%2e%2e/secret.txt', '/%2e%2e%2fsecret.txt', '/..%5csecret.txt', '/.hidden', '/%00bad']) {
    const response = await rawRequest(port, path);
    assert.equal(response.status, 400, path);
    assert.doesNotMatch(response.body, /outside web root|not public/);
  }
  // Directory junctions on Windows do not require developer-mode symlink privileges.
  await symlink(root, join(web, 'outside'), process.platform === 'win32' ? 'junction' : 'dir');
  const escaped = await rawRequest(port, '/outside/secret.txt');
  assert.equal(escaped.status, 403);
  assert.doesNotMatch(escaped.body, /outside web root/);
});
