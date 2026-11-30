import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';
import { createPartyProtection } from '../src/party-protection.js';
import { createPlayerProtection } from '../src/player-protection.js';

const password = 'Test only! 47';
function fakeGuard() {
  let locked = false;
  const calls = [];
  return { calls, status: () => ({ available: true, connected: true, locked, protectedWindows: locked ? 1 : 0 }),
    async read() { return this.status(); },
    async setLocked(value) { calls.push(value); locked = value; return this.status(); },
    close() {} };
}

test('configured protection controls native guard and lease expiry without player commands', async t => {
  let now = 1000;
  const party = createPartyProtection({ file: null, now: () => now, unlockLeaseMs: 1000 });
  const guard = fakeGuard();
  const protection = createPlayerProtection({ party, guard });
  t.after(() => protection.close());
  await protection.configure(password);
  assert.equal(protection.status().locked, false);
  assert.equal(protection.status().guard.locked, false);
  now += 100000;
  assert.equal(protection.status().locked, false, 'first setup never silently activates');
  await protection.lock();
  assert.equal(protection.status().guard.protectedWindows, 1);
  await assert.rejects(protection.unlock('incorrect test'), error => error.status === 401);
  assert.equal(protection.status().guard.locked, true);
  await protection.unlock(password);
  assert.equal(protection.status().guard.locked, false);
  now += 1001;
  assert.equal(protection.status().locked, true);
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(protection.status().guard.locked, true);
});

test('native failure never reports a confirmed unlock', async t => {
  const party = createPartyProtection({ file: null });
  const guard = fakeGuard();
  const protection = createPlayerProtection({ party, guard });
  t.after(() => protection.close());
  await protection.configure(password);
  await protection.lock();
  const original = guard.setLocked;
  guard.setLocked = async value => { if (!value) throw new Error('Fake disconnected'); return original.call(guard, value); };
  await assert.rejects(protection.unlock(password));
  assert.equal(protection.status().locked, true);
});

test('password routes protect organizer bootstrap while guest queue actions remain available', async t => {
  const guard = fakeGuard();
  const protection = createPlayerProtection({ party: createPartyProtection({ file: null }), guard });
  const track = { id: 'A'.repeat(22), title: 'Fixture', artist: 'Fixture', durationMs: 180000 };
  const items = [];
  const provider = { mode: 'spotify', async queue() { return { currentlyPlaying: track, items }; },
    async search() { return [track]; }, async add() { const item = { id: crypto.randomUUID(), track, addedAt: new Date().toISOString() }; items.push(item); return item; } };
  const spotify = { provider, generation: 1, auth: { requireOwner(req) { if (req.headers.cookie !== 'test-owner=1') throw Object.assign(new Error('Owner required'), { status: 401 }); } } };
  const app = createApp({ provider, spotify, protection });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => { protection.close(); return new Promise(resolve => app.close(resolve)); });
  const base = `http://127.0.0.1:${app.address().port}`;
  const post = (path, body, owner = false, origin = base) => fetch(base + path, { method: 'POST', headers: {
    Origin: origin, 'Content-Type': 'application/json', 'X-Event-Q-Organizer': '1', ...(owner ? { Cookie: 'test-owner=1' } : {})
  }, body: JSON.stringify(body) });
  assert.equal((await post('/api/protection/setup', { password, confirmPassword: password })).status, 401);
  assert.equal((await post('/api/protection/setup', { password, confirmPassword: 'mismatch' }, true)).status, 400);
  assert.equal((await post('/api/protection/setup', { password, confirmPassword: password }, true, 'https://evil.example')).status, 403);
  assert.equal((await post('/api/protection/setup', { password, confirmPassword: password }, true)).status, 200);
  assert.equal((await post('/api/protection/lock', {})).status, 200);
  for (const path of ['/api/spotify/config', '/api/spotify/disconnect', '/api/history/reset', '/api/queue/policy']) {
    assert.equal((await post(path, {}, true)).status, 423);
  }
  assert.equal((await fetch(base + '/auth/spotify/start')).status, 423);
  const organizer = await fetch(base + '/organizer', { redirect: 'manual' });
  assert.equal(organizer.status, 302);
  assert.equal(organizer.headers.get('location'), '/protection');
  const queue = await fetch(base + '/api/queue', { method: 'POST', headers: { 'Content-Type': 'application/json', 'Idempotency-Key': 'guest-protected-queue' }, body: JSON.stringify({ trackId: track.id }) });
  assert.equal(queue.status, 201);
  assert.equal(items.length, 1);
  assert.equal((await post('/api/protection/unlock', { password: 'incorrect test' })).status, 401);
  const unlocked = await post('/api/protection/unlock', { password });
  assert.equal(unlocked.status, 200);
  const state = await unlocked.json();
  assert.equal(state.owner, false, 'password unlock does not forge a Spotify owner cookie');
  assert.equal(state.locked, false);
  assert.equal(state.guard.locked, false);
  assert.equal(JSON.stringify(state).includes(password), false);
});
