import { readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createSpotifyAuth } from './spotify-auth.js';
import { createSpotifyProvider } from './spotify-provider.js';
import { createDemoProvider } from './providers.js';

const configPath = fileURLToPath(new URL('../../../.local/spotify.json', import.meta.url));
const fail = (status, code, message) => Object.assign(new Error(message), { status, code });

export function createSpotifyConnection({ port = 8787, clientId, file = configPath, fetchImpl = fetch, mode = process.env.PROVIDER_MODE, allowUnconfigured = false } = {}) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid listener port.');
  if (mode && !['demo', 'spotify'].includes(mode)) throw new Error('Invalid PROVIDER_MODE.');
  let storedId = clientId ?? process.env.SPOTIFY_CLIENT_ID;
  if (storedId == null) {
    try { storedId = JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, '')).clientId; }
    catch (error) { if (error.code !== 'ENOENT') throw new Error('Lokale Spotify-Konfiguration ist ungültig.'); }
  }
  if (mode === 'spotify' && !storedId && !allowUnconfigured) throw new Error('Spotify integration is not configured.');
  const redirectUri = `http://127.0.0.1:${port}/auth/spotify/callback`;
  let generation = 0;
  let auth;
  let provider;
  let configuredId;
  function replace(id) {
    configuredId = String(id ?? '').trim();
    auth?.disconnect();
    auth = createSpotifyAuth({ clientId: configuredId, redirectUri, fetchImpl });
    provider = mode === 'spotify' || configuredId && mode !== 'demo' ? createSpotifyProvider({ auth, fetchImpl }) : createDemoProvider();
    generation++;
  }
  replace(storedId);
  return {
    get provider() { return provider; }, get auth() { return auth; }, get generation() { return generation; },
    status(req) {
      let owner = false;
      try { auth.requireOwner(req); owner = true; } catch { /* No owner cookie. */ }
      return { mode: provider.mode, ...auth.status(), owner, clientId: configuredId, redirectUri };
    },
    configure(id, req) {
      if (mode === 'demo') throw fail(409, 'DEMO_MODE_FORCED', 'Dieser Prozess wurde ausdrücklich im Demo-Modus gestartet.');
      if (auth.status().connected) auth.requireOwner(req);
      if (typeof id !== 'string' || !/^[a-fA-F0-9]{32}$/.test(id)) throw fail(400, 'INVALID_CLIENT_ID', 'Bitte die 32-stellige öffentliche Spotify Client ID eintragen.');
      mkdirSync(dirname(file), { recursive: true });
      writeFileSync(file, JSON.stringify({ clientId: id }) + '\n', { mode: 0o600 });
      replace(id);
    },
    async callback(req, res, url) { const session = auth; await session.callback(req, res, url); if (session === auth) generation++; },
    disconnect(req, res) { auth.requireOwner(req); auth.disconnect(res); replace(configuredId); },
  };
}
