import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';

export const SPOTIFY_SCOPES = Object.freeze([
  'user-read-playback-state',
  'user-read-currently-playing',
  'user-modify-playback-state',
  'playlist-read-private',
  'playlist-read-collaborative'
]);
const OAUTH_COOKIE = 'eventq_oauth';
const OWNER_COOKIE = 'eventq_owner';
const AUTH_LIFETIME = 10 * 60 * 1000;
const OWNER_LIFETIME = 12 * 60 * 60 * 1000;
const TOKEN_ENDPOINT = 'https://accounts.spotify.com/api/token';
const tokenString = value => typeof value === 'string' && value.length > 0 && value.length <= 8192 && /^[\x21-\x7e]+$/.test(value);
const safeError = (status, code, message) => Object.assign(new Error(message), { status, code });

function sameSecret(left, right) {
  if (typeof left !== 'string' || typeof right !== 'string' || left.length > 256 || right.length > 256) return false;
  const a = Buffer.from(left);
  const b = Buffer.from(right);
  return a.length === b.length && timingSafeEqual(a, b);
}

function readCookie(req, name) {
  const cookies = String(req.headers?.cookie ?? '').split(';').map(value => value.trim());
  const matches = cookies.filter(value => value.startsWith(name + '='));
  if (matches.length !== 1) return null;
  const value = matches[0].slice(name.length + 1);
  return /^[A-Za-z0-9_-]{43}$/.test(value) ? value : null;
}

function appendCookies(res, cookies) {
  const previous = res.getHeader?.('Set-Cookie');
  res.setHeader('Set-Cookie', [...(Array.isArray(previous) ? previous : previous ? [previous] : []), ...cookies]);
}

function authHeaders(res) {
  res.setHeader('Cache-Control', 'no-store');
  res.setHeader('Pragma', 'no-cache');
  res.setHeader('Referrer-Policy', 'no-referrer');
}

export function createSpotifyAuth({
  clientId,
  redirectUri = 'http://127.0.0.1:8787/auth/spotify/callback',
  fetchImpl = fetch,
  now = Date.now,
  requestTimeoutMs = 10000
} = {}) {
  const configuredId = String(clientId ?? '').trim();
  if (configuredId && !/^[a-fA-F0-9]{32}$/.test(configuredId)) throw new TypeError('Invalid Spotify Client ID configuration.');
  const redirect = new URL(redirectUri);
  if (!['http:', 'https:'].includes(redirect.protocol) || !['127.0.0.1', '[::1]'].includes(redirect.hostname) ||
      redirect.username || redirect.password || redirect.search || redirect.hash || redirect.pathname !== '/auth/spotify/callback') {
    throw new TypeError('Spotify redirect must use an explicit loopback IP and /auth/spotify/callback.');
  }
  if (!Number.isFinite(requestTimeoutMs) || requestTimeoutMs <= 0) throw new TypeError('Invalid OAuth request timeout.');
  const secure = redirect.protocol === 'https:' ? '; Secure' : '';
  const cookie = (name, value, path, age, sameSite) => `${name}=${value}; Path=${path}; Max-Age=${age}; HttpOnly; SameSite=${sameSite}${secure}`;
  const clearOAuthCookie = () => cookie(OAUTH_COOKIE, '', '/auth/spotify', 0, 'Lax');
  const pending = new Map();
  let tokenSet = null;
  let owner = null;
  let generation = 0;
  let refreshing = null;

  function invalidate() {
    generation++;
    tokenSet = null;
    owner = null;
    pending.clear();
    refreshing = null;
  }

  function status() {
    return { configured: Boolean(configuredId), connected: Boolean(tokenSet), scopes: tokenSet ? [...SPOTIFY_SCOPES] : [] };
  }

  function requireOwner(req) {
    const supplied = readCookie(req, OWNER_COOKIE);
    if (!owner || owner.expiresAt <= now() || !sameSecret(supplied, owner.secret)) {
      throw safeError(401, 'ORGANIZER_REQUIRED', 'Bitte zuerst als Veranstalter bei Spotify anmelden.');
    }
    return true;
  }

  function start(req, res) {
    if (!configuredId) throw safeError(503, 'SPOTIFY_NOT_CONFIGURED', 'Spotify Client ID ist noch nicht konfiguriert.');
    // An existing organizer session cannot be replaced by another local guest.
    if (tokenSet && owner && owner.expiresAt > now()) requireOwner(req);
    for (const [state, request] of pending) if (request.expiresAt <= now()) pending.delete(state);
    if (pending.size >= 32) throw safeError(429, 'AUTH_BUSY', 'Zu viele offene Anmeldeversuche. Bitte später erneut versuchen.');
    const state = randomBytes(32).toString('base64url');
    const verifier = randomBytes(64).toString('base64url');
    const binding = randomBytes(32).toString('base64url');
    pending.set(state, { verifier, binding, expiresAt: now() + AUTH_LIFETIME, generation });
    const url = new URL('https://accounts.spotify.com/authorize');
    url.search = new URLSearchParams({
      client_id: configuredId,
      response_type: 'code',
      redirect_uri: redirect.toString(),
      scope: SPOTIFY_SCOPES.join(' '),
      state,
      code_challenge_method: 'S256',
      code_challenge: createHash('sha256').update(verifier).digest('base64url')
    }).toString();
    authHeaders(res);
    appendCookies(res, [cookie(OAUTH_COOKIE, binding, '/auth/spotify', AUTH_LIFETIME / 1000, 'Lax')]);
    res.writeHead(302, { Location: url.toString() });
    res.end();
  }

  async function requestTokens(body, previousRefresh) {
    const abort = new AbortController();
    let deadline;
    const timeout = new Promise((_, reject) => {
      deadline = setTimeout(() => {
        abort.abort();
        reject(safeError(503, 'SPOTIFY_AUTH_UNAVAILABLE', 'Spotify-Anmeldung antwortet nicht rechtzeitig. Bitte erneut anmelden.'));
      }, requestTimeoutMs);
    });
    try {
      return await Promise.race([timeout, (async () => {
        let response;
        try {
          response = await fetchImpl(TOKEN_ENDPOINT, {
            method: 'POST',
            headers: { 'Content-Type': 'application/x-www-form-urlencoded', Accept: 'application/json' },
            body: new URLSearchParams({ ...body, client_id: configuredId }),
            signal: abort.signal,
            redirect: 'error'
          });
        } catch {
          throw safeError(503, 'SPOTIFY_AUTH_UNAVAILABLE', 'Spotify-Anmeldung ist momentan nicht erreichbar.');
        }
        const chunks = [];
        let bytes = 0;
        try {
          for await (const chunk of response.body ?? []) {
            bytes += chunk.byteLength;
            if (bytes > 65536) throw new Error('Token response too large');
            chunks.push(Buffer.from(chunk));
          }
        } catch {
          throw safeError(503, 'SPOTIFY_AUTH_RESPONSE', 'Spotify hat keine gültige Anmeldeantwort geliefert.');
        }
        let data;
        try { data = JSON.parse(Buffer.concat(chunks).toString('utf8')); }
        catch { throw safeError(503, 'SPOTIFY_AUTH_RESPONSE', 'Spotify hat keine gültige Anmeldeantwort geliefert.'); }
        if (!response.ok) {
          if (data?.error === 'invalid_grant') throw safeError(401, 'SPOTIFY_REAUTH_REQUIRED', 'Spotify-Anmeldung ist abgelaufen. Bitte erneut anmelden.');
          throw safeError(503, 'SPOTIFY_AUTH_FAILED', 'Spotify hat die Anmeldung nicht bestätigt. Client ID und Redirect URI prüfen.');
        }
        const scopes = typeof data.scope === 'string' ? new Set(data.scope.split(/\s+/)) : previousRefresh ? new Set(SPOTIFY_SCOPES) : new Set();
        const refreshToken = data.refresh_token ?? previousRefresh;
        if (!tokenString(data.access_token) || !tokenString(refreshToken) ||
            String(data.token_type).toLowerCase() !== 'bearer' ||
            !Number.isInteger(data.expires_in) || data.expires_in < 1 || data.expires_in > 86400 ||
            SPOTIFY_SCOPES.some(scope => !scopes.has(scope))) {
          throw safeError(503, 'SPOTIFY_AUTH_RESPONSE', 'Spotify hat keine gültige Anmeldeantwort geliefert.');
        }
        const lifetime = data.expires_in * 1000;
        return { accessToken: data.access_token, refreshToken, expiresAt: now() + lifetime,
          refreshAt: now() + lifetime - Math.min(30000, lifetime / 2) };
      })()]);
    } finally {
      clearTimeout(deadline);
    }
  }

  async function callback(req, res, inputUrl) {
    authHeaders(res);
    const url = inputUrl instanceof URL ? inputUrl : new URL(inputUrl, redirect.origin);
    const states = url.searchParams.getAll('state');
    const state = states.length === 1 ? states[0] : null;
    const request = state && state.length <= 256 ? pending.get(state) : null;
    const suppliedBinding = readCookie(req, OAUTH_COOKIE);
    if (!request || request.expiresAt <= now() || request.generation !== generation || !sameSecret(suppliedBinding, request.binding)) {
      throw safeError(400, 'SPOTIFY_AUTH_STATE', 'Spotify-Anmeldung konnte nicht zugeordnet werden. Bitte neu starten.');
    }
    pending.delete(state); // Consume before network I/O: callbacks are single-use.
    appendCookies(res, [clearOAuthCookie()]);
    if (url.searchParams.has('error')) {
      throw safeError(403, 'SPOTIFY_AUTH_DENIED', 'Spotify-Zugriff wurde nicht erlaubt.');
    }
    const codes = url.searchParams.getAll('code');
    const code = codes.length === 1 ? codes[0] : '';
    if (!code || code.length > 8192 || /[\x00-\x20\x7f]/.test(code)) {
      throw safeError(400, 'SPOTIFY_AUTH_CODE', 'Spotify-Anmeldung enthält keinen gültigen Bestätigungscode.');
    }
    const newTokens = await requestTokens({ grant_type: 'authorization_code', code,
      redirect_uri: redirect.toString(), code_verifier: request.verifier });
    if (generation !== request.generation) {
      throw safeError(409, 'SPOTIFY_AUTH_CHANGED', 'Die Anmeldesitzung wurde inzwischen beendet. Bitte neu anmelden.');
    }
    generation++;
    tokenSet = newTokens;
    refreshing = null;
    pending.clear();
    owner = { secret: randomBytes(32).toString('base64url'), expiresAt: now() + OWNER_LIFETIME };
    appendCookies(res, [cookie(OWNER_COOKIE, owner.secret, '/', OWNER_LIFETIME / 1000, 'Strict')]);
    res.writeHead(303, { Location: '/?spotify=connected' });
    res.end();
  }

  async function getAccessToken() {
    if (!tokenSet) throw safeError(401, 'SPOTIFY_AUTH_REQUIRED', 'Bitte zuerst Spotify verbinden.');
    if (now() < tokenSet.refreshAt) return tokenSet.accessToken;
    if (!refreshing) {
      const expectedGeneration = generation;
      const previousRefresh = tokenSet.refreshToken;
      const request = requestTokens({ grant_type: 'refresh_token', refresh_token: previousRefresh }, previousRefresh)
        .then(tokens => {
          if (generation !== expectedGeneration || !tokenSet) {
            throw safeError(401, 'SPOTIFY_AUTH_REQUIRED', 'Spotify-Sitzung wurde beendet.');
          }
          tokenSet = tokens;
          return tokens.accessToken;
        })
        .catch(error => {
          if (error.code === 'SPOTIFY_REAUTH_REQUIRED' && generation === expectedGeneration) invalidate();
          throw error;
        })
        .finally(() => { if (refreshing === request) refreshing = null; });
      refreshing = request;
    }
    return refreshing;
  }

  function disconnect(res) {
    invalidate();
    if (res) {
      authHeaders(res);
      appendCookies(res, [clearOAuthCookie(), cookie(OWNER_COOKIE, '', '/', 0, 'Strict')]);
    }
  }

  return Object.freeze({ start, callback, status, getAccessToken, requireOwner, disconnect });
}
