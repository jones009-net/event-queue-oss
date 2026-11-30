import test from 'node:test';
import assert from 'node:assert/strict';
import { createLanSessions, LAN_COOKIE } from '../src/lan-sessions.js';

const cookie = token => `${LAN_COOKIE}=${token}`;
test('pairing tickets are random, single use and expire independently from guest sessions', () => {
  let at = 1000;
  const store = createLanSessions({ now: () => at, ticketTtlMs: 100, sessionTtlMs: 1000 });
  const first = store.createPairingTicket();
  const second = store.createPairingTicket();
  assert.match(first.ticket, /^[A-Za-z0-9_-]{43}$/);
  assert.notEqual(first.ticket, second.ticket);
  const paired = store.pair(first.ticket, '192.168.50.20');
  assert.throws(() => store.pair(first.ticket, '192.168.50.20'), { code: 'PAIRING_INVALID' });
  at += 101;
  assert.throws(() => store.pair(second.ticket, '192.168.50.20'), { code: 'PAIRING_INVALID' });
  const session = store.authenticate(cookie(paired.token));
  assert.equal(JSON.stringify(session).includes(paired.token), false);
  at += 900;
  assert.throws(() => store.authenticate(cookie(paired.token)), { code: 'GUEST_REQUIRED' });
});

test('guest cookie is secure, unique and never accepted from duplicate cookie fields', () => {
  const store = createLanSessions();
  const paired = store.pair(store.createPairingTicket().ticket, '192.168.50.20');
  assert.match(store.cookie(paired.token), /^__Host-eventq_guest=.+; Path=\/; Max-Age=28800; Secure; HttpOnly; SameSite=Strict$/);
  assert.throws(() => store.authenticate(`${cookie(paired.token)}; ${cookie(paired.token)}`), { code: 'GUEST_REQUIRED' });
  assert.throws(() => store.authenticate('eventq_owner=' + paired.token), { code: 'GUEST_REQUIRED' });
  assert.throws(() => store.authenticate(cookie('a'.repeat(42))), { code: 'GUEST_REQUIRED' });
});

test('capacity, per-peer pairing attempts and per-session request limits are bounded', () => {
  let at = 0;
  const store = createLanSessions({ now: () => at, maxClients: 1, pairingsPerMinute: 2, writesPerMinute: 1, requestsPerMinute: 3 });
  assert.throws(() => store.pair('invalid', '192.168.50.20'), { code: 'PAIRING_INVALID' });
  assert.throws(() => store.pair('invalid', '192.168.50.20'), { code: 'PAIRING_INVALID' });
  assert.throws(() => store.pair(store.createPairingTicket().ticket, '192.168.50.20'), { code: 'PAIRING_THROTTLED' });
  const paired = store.pair(store.createPairingTicket().ticket, '192.168.50.21');
  assert.throws(() => store.pair(store.createPairingTicket().ticket, '192.168.50.22'), { code: 'GUEST_CAPACITY' });
  const session = store.authenticate(cookie(paired.token));
  store.acquire(session, { write: true })();
  assert.throws(() => store.acquire(session, { write: true }), { code: 'GUEST_THROTTLED' });
  at += 60001;
  const release = store.acquire(session, { write: true });
  release(); release();
  assert.equal(session.active, 0);
});

test('idempotency is stable within a guest session and separated between guests', () => {
  const store = createLanSessions();
  const one = store.authenticate(cookie(store.pair(store.createPairingTicket().ticket, '192.168.50.20').token));
  const two = store.authenticate(cookie(store.pair(store.createPairingTicket().ticket, '192.168.50.21').token));
  const key = store.idempotencyKey(one, 'request-123456');
  assert.match(key, /^[a-f0-9]{64}$/);
  assert.equal(key, store.idempotencyKey(one, 'request-123456'));
  assert.notEqual(key, store.idempotencyKey(two, 'request-123456'));
  const stale = store.createPairingTicket().ticket;
  store.revokeAll();
  assert.throws(() => store.authenticate(cookie(one.id)), { code: 'GUEST_REQUIRED' });
  assert.throws(() => store.acquire(one), { code: 'GUEST_REQUIRED' });
  assert.throws(() => store.pair(stale, '192.168.50.20'), { code: 'PAIRING_INVALID' });
  assert.deepEqual(store.status(), { clients: 0, pendingTickets: 0 });
});

test('session, ticket, request and concurrent stream limits cannot be disabled', () => {
  for (const options of [{ sessionTtlMs: 28800001 }, { ticketTtlMs: 300001 }, { maxClients: 129 }, { writesPerMinute: 0 }]) assert.throws(() => createLanSessions(options), TypeError);
  const store = createLanSessions();
  const session = store.authenticate(cookie(store.pair(store.createPairingTicket().ticket, '192.168.50.20').token));
  const releaseOne = store.acquire(session, { stream: true });
  store.acquire(session, { stream: true });
  assert.throws(() => store.acquire(session, { stream: true }), { code: 'GUEST_BUSY' });
  releaseOne();
  store.acquire(session, { stream: true })();
});
