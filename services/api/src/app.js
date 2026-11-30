import http from 'node:http';
import { createDemoProvider } from './providers.js';
import { createWebAssets } from './web-assets.js';
import { organizerPage, organizerScript } from './organizer-page.js';
import { networkPage, networkScript } from './network-page.js';
import qrcode from 'qrcode-generator';
import { createQueueEvents } from './queue-events.js';
import { createQueuePolicy } from './queue-policy.js';
import { createPlanningQueue } from './planning-queue.js';
import { createPlayedHistory } from './played-history.js';
import { protectionPage, protectionScript } from './protection-page.js';
import { createPlaylistLibrary, parsePlaylistReference } from './playlist-library.js';

const MAX_BODY = 1024;
const error = (status, code, message) => Object.assign(new Error(message), { status, code });
async function readBody(req) {
  if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'] ?? '')) throw error(415, 'JSON_REQUIRED', 'Content-Type must be application/json.');
  let bytes = 0;
  const chunks = [];
  for await (const chunk of req) {
    bytes += chunk.length;
    if (bytes > MAX_BODY) throw error(413, 'BODY_TOO_LARGE', 'Request exceeds 1024 bytes.');
    chunks.push(chunk);
  }
  try { return JSON.parse(Buffer.concat(chunks).toString('utf8')); }
  catch { throw error(400, 'INVALID_JSON', 'Invalid JSON body.'); }
}

export function createApp({ provider = createDemoProvider(), webDirectory, spotify, protection, lanControl, queueChanges, queueEventsOptions, queueCacheMs = 500, queueSettleDelaysMs = [1000, 3000], queuePolicy = createQueuePolicy({ file: null }), playedHistory = createPlayedHistory({ file: null }), playlistLibrary = createPlaylistLibrary({ file: null }) } = {}) {
  if (!Number.isFinite(queueCacheMs) || queueCacheMs < 0 || !Array.isArray(queueSettleDelaysMs) || queueSettleDelaysMs.length > 2 || queueSettleDelaysMs.some(value => !Number.isInteger(value) || value < 1)) throw new TypeError('Invalid queue reconciliation timing.');
  const serveWeb = createWebAssets(webDirectory);
  const requests = new Map();
  const queueEdits = new Map();
  const queueEvents = createQueueEvents(queueEventsOptions);
  let queueVersion = 0;
  let queueCache;
  let queueFlight;
  let queueBackoff;
  let queueRetryTimer;
  let closing = false;
  let playbackBaseline;
  let playbackSequence = 0;
  let acceptedPlaybackSequence = 0;
  let duplicateProvider;
  let duplicateGeneration;
  const possibleLastTracks = new Map();
  const resetDuplicateGuard = () => { possibleLastTracks.clear(); duplicateProvider = undefined; duplicateGeneration = undefined; };
  const guardScope = (active, generation) => {
    if (duplicateProvider !== active || duplicateGeneration !== generation) {
      possibleLastTracks.clear(); duplicateProvider = active; duplicateGeneration = generation;
    }
  };
  const rememberRequest = (trackId, active, generation, uncertain = false) => {
    guardScope(active, generation);
    if (!uncertain) possibleLastTracks.clear();
    // If that song was already playing, seeing it again is not proof the new
    // request has played. Require an intervening different sample first.
    const ready = playbackBaseline?.active === active && playbackBaseline.duplicateGeneration === generation &&
      playbackBaseline.trackId != null && playbackBaseline.trackId !== trackId;
    possibleLastTracks.set(trackId, { ready, seenPlaying: false, uncertain });
  };
  const observePlayback = (trackId, active, generation, freshnessGeneration) => {
    guardScope(active, generation);
    if (trackId == null) return;
    for (const [candidateId, candidate] of possibleLastTracks) {
      if (trackId === candidateId) {
        if (candidate.ready) candidate.seenPlaying = true;
      } else if (candidate.seenPlaying) {
        // A fresh observed queue containing that ID is reason to remain
        // conservative: identical occurrences cannot be distinguished.
        const stillQueued = queueCache?.active === active && queueCache.generation === freshnessGeneration && Date.now() - queueCache.at < queueCacheMs &&
          queueCache.value.items?.some(item => item.track?.id === candidateId);
        if (!stillQueued) possibleLastTracks.delete(candidateId);
      } else {
        candidate.ready = true;
      }
    }
  };
  const settleTimers = new Set();
  const clearSettles = () => {
    for (const timer of settleTimers) clearTimeout(timer);
    settleTimers.clear();
  };
  const invalidateQueue = ({ settle = false, reset = false } = {}) => {
    queueVersion++;
    queueCache = undefined;
    if (reset) {
      resetDuplicateGuard();
      playbackBaseline = undefined;
      clearSettles();
      queueBackoff = undefined;
      clearTimeout(queueRetryTimer);
      queueRetryTimer = undefined;
    }
    if (closing) return;
    queueEvents.invalidate();
    if (settle) {
      clearSettles();
      for (const delay of queueSettleDelaysMs) {
        const timer = setTimeout(() => {
          settleTimers.delete(timer);
          invalidateQueue();
        }, delay);
        timer.unref();
        settleTimers.add(timer);
      }
    }
  };
  const unsubscribeQueueChanges = queueChanges?.subscribe?.(() => invalidateQueue());
  const readQueue = (active, generation) => {
    const version = queueVersion;
    if (queueBackoff?.active === active && queueBackoff.generation === generation && queueBackoff.until > Date.now()) {
      return Promise.reject(Object.assign(new Error(queueBackoff.cause.message), queueBackoff.cause,
        { retryAfterSeconds: Math.max(1, Math.ceil((queueBackoff.until - Date.now()) / 1000)) }));
    }
    if (queueCache?.active === active && queueCache.generation === generation &&
        queueCache.version === version && Date.now() - queueCache.at < queueCacheMs) {
      return Promise.resolve(queueCache.value);
    }
    if (queueFlight?.active === active && queueFlight.generation === generation &&
        queueFlight.version === version) return queueFlight.promise;
    const pending = Promise.resolve().then(() => active.queue()).then(value => {
      if (queueVersion === version && generation === (spotify?.generation ?? 0) &&
          active === (spotify?.provider ?? provider)) {
        queueCache = { active, generation, version, at: Date.now(), value };
      }
      return value;
    }).catch(cause => {
      if (!closing && cause.status === 429 && generation === (spotify?.generation ?? 0) &&
          active === (spotify?.provider ?? provider)) {
        const seconds = Number.isInteger(cause.retryAfterSeconds) && cause.retryAfterSeconds > 0 ? cause.retryAfterSeconds : 5;
        const backoff = { active, generation, cause, until: Date.now() + seconds * 1000 };
        queueBackoff = backoff;
        clearTimeout(queueRetryTimer);
        queueRetryTimer = setTimeout(() => {
          if (queueBackoff !== backoff || closing) return;
          queueBackoff = undefined;
          queueRetryTimer = undefined;
          invalidateQueue();
        }, seconds * 1000);
        queueRetryTimer.unref();
      }
      throw cause;
    }).finally(() => { if (queueFlight?.promise === pending) queueFlight = undefined; });
    queueFlight = { active, generation, version, promise: pending };
    return pending;
  };

  let tail = Promise.resolve();
  const serialize = work => {
    const result = tail.then(work);
    tail = result.catch(() => {});
    return result;
  };
  const assertActive = (active, generation, extra = {}) => {
    if (generation !== (spotify?.generation ?? 0) || active !== (spotify?.provider ?? provider)) {
      throw Object.assign(error(409, 'CONNECTION_CHANGED', 'Die Verbindung wurde verändert. Bitte die Warteschlange neu laden.'), extra);
    }
  };
  let planScope;
  const planFor = (active, generation) => {
    if (planScope?.active !== active || planScope.generation !== generation) {
      planScope = { active, generation, plan: createPlanningQueue({
        preventDuplicates: () => queuePolicy.status().preventConsecutiveDuplicates,
        onChange: () => { if (!closing) queueEvents.invalidate(); }
      }) };
    }
    return planScope.plan;
  };
  const planSnapshot = (active, plan) => ({ mode: active.mode, ...plan.snapshot(), ...queuePolicy.status() });
  const appendTrack = async (active, generation, trackId, scopedKey, requestStore = requests) => {
    assertActive(active, generation);
    const existing = requestStore?.get(scopedKey);
    if (existing) {
      if (existing.trackId !== trackId) throw error(409, 'IDEMPOTENCY_CONFLICT', 'Key was already used for another track.');
      if (existing.unknown) throw existing.unknown;
      return { status: 200, item: existing.item, replayed: true };
    }
    const duplicateScope = spotify?.requestGeneration ?? generation;
    guardScope(active, duplicateScope);
    if (queuePolicy.status().preventConsecutiveDuplicates && possibleLastTracks.has(trackId) &&
        (active.queueSource !== 'native-queue' || possibleLastTracks.get(trackId).uncertain)) {
      const uncertain = possibleLastTracks.get(trackId).uncertain;
      throw error(409, 'CONSECUTIVE_DUPLICATE', uncertain
        ? 'Dieser Titel wurde zuletzt möglicherweise eingereiht. Bitte nicht erneut senden; zuerst den Stand prüfen oder einen anderen Titel wählen.'
        : 'Dieser Titel wurde gerade schon eingereiht. Wähle zuerst einen anderen Song.');
    }
    if (requestStore?.size >= 1000) throw error(429, 'REQUEST_CAPACITY', 'Die lokale Sitzung hat ihre Anfragegrenze erreicht.');
    let item;
    try { item = await active.add(trackId, { preventConsecutiveDuplicates: queuePolicy.status().preventConsecutiveDuplicates }); }
    catch (cause) {
      if (cause.deliveryUnknown) {
        rememberRequest(trackId, active, duplicateScope, true);
        requestStore?.set(scopedKey, { trackId, unknown: cause });
        invalidateQueue({ settle: active.mode === 'spotify' });
      }
      assertActive(active, generation, { deliveryUnknown: cause.deliveryUnknown === true });
      throw cause;
    }
    try { assertActive(active, generation, { deliveryUnknown: true }); }
    catch (cause) {
      rememberRequest(trackId, active, duplicateScope, true);
      requestStore?.set(scopedKey, { trackId, unknown: cause });
      invalidateQueue();
      throw cause;
    }
    rememberRequest(trackId, active, duplicateScope);
    requestStore?.set(scopedKey, { trackId, item });
    invalidateQueue({ settle: active.mode === 'spotify' });
    return { status: 201, item, replayed: false };
  };
  const idempotencyKey = req => {
    const key = req.headers['idempotency-key'];
    if (typeof key !== 'string' || !/^[A-Za-z0-9_-]{8,128}$/.test(key)) throw error(400, 'INVALID_IDEMPOTENCY_KEY', 'Provide an Idempotency-Key of 8–128 letters, numbers, underscores or hyphens.');
    return key;
  };
  const validTrackBody = body => body && !Array.isArray(body) && typeof body === 'object' &&
    Object.keys(body).length === 1 && typeof body.trackId === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(body.trackId);
  const validEntryId = id => typeof id === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(id);
  const server = http.createServer(async (req, res) => {
    const active = spotify?.provider ?? provider;
    const activeGeneration = spotify?.generation ?? 0;
    const requestGeneration = spotify?.requestGeneration ?? activeGeneration;
    const send = (status, data) => {
      res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff', 'Referrer-Policy': 'no-referrer' });
      res.end(JSON.stringify(data));
    };
    const document = (content, type) => {
      res.writeHead(200, { 'Content-Type': type + '; charset=utf-8', 'Cache-Control': 'no-store', 'Referrer-Policy': 'no-referrer', 'X-Content-Type-Options': 'nosniff', 'X-Frame-Options': 'DENY' });
      res.end(content);
    };
    try {
      const port = req.socket.localPort;
      const host = req.headers.host;
      const localHosts = [`127.0.0.1:${port}`, `localhost:${port}`];
      const isPolicyRequest = req.url?.split('?')[0] === '/api/queue/policy';
      const isLibraryRequest = /^\/api\/(?:library(?:\/|$)|playlists\/search$)/.test(req.url?.split('?')[0] ?? '');
      const isQueueEditRequest = ['/api/queue/move', '/api/queue/remove'].includes(req.url?.split('?')[0]);
      const isPlanRequest = /^\/api\/plan(?:\/|$)/.test(req.url?.split('?')[0] ?? '');
      const isHistoryRequest = /^\/api\/history(?:\/|$)/.test(req.url?.split('?')[0] ?? '');
      const isProtectionRequest = /^\/(?:api\/protection(?:\/|$)|protection(?:\.js)?$)/.test(req.url?.split('?')[0] ?? '');
      const isNetworkRequest = /^\/(?:api\/lan(?:\/|$)|network(?:\.js)?$)/.test(req.url?.split('?')[0] ?? '');
      if ((serveWeb || spotify || protection || isProtectionRequest || isNetworkRequest || isPolicyRequest || isLibraryRequest || isQueueEditRequest || isPlanRequest || isHistoryRequest) && !localHosts.includes(host)) throw error(403, 'INVALID_HOST', 'This app only accepts its loopback host.');
      if (req.headers.origin && (!(serveWeb || spotify || protection || isProtectionRequest || isNetworkRequest || isPolicyRequest || isLibraryRequest || isQueueEditRequest || isPlanRequest || isHistoryRequest) || req.headers.origin !== `http://${host}`)) throw error(403, 'BROWSER_ORIGIN_DISABLED', 'Cross-origin browser access is disabled.');
      const requireOrganizerPost = () => {
        if (req.headers.origin !== `http://${host}` || req.headers['x-event-q-organizer'] !== '1') throw error(403, 'ORGANIZER_ORIGIN_REQUIRED', 'Veranstalteraktionen nur über die lokale Einrichtungsseite.');
      };
      const url = new URL(req.url, 'http://localhost');
      const owner = () => {
        try { spotify?.auth?.requireOwner(req); return Boolean(spotify?.auth?.requireOwner); }
        catch { return false; }
      };
      const protectionState = async () => ({ ...(protection ? await protection.refresh() : {
        configured: false, locked: false, guard: { available: false, connected: false, locked: false, protectedWindows: 0 }
      }), owner: owner() });
      if (req.method === 'GET' && url.pathname === '/network') return document(networkPage, 'text/html');
      if (req.method === 'GET' && url.pathname === '/network.js') return document(networkScript, 'text/javascript');
      if (req.method === 'GET' && url.pathname === '/api/lan') {
        if (!lanControl) throw error(503, 'LAN_UNAVAILABLE', 'WLAN-Verwaltung ist in diesem Dienst nicht verfügbar.');
        return send(200, await lanControl.status());
      }
      if (req.method === 'GET' && url.pathname === '/api/lan/certificate') {
        if (!lanControl) throw error(503, 'LAN_UNAVAILABLE', 'WLAN-Verwaltung ist nicht verfügbar.');
        const certificate = await lanControl.rootCertificate();
        res.writeHead(200, { 'Content-Type': 'application/pkix-cert', 'Content-Disposition': 'attachment; filename="Event-Q-WLAN.cer"', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
        res.end(certificate); return;
      }
      if (req.method === 'POST' && ['/api/lan/enable', '/api/lan/disable', '/api/lan/pair', '/api/lan/revoke'].includes(url.pathname)) {
        requireOrganizerPost();
        const authorizeNetwork = () => {
          if (res.destroyed) throw error(409, 'LAN_REQUEST_CANCELLED', 'WLAN-Einrichtung abgebrochen.');
          if (!owner()) throw error(401, 'ORGANIZER_REQUIRED', 'WLAN-Zugang nur nach lokaler Spotify-Anmeldung verwalten.');
          protection?.requireUnlocked();
        };
        authorizeNetwork();
        if (!lanControl) throw error(503, 'LAN_UNAVAILABLE', 'WLAN-Verwaltung ist nicht verfügbar.');
        const body = await readBody(req);
        authorizeNetwork();
        if (!body || Array.isArray(body) || typeof body !== 'object') throw error(400, 'INVALID_LAN_REQUEST', 'Ungültige WLAN-Anfrage.');
        if (url.pathname === '/api/lan/enable') {
          if (Object.keys(body).length !== 1 || typeof body.address !== 'string') throw error(400, 'INVALID_LAN_REQUEST', 'Bitte ein privates Netzwerk wählen.');
          return send(200, await lanControl.enable(body.address, authorizeNetwork));
        }
        if (Object.keys(body).length !== 0) throw error(400, 'INVALID_LAN_REQUEST', 'Ungültige WLAN-Anfrage.');
        if (url.pathname === '/api/lan/pair') {
          const pairing = await lanControl.pair(authorizeNetwork);
          const qr = qrcode(0, 'M'); qr.addData(pairing.joinUrl); qr.make();
          return send(200, { ...pairing, qrSvg: qr.createSvgTag({ cellSize: 4, margin: 16, scalable: true }) });
        }
        return send(200, await (url.pathname === '/api/lan/disable' ? lanControl.disable() : lanControl.revoke()));
      }
      if (req.method === 'GET' && url.pathname === '/protection') return document(protectionPage, 'text/html');
      if (req.method === 'GET' && url.pathname === '/protection.js') return document(protectionScript, 'text/javascript');
      if (req.method === 'GET' && url.pathname === '/api/protection') return send(200, await protectionState());
      if (req.method === 'POST' && ['/api/protection/setup', '/api/protection/lock', '/api/protection/unlock'].includes(url.pathname)) {
        requireOrganizerPost();
        if (!protection) throw error(501, 'PROTECTION_UNAVAILABLE', 'Der lokale Fensterschutz ist in diesem Dienst nicht verfügbar.');
        const body = await readBody(req);
        if (!body || Array.isArray(body) || typeof body !== 'object') throw error(400, 'INVALID_PROTECTION_REQUEST', 'Ungültige Schutzanfrage.');
        if (url.pathname.endsWith('/setup')) {
          if (!owner()) throw error(401, 'ORGANIZER_REQUIRED', 'Zum erstmaligen Einrichten zuerst Spotify als Veranstalter verbinden.');
          protection.requireUnlocked();
          if (Object.keys(body).length !== 2 || typeof body.password !== 'string' || body.confirmPassword !== body.password) throw error(400, 'INVALID_PROTECTION_PASSWORD', 'Bitte das neue Passwort zweimal identisch eingeben.');
          if (protection.status().configured) throw error(409, 'PROTECTION_ALREADY_CONFIGURED', 'Das Event-Q-Passwort ist bereits eingerichtet.');
          await protection.configure(body.password);
        } else if (url.pathname.endsWith('/unlock')) {
          if (Object.keys(body).length !== 1 || typeof body.password !== 'string') throw error(400, 'INVALID_PROTECTION_REQUEST', 'Bitte das Event-Q-Passwort eingeben.');
          await protection.unlock(body.password);
        } else {
          if (Object.keys(body).length !== 0) throw error(400, 'INVALID_PROTECTION_REQUEST', 'Zum Sperren ist kein zusätzlicher Inhalt erforderlich.');
          if (!protection.status().configured) throw error(409, 'PROTECTION_NOT_CONFIGURED', 'Bitte zuerst ein Event-Q-Passwort einrichten.');
          // Locking cannot reveal credentials or grant player controls. It also
          // remains possible after an owner cookie expires.
          await protection.lock();
        }
        return send(200, await protectionState());
      }
      if (protection?.status().locked && req.method === 'GET' && url.pathname === '/organizer') {
        res.writeHead(302, { Location: '/protection', 'Cache-Control': 'no-store' }); res.end(); return;
      }
      if (url.pathname.startsWith('/auth/') || url.pathname.startsWith('/api/spotify/') ||
          req.method === 'POST' && ['/api/history/reset', '/api/queue/policy'].includes(url.pathname)) {
        protection?.requireUnlocked();
      }
      if (req.method === 'GET' && url.pathname === '/health') return send(200, { status: 'ok', mode: active.mode, ...(active.queueSource ? { queueSource: active.queueSource } : {}), ...(serveWeb ? { web: true } : {}) });
      if (req.method === 'GET' && url.pathname === '/api/queue/events') {
        if (!localHosts.includes(host)) throw error(403, 'INVALID_HOST', 'This app only accepts its loopback host.');
        return queueEvents.subscribe(req, res);
      }
      if (req.method === 'GET' && url.pathname === '/api/connection') return send(200, { ...(spotify ? spotify.status(req) : { mode: active.mode, configured: false, connected: false, owner: false }), ...(active.queueSource ? { queueSource: active.queueSource } : {}), ...queuePolicy.status() });
      if (req.method === 'GET' && url.pathname === '/api/history') {
        try { return send(200, playedHistory.snapshot(active.mode)); }
        catch (cause) { cause.historyEventId = playedHistory.eventId(active.mode); throw cause; }
      }
      if (req.method === 'POST' && url.pathname === '/api/history/reset') {
        requireOrganizerPost();
        if (active.mode === 'spotify') {
          if (!spotify?.auth?.requireOwner) throw error(401, 'ORGANIZER_REQUIRED', 'Bitte zuerst als Veranstalter bei Spotify anmelden.');
          spotify.auth.requireOwner(req);
        }
        const body = await readBody(req);
        if (!body || Array.isArray(body) || Object.keys(body).length !== 1 ||
            typeof body.eventId !== 'string' || !/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(body.eventId)) {
          throw error(400, 'INVALID_HISTORY_RESET', 'Bitte die Kennung des aktuellen Abends angeben.');
        }
        const result = await serialize(() => {
          protection?.requireUnlocked();
          assertActive(active, activeGeneration);
          if (active.mode === 'spotify') spotify.auth.requireOwner(req);
          const state = playedHistory.reset(active.mode, body.eventId);
          queueEvents.invalidate();
          return state;
        });
        return send(200, result);
      }
      if (req.method === 'GET' && url.pathname === '/api/queue/policy') return send(200, { mode: active.mode, ...queuePolicy.status() });
      if (req.method === 'POST' && url.pathname === '/api/queue/policy') {
        requireOrganizerPost();
        if (active.mode === 'spotify') {
          if (!spotify?.auth?.requireOwner) throw error(401, 'ORGANIZER_REQUIRED', 'Bitte zuerst als Veranstalter bei Spotify anmelden.');
          spotify.auth.requireOwner(req);
        }
        const body = await readBody(req);
        if (!body || Array.isArray(body) || Object.keys(body).length !== 1 ||
            typeof body.preventConsecutiveDuplicates !== 'boolean') {
          throw error(400, 'INVALID_QUEUE_POLICY', 'Nur die Einstellung für direkte Wiederholungen wird benötigt.');
        }
        const result = await serialize(() => {
          protection?.requireUnlocked();
          if (activeGeneration !== (spotify?.generation ?? 0) || active !== (spotify?.provider ?? provider)) throw error(409, 'CONNECTION_CHANGED', 'Die Verbindung wurde verändert. Bitte erneut laden.');
          if (active.mode === 'spotify') spotify.auth.requireOwner(req);
          return queuePolicy.set(body.preventConsecutiveDuplicates);
        });
        invalidateQueue();
        return send(200, { mode: active.mode, ...result });
      }
      // The local settings page is also available in a demo-only server.
      if (req.method === 'GET' && url.pathname === '/organizer') return document(organizerPage, 'text/html');
      if (req.method === 'GET' && url.pathname === '/organizer.js') return document(organizerScript, 'text/javascript');
      if (spotify) {
        if (req.method === 'GET' && url.pathname === '/organizer') return document(organizerPage, 'text/html');
        if (req.method === 'GET' && url.pathname === '/organizer.js') return document(organizerScript, 'text/javascript');
        if (req.method === 'GET' && url.pathname === '/auth/spotify/start') return spotify.auth.start(req, res);
        if (req.method === 'GET' && url.pathname === '/auth/spotify/callback') {
          await serialize(async () => {
            protection?.requireUnlocked();
            await spotify.callback(req, res, url);
            spotify.provider.clearPlaylistCache?.();
            invalidateQueue({ reset: true });
          });
          return;
        }
        if (req.method === 'POST' && url.pathname === '/api/spotify/config') {
          requireOrganizerPost(); const body = await readBody(req);
          if (!body || Array.isArray(body) || Object.keys(body).length !== 1) throw error(400, 'INVALID_CONFIG', 'Nur die öffentliche Client ID wird benötigt.');
          await serialize(() => { protection?.requireUnlocked(); return spotify.configure(body.clientId, req); });
          requests.clear(); invalidateQueue({ reset: true }); return send(200, spotify.status(req));
        }
        if (req.method === 'POST' && url.pathname === '/api/spotify/disconnect') {
          requireOrganizerPost(); await readBody(req);
          await serialize(() => { protection?.requireUnlocked(); return spotify.disconnect(req, res); });
          requests.clear(); invalidateQueue({ reset: true }); return send(200, spotify.status(req));
        }
        if (req.method === 'GET' && url.pathname === '/api/spotify/devices') {
          spotify.auth.requireOwner(req);
          return send(200, { mode: active.mode, devices: await active.devices() });
        }
        if (req.method === 'POST' && url.pathname === '/api/spotify/device') {
          requireOrganizerPost(); spotify.auth.requireOwner(req);
          const body = await readBody(req);
          if (!body || Array.isArray(body) || Object.keys(body).length !== 1) throw error(400, 'INVALID_DEVICE', 'Nur die Gerätekennung wird benötigt.');
          const result = await serialize(() => { protection?.requireUnlocked(); return active.setDevice(body.deviceId); });
          invalidateQueue({ reset: true });
          return send(200, result);
        }
      }
      if (req.method === 'GET' && url.pathname === '/api/playback') {
        if (!active.playback) return send(200, { mode: active.mode, trackId: null, currentlyPlaying: null, isPlaying: false, progressMs: null, durationMs: null, deviceId: null, timestamp: null, observedAt: Date.now() });
        const observationSequence = ++playbackSequence;
        const eventId = playedHistory.eventId(active.mode);
        const state = await active.playback();
        if (activeGeneration === (spotify?.generation ?? 0) && active === (spotify?.provider ?? provider) &&
            observationSequence > acceptedPlaybackSequence) {
          acceptedPlaybackSequence = observationSequence;
          // A read begun before "new evening" may not repopulate its fresh history.
          if (eventId === playedHistory.eventId(active.mode)) {
            if (playedHistory.observe(active.mode, state)) queueEvents.invalidate();
          }
          const trackId = state.currentlyPlaying?.id ?? null;
          const deviceId = state.device?.id ?? null;
          if (playbackBaseline?.active === active && playbackBaseline.duplicateGeneration === requestGeneration &&
              playbackBaseline.deviceId !== deviceId) resetDuplicateGuard();
          observePlayback(trackId, active, requestGeneration, activeGeneration);
          if (playbackBaseline?.active === active && playbackBaseline.generation === activeGeneration &&
              (playbackBaseline.trackId !== trackId || playbackBaseline.deviceId !== deviceId)) invalidateQueue();
          playbackBaseline = { active, generation: activeGeneration, duplicateGeneration: requestGeneration, trackId, deviceId };
        }
        return send(200, { mode: active.mode, trackId: state.currentlyPlaying?.id ?? null, currentlyPlaying: state.currentlyPlaying, isPlaying: state.isPlaying, progressMs: state.progressMs, durationMs: state.currentlyPlaying?.durationMs ?? null, deviceId: state.device?.id ?? null, timestamp: state.timestamp, observedAt: Date.now() });
      }
      if (req.method === 'GET' && url.pathname === '/api/tracks') {
        const query = (url.searchParams.get('q') ?? '').trim();
        if (query.length > 100) throw error(400, 'INVALID_QUERY', 'Search query must be at most 100 characters.');
        return send(200, { mode: active.mode, tracks: await active.search(query) });
      }
      if (req.method === 'GET' && url.pathname === '/api/library') {
        return send(200, { mode: active.mode, ...playlistLibrary.snapshot(active.mode), canEdit: true });
      }
      if (req.method === 'GET' && url.pathname === '/api/playlists/search') {
        const queries = url.searchParams.getAll('q');
        const offsets = url.searchParams.getAll('offset');
        const query = (queries[0] ?? '').trim();
        if (queries.length > 1 || query.length > 100) throw error(400, 'INVALID_QUERY', 'Die Playlist-Suche darf höchstens 100 Zeichen enthalten.');
        if (offsets.length > 1 || offsets.length === 1 && !/^(0|[1-9][0-9]{0,3})$/.test(offsets[0])) throw error(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
        const offset = Number(offsets[0] ?? 0);
        if (offset > 1000) throw error(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
        if (!query) return send(200, { mode: active.mode, items: [], nextOffset: null });
        if (typeof active.searchPlaylists !== 'function') throw error(501, 'PLAYLIST_SEARCH_UNAVAILABLE', 'Playlist-Suche ist in dieser Anbindung nicht verfügbar.');
        const page = await active.searchPlaylists(query, { offset });
        assertActive(active, activeGeneration);
        return send(200, { mode: active.mode, ...page });
      }
      if (req.method === 'POST' && ['/api/library/add', '/api/library/visibility', '/api/library/remove'].includes(url.pathname)) {
        // Local display preferences do not grant Spotify follow or player rights.
        // Same-origin + explicit header also support the installed native client.
        if (req.headers.origin !== `http://${host}` || req.headers['x-event-q-library'] !== '1') {
          throw error(403, 'LIBRARY_ORIGIN_REQUIRED', 'Playlist-Auswahl bitte über das lokale Event-Q-Fenster ändern.');
        }
        const body = await readBody(req);
        const action = url.pathname.split('/').at(-1);
        const valid = body && !Array.isArray(body) && typeof body === 'object' &&
          typeof body.revision === 'string' && /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(body.revision) &&
          Object.keys(body).length === (action === 'visibility' ? 3 : 2) &&
          (action === 'add' ? typeof body.reference === 'string' && body.reference.length <= 900 :
            typeof body.playlistId === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(body.playlistId)) &&
          (action !== 'visibility' || typeof body.visible === 'boolean');
        if (!valid) throw error(400, 'INVALID_LIBRARY_CHANGE', 'Bitte Playlist und aktuellen Stand der Auswahl angeben.');
        const playlistId = action === 'add' ?
          active.mode === 'demo' && /^[A-Za-z0-9_-]{1,100}$/.test(body.reference) ? body.reference : parsePlaylistReference(body.reference) : body.playlistId;
        const result = await serialize(async () => {
          assertActive(active, activeGeneration);
          if (playlistLibrary.snapshot(active.mode).revision !== body.revision) throw error(409, 'PLAYLIST_LIBRARY_CONFLICT', 'Die Playlist-Auswahl wurde inzwischen geändert. Bitte neu laden.');
          let updated;
          if (action === 'add') {
            if (typeof active.playlist !== 'function') throw error(501, 'PLAYLIST_LOOKUP_UNAVAILABLE', 'Playlist-Links können in dieser Anbindung nicht gelesen werden.');
            const value = await active.playlist(playlistId);
            assertActive(active, activeGeneration);
            if (value?.id !== playlistId) throw error(502, 'INVALID_PLAYLIST_RESPONSE', 'Spotify hat die Playlist nicht eindeutig bestätigt.');
            updated = playlistLibrary.add(active.mode, value, body.revision);
          } else if (action === 'visibility') {
            updated = playlistLibrary.setVisibility(active.mode, playlistId, body.visible, body.revision);
          } else {
            updated = playlistLibrary.remove(active.mode, playlistId, body.revision);
          }
          queueEvents.invalidate();
          return updated;
        });
        return send(200, { mode: active.mode, ...result, canEdit: true });
      }
      if (req.method === 'GET' && (url.pathname === '/api/playlists' || /^\/api\/playlists\/[^/]+\/tracks$/.test(url.pathname) || /^\/api\/tracks\/[^/]+\/radio$/.test(url.pathname))) {
        const rawOffset = url.searchParams.getAll('offset');
        if (rawOffset.length > 1 || rawOffset.length === 1 && !/^(0|[1-9][0-9]{0,5})$/.test(rawOffset[0])) {
          throw error(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
        }
        const offset = Number(rawOffset[0] ?? 0);
        if (offset > 100000) throw error(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
        let page;
        if (url.pathname.endsWith('/radio')) {
          const trackId = url.pathname.split('/')[3];
          if (!/^[A-Za-z0-9_-]{1,100}$/.test(trackId)) throw error(400, 'INVALID_TRACK', 'Die Titelkennung ist ungültig.');
          if (typeof active.radio !== 'function') throw error(501, 'RADIO_UNAVAILABLE', 'Songradio ist in dieser Anbindung nicht verfügbar.');
          page = await active.radio(trackId, { offset });
        } else if (url.pathname === '/api/playlists') {
          page = active.playlists ? await active.playlists({ offset }) : { items: [], nextOffset: null };
        } else {
          const playlistId = url.pathname.split('/')[3];
          if (!/^[A-Za-z0-9_-]{1,100}$/.test(playlistId)) throw error(400, 'INVALID_PLAYLIST', 'Die Playlistkennung ist ungültig.');
          if (!active.playlistTracks) throw error(404, 'PLAYLIST_NOT_FOUND', 'Diese Playlist ist nicht verfügbar.');
          page = await active.playlistTracks(playlistId, { offset });
        }
        if (activeGeneration !== (spotify?.generation ?? 0) || active !== (spotify?.provider ?? provider)) {
          throw error(409, 'CONNECTION_CHANGED', 'Die Verbindung wurde verändert. Bitte die Playlists neu laden.');
        }
        return send(200, { mode: active.mode, ...page });
      }
      if (req.method === 'GET' && url.pathname === '/api/queue') return send(200, { mode: active.mode, ...await readQueue(active, activeGeneration), ...queuePolicy.status() });
      if (req.method === 'POST' && ['/api/queue/move', '/api/queue/remove'].includes(url.pathname)) {
        const action = url.pathname.endsWith('/move') ? 'move' : 'remove';
        const isMove = action === 'move';
        const key = idempotencyKey(req);
        const body = await readBody(req);
        const nativeId = value => typeof value === 'string' && /^[\x21-\x7e]{1,256}$/.test(value);
        if (!body || Array.isArray(body) || Object.keys(body).length !== (isMove ? 3 : 2) ||
            !nativeId(body.entryId) || isMove && body.beforeId !== null && !nativeId(body.beforeId) ||
            typeof body.revision !== 'string' || !/^[\x21-\x7e]{1,512}$/.test(body.revision)) {
          throw error(400, isMove ? 'INVALID_QUEUE_MOVE' : 'INVALID_QUEUE_REMOVE', 'Bitte den Spotify-Eintrag und die aktuelle Queue-Revision angeben.');
        }
        if (typeof active[action] !== 'function') throw error(501, isMove ? 'QUEUE_REORDER_UNAVAILABLE' : 'QUEUE_REMOVE_UNAVAILABLE', 'Die aktuelle Anbindung unterstützt diese Änderung der echten Spotify-Warteschlange nicht.');
        const signature = JSON.stringify([action, body.entryId, isMove ? body.beforeId : null, body.revision]);
        const scopedKey = requestGeneration + ':' + key;
        const result = await serialize(async () => {
          assertActive(active, activeGeneration);
          const previous = queueEdits.get(scopedKey);
          if (previous) {
            if (previous.signature !== signature) throw error(409, 'IDEMPOTENCY_CONFLICT', 'Diese Anfragekennung wurde bereits für eine andere Änderung verwendet.');
            if (previous.unknown) throw previous.unknown;
            return { confirmed: true, replayed: true };
          }
          if (queueEdits.size >= 1000) throw error(429, 'REQUEST_CAPACITY', 'Die lokale Sitzung hat ihre Anfragegrenze erreicht.');
          try {
            await active[action](body);
            assertActive(active, activeGeneration, { deliveryUnknown: true });
          } catch (cause) {
            if (cause.deliveryUnknown) {
              queueEdits.set(scopedKey, { signature, unknown: cause });
              invalidateQueue();
            }
            throw cause;
          }
          queueEdits.set(scopedKey, { signature });
          invalidateQueue();
          return { confirmed: true, replayed: false };
        });
        return send(200, { mode: active.mode, ...result });
      }
      if (req.method === 'POST' && url.pathname === '/api/queue') {
        const key = idempotencyKey(req);
        const body = await readBody(req);
        if (!validTrackBody(body)) throw error(400, 'INVALID_TRACK', 'Body must contain only a valid trackId string.');
        const result = await serialize(() => appendTrack(active, activeGeneration, body.trackId, requestGeneration + ':' + key));
        return send(result.status, { mode: active.mode, item: result.item, replayed: result.replayed });
      }
      if (req.method === 'GET' && url.pathname === '/api/plan') {
        if (active.queueSource === 'native-queue') return send(200, { mode: active.mode, revision: 'desktop-bridge', items: [], receipts: [], sessionOnly: true, disabled: true, ...queuePolicy.status() });
        return send(200, planSnapshot(active, planFor(active, activeGeneration)));
      }
      if (req.method === 'POST' && /^\/api\/plan(?:\/|$)/.test(url.pathname) && active.queueSource === 'native-queue') {
        throw error(409, 'NATIVE_QUEUE_ONLY', 'Die Desktop-Anbindung verwendet ausschließlich die echte Spotify-Warteschlange.');
      }
      if (req.method === 'POST' && url.pathname === '/api/plan') {
        const key = idempotencyKey(req);
        const body = await readBody(req);
        if (!validTrackBody(body)) throw error(400, 'INVALID_TRACK', 'Body must contain only a valid trackId string.');
        const result = await serialize(async () => {
          assertActive(active, activeGeneration);
          const plan = planFor(active, activeGeneration);
          const previous = plan.previousAddition(key, body.trackId);
          if (previous) return { status: 200, item: previous, replayed: true };
          plan.checkCapacity();
          if (!active.track) throw error(501, 'PLANNING_UNAVAILABLE', 'Die aktuelle Quelle unterstützt noch keine Planung.');
          const track = await active.track(body.trackId);
          assertActive(active, activeGeneration);
          return { status: 201, item: plan.add(track, key), replayed: false };
        });
        return send(result.status, { mode: active.mode, item: result.item, replayed: result.replayed });
      }
      if (req.method === 'POST' && ['/api/plan/move', '/api/plan/remove', '/api/plan/send'].includes(url.pathname)) {
        const isMove = url.pathname.endsWith('/move');
        const isSend = url.pathname.endsWith('/send');
        const key = idempotencyKey(req);
        const body = await readBody(req);
        if (!body || Array.isArray(body) || typeof body !== 'object' ||
            Object.keys(body).length !== (isMove ? 3 : 2) || !validEntryId(body.entryId) ||
            typeof body.revision !== 'string' || !validEntryId(body.revision) ||
            isMove && body.beforeId !== null && !validEntryId(body.beforeId)) {
          throw error(400, 'INVALID_PLAN_CHANGE', 'Bitte Eintrag und aktuellen Revisionsstand der Planung angeben.');
        }
        const result = await serialize(async () => {
          assertActive(active, activeGeneration);
          const plan = planFor(active, activeGeneration);
          if (!isSend) {
            if (isMove) plan.move(body.entryId, body.beforeId, body.revision);
            else plan.remove(body.entryId, body.revision);
            return { status: 200, plan: planSnapshot(active, plan) };
          }
          const previous = plan.previousSend(key, body.entryId, body.revision);
          if (previous) return { status: 200, item: previous, replayed: true };
          const entry = plan.prepareSend(body.entryId, body.revision);
          plan.beginSend(body.entryId);
          try {
            // The plan retains its own bounded entry/key receipts. Accepted
            // plans must remain sendable even when direct-add receipts are full.
            const receipt = await appendTrack(active, activeGeneration, entry.track.id, null, null);
            assertActive(active, activeGeneration, { deliveryUnknown: true });
            plan.finishSend(key, entry.id, body.revision, receipt.item);
            return receipt;
          } catch (cause) {
            if (planScope?.plan === plan && activeGeneration === (spotify?.generation ?? 0) && active === (spotify?.provider ?? provider)) {
              plan.failSend(key, entry.id, body.revision, cause);
            }
            throw cause;
          }
        });
        return send(result.status, result.plan ?? { mode: active.mode, item: result.item, replayed: result.replayed });
      }
      if (serveWeb && await serveWeb(req, res)) return;
      throw error(404, 'NOT_FOUND', 'Endpoint does not exist.');
    } catch (cause) {
      if (res.headersSent) { res.destroy(); return; }
      if (Number.isInteger(cause.retryAfterSeconds)) res.setHeader('Retry-After', String(cause.retryAfterSeconds));
      send(cause.status ?? 500, { mode: active.mode, error: { code: cause.code ?? 'INTERNAL_ERROR', message: cause.status ? cause.message : 'Internal server error.', ...(cause.deliveryUnknown ? { deliveryUnknown: true } : {}), ...(cause.historyEventId ? { eventId: cause.historyEventId } : {}) } });
    }
  });
  // SSE connections must end before close can wait for open HTTP responses.
  const close = server.close.bind(server);
  server.close = (...args) => { closing = true; unsubscribeQueueChanges?.(); clearSettles(); clearTimeout(queueRetryTimer); queueEvents.close(); return close(...args); };
  server.requestTimeout = 10000;
  server.headersTimeout = 10000;
  return server;
}
