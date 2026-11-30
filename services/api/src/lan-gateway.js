import https from 'node:https';
import http from 'node:http';
import { isIP } from 'node:net';
import { createWebAssets } from './web-assets.js';
import { createLanSessions } from './lan-sessions.js';

const fail = (status, code) => Object.assign(new Error(code), { status, code });
const ipv4 = value => isIP(value) === 4 ? value.split('.').reduce((n, part) => n * 256 + Number(part), 0) >>> 0 : null;
export function isPrivateLanAddress(address) {
  const ip = ipv4(address);
  return ip !== null && (ip >>> 24 === 10 || ip >>> 20 === 0xac1 || ip >>> 16 === 0xc0a8);
}
const joinPage = `<!doctype html><html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Event-Q koppeln</title><style>body{font:18px system-ui;color:#fff;background:#121212;max-width:32rem;margin:12vh auto;padding:1.5rem}button{font:inherit;padding:.8rem;background:#1ed760;border:0;border-radius:1rem}p{line-height:1.5}</style><h1>Event-Q im WLAN</h1><p id="state">Öffne den aktuellen Kopplungslink vom Wiedergaberechner.</p><button id="join" hidden>Dieses Gerät koppeln</button><script src="/join.js" defer></script></html>`;
const joinScript = `(() => {'use strict'; const fragment = new URLSearchParams(location.hash.slice(1)); const ticket = fragment.get('ticket'); history.replaceState(null, '', '/join'); const button = document.getElementById('join'); const state = document.getElementById('state'); if (!ticket || !/^[A-Za-z0-9_-]{43}$/.test(ticket)) return; button.hidden = false; state.textContent = 'Der Veranstalter gibt diesem Browser für höchstens acht Stunden Gastzugriff.'; button.addEventListener('click', async () => {button.disabled = true; try {const response = await fetch('/pair', {method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/json'},body:JSON.stringify({ticket})}); if (!response.ok) throw new Error(); location.replace('/');} catch {state.textContent = 'Kopplung nicht bestätigt. Bitte einen neuen Link am Wiedergaberechner erstellen.'; button.hidden = true;}}, {once:true});})();`;

const READS = new Set(['/api/connection', '/api/tracks', '/api/playlists', '/api/playlists/search',
  '/api/library', '/api/history', '/api/playback', '/api/queue', '/api/queue/policy', '/api/plan', '/api/queue/events']);
const WRITES = new Set(['/api/queue', '/api/queue/move', '/api/queue/remove']);
const ERROR_CODES = new Set(`CONSECUTIVE_DUPLICATE IDEMPOTENCY_CONFLICT INVALID_IDEMPOTENCY_KEY INVALID_JSON INVALID_OFFSET INVALID_QUERY INVALID_QUEUE_MOVE INVALID_QUEUE_REMOVE INVALID_TRACK TRACK_NOT_FOUND PLAYLIST_NOT_FOUND CONNECTION_CHANGED REQUEST_CAPACITY QUEUE_CONFLICT QUEUE_REVISION_CONFLICT ENTRY_NOT_FOUND SPOTIFY_AUTH_REQUIRED SPOTIFY_REAUTH_REQUIRED SPOTIFY_DEVICE_NOT_FOUND SPOTIFY_DEVICE_RESTRICTED SPOTIFY_FORBIDDEN SPOTIFY_RATE_LIMITED QUOTA_EXCEEDED SPOTIFY_PREMIUM_REQUIRED SPOTIFY_UNAVAILABLE SPOTIFY_INVALID_RESPONSE BRIDGE_DELIVERY_UNKNOWN BRIDGE_UNAVAILABLE BRIDGE_BUSY BRIDGE_INTERRUPTED BRIDGE_COMMAND_FAILED DUPLICATE_CHECK_UNAVAILABLE DEVICE_MISMATCH QUEUE_REORDER_UNAVAILABLE QUEUE_REMOVE_UNAVAILABLE DESKTOP_EXTENSION_UPDATE_REQUIRED RADIO_UNAVAILABLE PLAYLIST_SEARCH_UNAVAILABLE PLAYLIST_CONTENTS_RESTRICTED PLAYLIST_CONTENTS_UNAVAILABLE HISTORY_UNAVAILABLE QUEUE_EVENTS_CAPACITY`.split(' '));
const sensitive = /(?:token|secret|password|authorization|cookie|clientId|redirectUri|scopes|desktopBridge)/i;
function clean(value, depth = 0) {
  if (depth > 20) throw fail(502, 'GATEWAY_RESPONSE_INVALID');
  if (Array.isArray(value)) return value.map(item => clean(item, depth + 1));
  if (value && typeof value === 'object') return Object.fromEntries(Object.entries(value)
    .filter(([key]) => !sensitive.test(key)).map(([key, item]) => [key, clean(item, depth + 1)]));
  return value;
}
function safeResponse(path, data, status) {
  if (!data || typeof data !== 'object' || Array.isArray(data)) throw fail(502, 'GATEWAY_RESPONSE_INVALID');
  if (status >= 400) {
    const code = ERROR_CODES.has(data.error?.code) ? data.error.code : 'GUEST_REQUEST_FAILED';
    return { ...(data.mode === 'demo' || data.mode === 'spotify' ? { mode: data.mode } : {}), error: {
      code, message: data.error?.deliveryUnknown === true
        ? 'Ergebnis unklar. Warteschlange prüfen; diese Änderung nicht erneut senden.'
        : code === 'CONSECUTIVE_DUPLICATE' ? 'Dieser Titel wurde gerade eingereiht. Bitte einen anderen Titel wählen.'
          : code === 'SPOTIFY_AUTH_REQUIRED' || code === 'SPOTIFY_REAUTH_REQUIRED' ? 'Spotify bitte am Wiedergaberechner verbinden.'
            : 'Die Anfrage konnte nicht bestätigt werden. Bitte den aktuellen Stand prüfen.',
      ...(data.error?.deliveryUnknown === true ? { deliveryUnknown: true } : {}) } };
  }
  if (path === '/api/connection') return {
    mode: data.mode === 'demo' ? 'demo' : 'spotify', configured: data.configured === true,
    connected: data.connected === true, owner: false,
    ...(data.queueSource === 'native-queue' ? { queueSource: data.queueSource } : {}),
    preventConsecutiveDuplicates: data.preventConsecutiveDuplicates !== false,
    capabilities: { organizer: false, editLibrary: false, manageNetwork: false }
  };
  const safe = clean(data);
  if (path === '/api/library') safe.canEdit = false;
  return safe;
}
async function readJson(req) {
  if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'] ?? '')) throw fail(415, 'JSON_REQUIRED');
  let size = 0;
  const chunks = [];
  for await (const chunk of req) {
    if ((size += chunk.length) > 1024) throw fail(413, 'BODY_TOO_LARGE');
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); }
  catch { throw fail(400, 'INVALID_JSON'); }
}

/** A separate TLS listener. Nothing on the loopback organizer listener becomes public. */
export function createLanGateway({ address, prefixLength, port = 8788, backendPort = 8787, tls,
  webDirectory, now = Date.now, backendTimeoutMs = 15000, ...limits } = {}) {
  if (!isPrivateLanAddress(address) || !Number.isInteger(prefixLength) || prefixLength < 8 || prefixLength > 30 ||
      ![port, backendPort].every(value => Number.isInteger(value) && value > 0 && value <= 65535) || port === backendPort ||
      !(tls?.pfx || tls?.key && tls?.cert) || !Number.isInteger(backendTimeoutMs) || backendTimeoutMs < 1) throw new TypeError('Explicit private LAN address, subnet, distinct ports and TLS credentials required.');
  const mask = (0xffffffff << (32 - prefixLength)) >>> 0;
  const network = (ipv4(address) & mask) >>> 0;
  const broadcast = (network | ~mask) >>> 0;
  if (ipv4(address) === network || ipv4(address) === broadcast) throw new TypeError('LAN host cannot be a network or broadcast address.');
  const sessions = createLanSessions({ now, ...limits });
  const serveWeb = createWebAssets(webDirectory);
  const active = new Set();
  let closed = false;
  const authority = () => `${address}:${server.address()?.port ?? port}`;
  const origin = () => `https://${authority()}`;
  const allowedPeer = peer => isPrivateLanAddress(peer) && ((ipv4(peer) & mask) >>> 0) === network && ipv4(peer) !== network && ipv4(peer) !== broadcast;
  const headers = res => {
    res.setHeader('Cache-Control', 'no-store');
    res.setHeader('X-Content-Type-Options', 'nosniff');
    res.setHeader('Referrer-Policy', 'no-referrer');
    res.setHeader('X-Frame-Options', 'DENY');
    res.setHeader('Cross-Origin-Resource-Policy', 'same-origin');
    res.setHeader('Permissions-Policy', 'camera=(), microphone=(), geolocation=()');
  };
  const send = (res, status, body) => {
    headers(res);
    res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
    res.end(JSON.stringify(body));
  };
  const credentials = tls.pfx ? { pfx: tls.pfx, passphrase: tls.passphrase } : { key: tls.key, cert: tls.cert };
  const server = https.createServer({ ...credentials, minVersion: 'TLSv1.2', handshakeTimeout: 10000, maxHeaderSize: 8192 }, async (req, res) => {
    let release;
    let expiry;
    let upstream;
    let dispatched = false;
    const writing = req.method === 'POST' && WRITES.has(req.url?.split('?')[0]);
    const close = () => { clearTimeout(expiry); release?.(); active.delete(res); upstream?.destroy(); };
    res.once('close', close);
    try {
      headers(res);
      if (closed) throw fail(503, 'GATEWAY_STOPPED');
      if (!req.socket.encrypted || req.socket.localAddress !== address || !allowedPeer(req.socket.remoteAddress)) throw fail(403, 'LAN_ONLY');
      if (req.headers.host !== authority()) throw fail(403, 'INVALID_HOST');
      // Shared links may navigate to the empty landing document from mail/chat.
      // Fetches, frames, scripts and every state/data endpoint keep the same policy.
      const joinNavigation = req.method === 'GET' && req.url === '/join' &&
        req.headers['sec-fetch-mode'] === 'navigate' && req.headers['sec-fetch-dest'] === 'document';
      if (req.headers.origin && req.headers.origin !== origin() || req.headers['sec-fetch-site'] === 'cross-site' && !joinNavigation) throw fail(403, 'INVALID_ORIGIN');
      if (req.method === 'POST' && req.headers.origin !== origin()) throw fail(403, 'ORIGIN_REQUIRED');
      if (typeof req.url !== 'string' || req.url.length > 2048 || !req.url.startsWith('/') || req.url.startsWith('//') || /[\\\x00-\x20#]/.test(req.url)) throw fail(400, 'INVALID_PATH');
      const url = new URL(req.url, origin());
      const rawPath = req.url.split('?')[0];
      if (rawPath !== url.pathname || /%/.test(rawPath) || rawPath.split('/').some(part => part === '.' || part === '..' || part.startsWith('.'))) throw fail(400, 'INVALID_PATH');
      if (['/join', '/join.js'].includes(url.pathname) && req.method === 'GET' && !url.search) {
        res.setHeader('Content-Security-Policy', "default-src 'none'; script-src 'self'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'");
        res.writeHead(200, { 'Content-Type': url.pathname === '/join' ? 'text/html; charset=utf-8' : 'text/javascript; charset=utf-8' });
        res.end(url.pathname === '/join' ? joinPage : joinScript); return;
      }
      if (url.pathname === '/pair' && req.method === 'POST' && !url.search) {
        let body;
        try { body = await readJson(req); }
        catch (cause) {
          try { sessions.pair(null, req.socket.remoteAddress); }
          catch (attempt) { if (attempt.status === 429) throw attempt; }
          throw cause;
        }
        // Invalid bodies count toward the same finite per-peer attempt budget.
        const paired = sessions.pair(body && !Array.isArray(body) && Object.keys(body).length === 1 ? body.ticket : null, req.socket.remoteAddress);
        res.setHeader('Set-Cookie', sessions.cookie(paired.token));
        send(res, 200, { paired: true, expiresAt: paired.expiresAt }); return;
      }
      let session;
      try { session = sessions.authenticate(req.headers.cookie); }
      catch (cause) {
        if (req.method === 'GET' && req.url === '/') { res.writeHead(302, { Location: '/join' }); res.end(); return; }
        throw cause;
      }
      active.add(res);
      expiry = setTimeout(() => res.destroy(), Math.max(1, session.expiresAt - now())); expiry.unref();
      const path = url.pathname;
      const stream = path === '/api/queue/events';
      const read = req.method === 'GET' && (READS.has(path) || /^\/api\/(?:playlists\/[A-Za-z0-9_-]{1,100}\/tracks|tracks\/[A-Za-z0-9_-]{1,100}\/radio)$/.test(path));
      const write = req.method === 'POST' && WRITES.has(path);
      if (!read && !write) {
        if (/^\/(?:api|auth|organizer|protection|bridge|health|pair|join)(?:[/.]|$)/.test(path)) throw fail(404, 'NOT_FOUND');
        release = sessions.acquire(session);
        if (serveWeb && await serveWeb(req, res)) return;
        throw fail(404, 'NOT_FOUND');
      }
      // Rebuild queries from a fixed schema; no URL credentials, destinations or opaque keys.
      const query = new URLSearchParams();
      const permitted = path === '/api/tracks' ? ['q'] : path === '/api/playlists/search' ? ['q', 'offset'] :
        path === '/api/playlists' || /\/(?:tracks|radio)$/.test(path) ? ['offset'] : [];
      for (const [key, value] of url.searchParams) {
        if (!permitted.includes(key) || query.has(key)) throw fail(400, 'INVALID_QUERY');
        if (key === 'q' ? value.length > 100 : !/^(0|[1-9][0-9]{0,5})$/.test(value)) throw fail(400, 'INVALID_QUERY');
        query.set(key, value);
      }
      release = sessions.acquire(session, { write, stream });
      let body;
      const requestHeaders = { Accept: stream ? 'text/event-stream' : 'application/json', Host: `127.0.0.1:${backendPort}` };
      if (write) {
        const key = req.headers['idempotency-key'];
        if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{8,128}$/.test(key)) throw fail(400, 'INVALID_IDEMPOTENCY_KEY');
        body = Buffer.from(JSON.stringify(await readJson(req)));
        requestHeaders['Content-Type'] = 'application/json';
        requestHeaders['Content-Length'] = body.length;
        requestHeaders['Idempotency-Key'] = sessions.idempotencyKey(session, key);
      }
      await new Promise((resolve, reject) => {
        upstream = http.request({ hostname: '127.0.0.1', port: backendPort, method: req.method,
          path: path + (query.size ? '?' + query : ''), headers: requestHeaders, agent: false }, incoming => {
          const status = incoming.statusCode;
          if (stream && status === 200 && /^text\/event-stream(?:;|$)/i.test(incoming.headers['content-type'] ?? '')) {
            res.writeHead(200, { 'Content-Type': 'text/event-stream; charset=utf-8', 'X-Accel-Buffering': 'no' });
            res.setTimeout(0); upstream.setTimeout(0); res.flushHeaders();
            // Backpressure is bounded by Node streams. No buffering of an unbounded SSE body.
            incoming.pipe(res);
            incoming.once('end', resolve); incoming.once('error', reject); return;
          }
          let size = 0;
          const chunks = [];
          incoming.on('data', chunk => {
            if ((size += chunk.length) > 2 * 1024 * 1024) { incoming.destroy(); reject(fail(502, 'GATEWAY_RESPONSE_INVALID')); }
            else chunks.push(chunk);
          });
          incoming.once('error', reject);
          incoming.once('end', () => {
            try {
              if (!Number.isInteger(status) || status < 200 || status >= 300 && status < 400 || status > 599) throw fail(502, 'GATEWAY_RESPONSE_INVALID');
              const data = safeResponse(path, JSON.parse(Buffer.concat(chunks).toString('utf8')), status);
              const retry = incoming.headers['retry-after'];
              if (typeof retry === 'string' && /^\d{1,5}$/.test(retry)) res.setHeader('Retry-After', retry);
              send(res, status, data); resolve();
            } catch { reject(fail(502, 'GATEWAY_RESPONSE_INVALID')); }
          });
        });
        upstream.setTimeout(backendTimeoutMs, () => upstream.destroy(fail(504, 'GATEWAY_TIMEOUT')));
        upstream.once('error', reject);
        dispatched = true;
        upstream.end(body);
      });
    } catch (cause) {
      if (res.headersSent || res.destroyed) { res.destroy(); return; }
      const known = Number.isInteger(cause.status) && typeof cause.code === 'string';
      send(res, known ? cause.status : 502, { error: { code: known ? cause.code : 'GATEWAY_UNAVAILABLE',
        message: writing && dispatched ? 'Ergebnis unklar. Warteschlange prüfen; diese Änderung nicht erneut senden.' : 'Gastzugriff konnte nicht bestätigt werden.',
        ...(writing && dispatched ? { deliveryUnknown: true } : {}) } });
    } finally { if (res.writableEnded || res.destroyed) close(); }
  });
  server.requestTimeout = 10000;
  server.headersTimeout = 10000;
  server.keepAliveTimeout = 5000;
  server.maxConnections = 128;
  server.maxRequestsPerSocket = 1000;
  server.on('upgrade', (_req, socket) => socket.destroy());
  function revokeAll() { sessions.revokeAll(); for (const response of active) response.destroy(); active.clear(); }
  return Object.freeze({ server,
    start() {
      if (closed) return Promise.reject(fail(503, 'GATEWAY_STOPPED'));
      return new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, address, () => { server.removeListener('error', reject); resolve(); });
      });
    },
    async stop() {
      closed = true; revokeAll(); server.closeAllConnections();
      if (server.listening) await new Promise(resolve => server.close(resolve));
    },
    revokeAll,
    createPairingTicket() {
      if (closed || !server.listening) throw fail(503, 'GATEWAY_STOPPED');
      const ticket = sessions.createPairingTicket();
      return { ...ticket, joinUrl: `${origin()}/join#ticket=${ticket.ticket}` };
    },
    status() { return { active: server.listening && !closed, address, port: server.address()?.port ?? port, ...sessions.status() }; }
  });
}
