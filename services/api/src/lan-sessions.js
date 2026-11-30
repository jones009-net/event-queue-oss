import { createHash, randomBytes } from 'node:crypto';

export const LAN_COOKIE = '__Host-eventq_guest';
const secret = () => randomBytes(32).toString('base64url');
const hash = value => createHash('sha256').update(value).digest('hex');
const fail = (status, code) => Object.assign(new Error(code), { status, code });
const validSecret = value => typeof value === 'string' && /^[A-Za-z0-9_-]{43}$/.test(value);

/** Memory only: raw tickets and cookies are returned once, never retained. */
export function createLanSessions({ now = Date.now, sessionTtlMs = 8 * 60 * 60 * 1000,
  ticketTtlMs = 5 * 60 * 1000, maxClients = 32, maxTickets = 16,
  requestsPerMinute = 240, writesPerMinute = 30, pairingsPerMinute = 12 } = {}) {
  if (![sessionTtlMs, ticketTtlMs, maxClients, maxTickets, requestsPerMinute, writesPerMinute, pairingsPerMinute].every(value => Number.isInteger(value) && value > 0) ||
      sessionTtlMs > 8 * 60 * 60 * 1000 || ticketTtlMs > 5 * 60 * 1000 || maxClients > 128 || maxTickets > 64) throw new TypeError('Invalid LAN session limits.');
  const sessions = new Map();
  const tickets = new Map();
  const attempts = new Map();
  function sweep() {
    const at = now();
    for (const [key, value] of sessions) if (value.expiresAt <= at) sessions.delete(key);
    for (const [key, value] of tickets) if (value <= at) tickets.delete(key);
    for (const [key, value] of attempts) if (value.until <= at) attempts.delete(key);
  }
  function createPairingTicket() {
    sweep();
    if (tickets.size >= maxTickets) throw fail(429, 'PAIRING_CAPACITY');
    const ticket = secret();
    const expiresAt = now() + ticketTtlMs;
    tickets.set(hash(ticket), expiresAt);
    return { ticket, expiresAt };
  }
  function allowPairing(address) {
    sweep();
    let rate = attempts.get(address);
    if (!rate) {
      if (attempts.size >= 1024) throw fail(429, 'PAIRING_THROTTLED');
      attempts.set(address, rate = { until: now() + 60000, count: 0 });
    }
    if (++rate.count > pairingsPerMinute) throw fail(429, 'PAIRING_THROTTLED');
  }
  function pair(ticket, address) {
    allowPairing(address);
    if (!validSecret(ticket) || !tickets.has(hash(ticket))) throw fail(401, 'PAIRING_INVALID');
    if (sessions.size >= maxClients) throw fail(429, 'GUEST_CAPACITY');
    tickets.delete(hash(ticket));
    const token = secret();
    const id = hash(token);
    const expiresAt = now() + sessionTtlMs;
    sessions.set(id, { id, expiresAt, rateUntil: 0, reads: 0, writes: 0, active: 0, streams: 0 });
    return { token, expiresAt };
  }
  function authenticate(cookie) {
    sweep();
    if (typeof cookie !== 'string' || cookie.length > 4096) throw fail(401, 'GUEST_REQUIRED');
    const matches = cookie.split(';').map(part => part.trim()).filter(part => part.startsWith(LAN_COOKIE + '='));
    const token = matches.length === 1 ? matches[0].slice(LAN_COOKIE.length + 1) : '';
    const session = validSecret(token) ? sessions.get(hash(token)) : null;
    if (!session) throw fail(401, 'GUEST_REQUIRED');
    return session;
  }
  function acquire(session, { write = false, stream = false } = {}) {
    if (sessions.get(session.id) !== session || session.expiresAt <= now()) throw fail(401, 'GUEST_REQUIRED');
    if (session.rateUntil <= now()) Object.assign(session, { rateUntil: now() + 60000, reads: 0, writes: 0 });
    if (++session.reads > requestsPerMinute || write && ++session.writes > writesPerMinute) throw fail(429, 'GUEST_THROTTLED');
    if (stream ? session.streams >= 2 : session.active >= 6) throw fail(429, 'GUEST_BUSY');
    if (stream) session.streams++; else session.active++;
    let released = false;
    return () => {
      if (released) return;
      released = true;
      if (stream) session.streams--; else session.active--;
    };
  }
  return Object.freeze({ createPairingTicket, pair, authenticate, acquire,
    idempotencyKey: (session, key) => hash(session.id + ':' + key),
    cookie: token => `${LAN_COOKIE}=${token}; Path=/; Max-Age=${Math.floor(sessionTtlMs / 1000)}; Secure; HttpOnly; SameSite=Strict`,
    revokeAll() { sessions.clear(); tickets.clear(); attempts.clear(); },
    status() { sweep(); return { clients: sessions.size, pendingTickets: tickets.size }; }
  });
}
