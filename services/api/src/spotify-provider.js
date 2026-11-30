import { randomUUID } from 'node:crypto';

const API = 'https://api.spotify.com/v1';
const TRACK_ID = /^[A-Za-z0-9]{22}$/;
const PLAYLIST_ID = /^[A-Za-z0-9]{22}$/;
const DEVICE_ID = /^[A-Za-z0-9_-]{1,200}$/;
const IMAGE_HOSTS = new Set(['i.scdn.co', 'mosaic.scdn.co', 'image-cdn-ak.spotifycdn.com', 'image-cdn-fa.spotifycdn.com']);

function providerError(status, code, message, extra = {}) {
  return Object.assign(new Error(message), { status, code, deliveryUnknown: false, spotifyProviderError: true, ...extra });
}

function imageUrl(images) {
  if (!Array.isArray(images)) return undefined;
  for (const image of images) {
    try {
      const url = new URL(image?.url);
      if (url.protocol === 'https:' && !url.username && !url.password && IMAGE_HOSTS.has(url.hostname)) return url.href;
    } catch { /* Ignore missing or non-Spotify artwork. */ }
  }
  return undefined;
}

function mapTrack(value) {
  if (!value || value.type === 'episode' || !TRACK_ID.test(value.id ?? '') ||
      typeof value.name !== 'string' || !Number.isInteger(value.duration_ms) || value.duration_ms < 0 ||
      !Array.isArray(value.artists)) return null;
  const artist = value.artists.map(entry => typeof entry?.name === 'string' ? entry.name : '').filter(Boolean).join(', ');
  const artwork = imageUrl(value.album?.images);
  const album = typeof value.album?.name === 'string' && value.album.name.length <= 1000 && value.album.name.trim() ? value.album.name : undefined;
  return {
    id: value.id, title: value.name, artist, durationMs: value.duration_ms,
    ...(album ? { album } : {}),
    spotifyUrl: `https://open.spotify.com/track/${value.id}`,
    ...(artwork ? { imageUrl: artwork } : {}), source: 'spotify'
  };
}

function mapPlaylist(value) {
  if (!value || !PLAYLIST_ID.test(value.id ?? '') || typeof value.name !== 'string') return null;
  const total = value.items?.total ?? value.tracks?.total;
  const artwork = imageUrl(value.images);
  return {
    id: value.id, name: value.name,
    owner: typeof value.owner?.display_name === 'string' ? value.owner.display_name :
      typeof value.owner?.id === 'string' ? value.owner.id : 'Spotify',
    trackCount: Number.isInteger(total) && total >= 0 ? total : null,
    spotifyUrl: `https://open.spotify.com/playlist/${value.id}`,
    ...(artwork ? { imageUrl: artwork } : {})
  };
}

function offsetValue(offset) {
  if (!Number.isInteger(offset) || offset < 0 || offset > 100000) {
    throw providerError(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
  }
  return offset;
}

function nextOffset(data, offset, limit) {
  // Never follow Spotify's next URL. Only the bounded numeric offset leaves this adapter.
  return typeof data.next === 'string' && data.next.length > 0 &&
    data.items.length > 0 && offset + limit <= 100000 ? offset + limit : null;
}

function mapDevice(value) {
  if (!value || typeof value.id !== 'string' || !DEVICE_ID.test(value.id)) return null;
  return {
    id: value.id,
    name: typeof value.name === 'string' ? value.name : 'Spotify-Gerät',
    type: typeof value.type === 'string' ? value.type : 'Unknown',
    isActive: value.is_active === true,
    isRestricted: value.is_restricted === true,
    volumePercent: Number.isFinite(value.volume_percent) ? value.volume_percent : null
  };
}

function retryAfter(response) {
  const value = response.headers.get('retry-after');
  if (value == null || !/^\d+$/.test(value.trim())) return undefined;
  const seconds = Number(value);
  return Number.isSafeInteger(seconds) ? seconds : undefined;
}

function permitted(method, path) {
  return method === 'GET' && ['/search', '/me/player/queue', '/me/player', '/me/player/devices', '/me/playlists'].includes(path) ||
    method === 'GET' && /^\/tracks\/[A-Za-z0-9]{22}$/.test(path) ||
    method === 'GET' && /^\/playlists\/[A-Za-z0-9]{22}(?:\/items)?$/.test(path) ||
    method === 'POST' && path === '/me/player/queue';
}

/**
 * Server-only Spotify adapter. No playback-interrupting endpoint exists here.
 * The auth object owns credentials; responses contain mapped metadata only.
 */
export function createSpotifyProvider({ auth, fetchImpl = fetch, deviceId, timeoutMs = 8000 } = {}) {
  if (!auth || typeof auth.getAccessToken !== 'function') {
    throw new Error('Spotify integration is not configured. Provide server-side OAuth authentication.');
  }
  if (typeof fetchImpl !== 'function') throw new TypeError('fetchImpl must be a function.');
  if (!Number.isInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 60000) throw new TypeError('Invalid Spotify request timeout.');
  if (deviceId != null && (typeof deviceId !== 'string' || !DEVICE_ID.test(deviceId))) {
    throw providerError(400, 'INVALID_DEVICE', 'Die Spotify-Gerätekennung ist ungültig.');
  }
  let selectedDeviceId = deviceId ?? null;
  let previousQueue = [];
  const tracks = new Map();
  const playlistCache = new Map();
  const playlistMetadata = new Map();
  let playlistGeneration = 0;
  function clearPlaylistCache() {
    playlistGeneration++;
    playlistCache.clear();
    playlistMetadata.clear();
  }
  async function cachedPlaylistRead(key, load) {
    // Do not serve private cached metadata after logout or failed token refresh.
    try { await auth.getAccessToken(); }
    catch {
      clearPlaylistCache();
      throw providerError(401, 'SPOTIFY_AUTH_REQUIRED', 'Spotify bitte zuerst verbinden oder erneut anmelden.');
    }
    const cached = playlistCache.get(key);
    if (cached && (cached.pending || cached.until > Date.now())) return cached.value;
    if (cached) playlistCache.delete(key);
    const generation = playlistGeneration;
    const entry = { pending: true };
    entry.value = Promise.resolve().then(load).then(value => {
      if (generation === playlistGeneration && playlistCache.get(key) === entry) {
        entry.pending = false;
        entry.until = Date.now() + 15000;
        // Previously authenticated metadata can back a search-result addition
        // without another GET. Never seed it from a cleared/account-old flight.
        const candidates = Array.isArray(value?.items) ? value.items : [value];
        for (const item of candidates) {
          if (!item || typeof item.name !== 'string' || typeof item.owner !== 'string' || !PLAYLIST_ID.test(item.id ?? '')) continue;
          playlistMetadata.delete(item.id);
          playlistMetadata.set(item.id, { value: structuredClone(item), until: Date.now() + 300000 });
          if (playlistMetadata.size > 200) playlistMetadata.delete(playlistMetadata.keys().next().value);
        }
      }
      return value;
    }).catch(error => {
      if (playlistCache.get(key) === entry) playlistCache.delete(key);
      throw error;
    });
    playlistCache.set(key, entry);
    if (playlistCache.size > 32) playlistCache.delete(playlistCache.keys().next().value);
    return entry.value;
  }
  function remember(track) {
    if (tracks.has(track.id)) tracks.delete(track.id);
    tracks.set(track.id, track);
    if (tracks.size > 200) tracks.delete(tracks.keys().next().value);
    return track;
  }

  async function request(method, path, parameters = {}) {
    if (!permitted(method, path)) throw new Error('Spotify operation is not allowlisted.');
    let token;
    try { token = await auth.getAccessToken(); }
    catch {
      throw providerError(401, 'SPOTIFY_AUTH_REQUIRED', 'Spotify bitte zuerst verbinden oder erneut anmelden.');
    }
    if (typeof token !== 'string' || !token) {
      throw providerError(401, 'SPOTIFY_AUTH_REQUIRED', 'Spotify bitte zuerst verbinden oder erneut anmelden.');
    }
    const url = new URL(API + path);
    for (const [key, value] of Object.entries(parameters)) if (value != null) url.searchParams.set(key, value);
    const mutation = method === 'POST';
    const controller = new AbortController();
    let timedOut = false;
    let timer;
    const deadline = new Promise((_, reject) => {
      timer = setTimeout(() => {
        timedOut = true;
        controller.abort();
        reject(new Error('Spotify request timed out.'));
      }, timeoutMs);
    });
    try {
      return await Promise.race([(async () => {
        // Never retry: a lost queue acknowledgement can still mean success.
        const response = await fetchImpl(url.href, {
          method, headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
          redirect: 'error', signal: controller.signal
        });
        if (response.status >= 200 && response.status < 300 && (mutation || response.status === 204)) return null;
        let data;
        try {
          const length = Number(response.headers.get('content-length'));
          if (Number.isFinite(length) && length > 1024 * 1024) throw new Error('Response too large.');
          const body = await response.text();
          if (Buffer.byteLength(body, 'utf8') > 1024 * 1024) throw new Error('Response too large.');
          data = body ? JSON.parse(body) : null;
        } catch {
          if (response.status >= 200 && response.status < 300) {
            throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat eine ungültige Antwort geliefert.');
          }
          data = null;
        }
        if (response.status >= 200 && response.status < 300) return data;
        const retryAfterSeconds = retryAfter(response);
        const metadata = {
          deliveryUnknown: mutation && (response.status < 400 || response.status >= 500),
          ...(retryAfterSeconds != null ? { retryAfterSeconds } : {}),
          ...(data?.error?.reason === 'QUOTA_EXCEEDED' ? { reason: 'QUOTA_EXCEEDED' } : {})
        };
        if (response.status === 401) throw providerError(401, 'SPOTIFY_AUTH_REQUIRED', 'Die Spotify-Anmeldung ist abgelaufen. Bitte erneut verbinden.', metadata);
        if (response.status === 403) throw providerError(403, 'SPOTIFY_FORBIDDEN', 'Spotify verweigert den Zugriff. Premium und App-Freigabe prüfen.', metadata);
        if (response.status === 404) throw providerError(404, 'SPOTIFY_NOT_FOUND', 'Spotify findet den Titel oder das aktive Wiedergabegerät nicht.', metadata);
        if (response.status === 429) throw providerError(429, 'SPOTIFY_RATE_LIMITED', 'Spotify hat das Anfragekontingent begrenzt. Bitte warten.', metadata);
        throw providerError(502, 'SPOTIFY_UNAVAILABLE', 'Spotify hat die Anfrage nicht erfolgreich bestätigt.', metadata);
      })(), deadline]);
    } catch (cause) {
      if (cause?.spotifyProviderError) throw cause;
      throw providerError(502, timedOut || ['AbortError', 'TimeoutError'].includes(cause?.name) ? 'SPOTIFY_TIMEOUT' : 'SPOTIFY_NETWORK_ERROR',
        mutation ? 'Spotify-Übertragung unklar. Nicht automatisch erneut hinzufügen.' : 'Spotify ist derzeit nicht erreichbar.',
        { deliveryUnknown: mutation });
    } finally { clearTimeout(timer); }
  }

  async function devices() {
    const data = await request('GET', '/me/player/devices');
    if (!data || !Array.isArray(data.devices)) throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat eine ungültige Geräteliste geliefert.');
    return data.devices.map(mapDevice).filter(Boolean);
  }

  async function resolveTrack(trackId) {
    if (typeof trackId !== 'string' || !TRACK_ID.test(trackId)) throw providerError(400, 'INVALID_TRACK', 'Die Spotify-Titelkennung ist ungültig.');
    let track = tracks.get(trackId);
    if (!track) {
      const data = await request('GET', `/tracks/${trackId}`);
      track = mapTrack(data);
      if (!track || (track.id !== trackId && data.linked_from?.id !== trackId)) {
        throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify konnte den ausgewählten Titel nicht bestätigen.');
      }
      if (data.is_playable === false) throw providerError(403, 'SPOTIFY_TRACK_UNAVAILABLE', 'Dieser Spotify-Titel ist für das Konto nicht verfügbar.');
      if (track.id !== trackId) track = { ...track, id: trackId, spotifyUrl: `https://open.spotify.com/track/${trackId}` };
      remember(track);
    }
    return { ...track };
  }

  return {
    mode: 'spotify',
    clearPlaylistCache,
    async playlists({ offset = 0 } = {}) {
      offsetValue(offset);
      return cachedPlaylistRead(`playlists:${offset}`, async () => {
        let data;
        try { data = await request('GET', '/me/playlists', { offset, limit: 20 }); }
        catch (error) {
          if (error.code === 'SPOTIFY_FORBIDDEN') throw providerError(403, 'SPOTIFY_PLAYLIST_ACCESS', 'Playlistzugriff verweigert. Bitte mit Playlist-Leserechten erneut verbinden.');
          throw error;
        }
        if (!data || !Array.isArray(data.items) || data.items.length > 20) {
          throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat ungültige Playlists geliefert.');
        }
        return { items: data.items.map(mapPlaylist).filter(Boolean), nextOffset: nextOffset(data, offset, 20) };
      });
    },
    async searchPlaylists(query, { offset = 0 } = {}) {
      if (typeof query !== 'string' || query.trim().length > 100) throw providerError(400, 'INVALID_QUERY', 'Der Suchbegriff ist ungültig.');
      if (!Number.isInteger(offset) || offset < 0 || offset > 1000) throw providerError(400, 'INVALID_OFFSET', 'Die Seitenposition ist ungültig.');
      const term = query.trim();
      if (!term) return { items: [], nextOffset: null };
      return cachedPlaylistRead(`playlist-search:${term}:${offset}`, async () => {
        const data = await request('GET', '/search', { q: term, type: 'playlist', offset, limit: 10 });
        const page = data?.playlists;
        if (!page || !Array.isArray(page.items) || page.items.length > 10) throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat ungültige Playlist-Suchergebnisse geliefert.');
        return { items: page.items.map(mapPlaylist).filter(Boolean),
          nextOffset: offset + 10 <= 1000 ? nextOffset(page, offset, 10) : null };
      });
    },
    async playlist(playlistId) {
      if (typeof playlistId !== 'string' || !PLAYLIST_ID.test(playlistId)) throw providerError(400, 'INVALID_PLAYLIST', 'Die Spotify-Playlistkennung ist ungültig.');
      return cachedPlaylistRead(`playlist:${playlistId}`, async () => {
        const known = playlistMetadata.get(playlistId);
        if (known && known.until > Date.now()) return structuredClone(known.value);
        if (known) playlistMetadata.delete(playlistId);
        let data;
        try { data = await request('GET', `/playlists/${playlistId}`, { fields: 'id,name,owner(display_name,id),images,items(total),tracks(total)' }); }
        catch (error) {
          if (error.code === 'SPOTIFY_FORBIDDEN' || error.code === 'SPOTIFY_NOT_FOUND') throw providerError(error.status, 'SPOTIFY_PLAYLIST_UNAVAILABLE', 'Diese Playlist ist für das verbundene Spotify-Konto nicht verfügbar.');
          throw error;
        }
        const value = mapPlaylist(data);
        if (!value || value.id !== playlistId) throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify konnte die Playlist nicht bestätigen.');
        return value;
      });
    },
    async playlistTracks(playlistId, { offset = 0 } = {}) {
      if (typeof playlistId !== 'string' || !PLAYLIST_ID.test(playlistId)) {
        throw providerError(400, 'INVALID_PLAYLIST', 'Die Spotify-Playlistkennung ist ungültig.');
      }
      offsetValue(offset);
      return cachedPlaylistRead(`items:${playlistId}:${offset}`, async () => {
        let data;
        try { data = await request('GET', `/playlists/${playlistId}/items`, { offset, limit: 50 }); }
        catch (error) {
          if (error.code === 'SPOTIFY_FORBIDDEN') throw providerError(403, 'PLAYLIST_CONTENTS_RESTRICTED',
            'Spotify gibt den Playlistinhalt nur für eigene oder zur Zusammenarbeit freigegebene Playlists frei. Playlist-Leserechte prüfen oder die Playlist direkt in Spotify öffnen.');
          if (error.code === 'SPOTIFY_NOT_FOUND') throw providerError(404, 'SPOTIFY_PLAYLIST_UNAVAILABLE', 'Diese Spotify-Playlist ist nicht verfügbar.');
          throw error;
        }
        if (!data || !Array.isArray(data.items) || data.items.length > 50) {
          throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat ungültige Playlisttitel geliefert.');
        }
        const items = data.items.map(entry => {
          const item = entry?.item ?? entry?.track;
          if (entry?.is_local || item?.is_local || item?.is_playable === false) return null;
          return mapTrack(item);
        }).filter(Boolean).map(remember);
        return { playlistId, items, nextOffset: nextOffset(data, offset, 50) };
      });
    },
    async search(query) {
      if (typeof query !== 'string' || query.trim().length > 100) throw providerError(400, 'INVALID_QUERY', 'Der Suchbegriff ist ungültig.');
      const term = query.trim();
      if (!term) return [];
      const data = await request('GET', '/search', { q: term, type: 'track', limit: 10 });
      if (!data || !Array.isArray(data.tracks?.items)) throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat ungültige Suchergebnisse geliefert.');
      return data.tracks.items.map(mapTrack).filter(Boolean).map(remember);
    },
    async queue() {
      const data = await request('GET', '/me/player/queue');
      if (data == null) { previousQueue = []; return { currentlyPlaying: null, items: [] }; }
      if (!Array.isArray(data.queue)) throw providerError(502, 'SPOTIFY_INVALID_RESPONSE', 'Spotify hat eine ungültige Warteschlange geliefert.');
      const available = new Map();
      for (const item of previousQueue) {
        if (!available.has(item.track.id)) available.set(item.track.id, []);
        available.get(item.track.id).push(item);
      }
      // Spotify does not expose native queue-entry IDs or addedAt timestamps.
      // Preserve prior IDs by track occurrence, best effort only; equal tracks
      // may be indistinguishable after changes made in another Spotify client.
      const items = data.queue.map(mapTrack).filter(Boolean).map(track => {
        const prior = available.get(track.id)?.shift();
        return { id: prior?.id ?? `spotify-queue-${randomUUID()}`, track,
          addedAt: prior?.addedAt ?? new Date().toISOString() };
      });
      previousQueue = items;
      return { currentlyPlaying: mapTrack(data.currently_playing), items };
    },
    track: resolveTrack,
    async add(trackId) {
      const resolved = await resolveTrack(trackId);
      await request('POST', '/me/player/queue', { uri: `spotify:track:${trackId}`, ...(selectedDeviceId ? { device_id: selectedDeviceId } : {}) });
      // This ID is an Event-Q acknowledgement, not a Spotify queue entry ID.
      return { id: `spotify-request-${randomUUID()}`, track: resolved, addedAt: new Date().toISOString() };
    },
    async playback() {
      const data = await request('GET', '/me/player');
      if (data == null) return { currentlyPlaying: null, isPlaying: false, progressMs: null, device: null, timestamp: null, itemType: null };
      return {
        currentlyPlaying: mapTrack(data.item), isPlaying: data.is_playing === true,
        progressMs: Number.isInteger(data.progress_ms) && data.progress_ms >= 0 ? data.progress_ms : null,
        device: mapDevice(data.device), timestamp: Number.isFinite(data.timestamp) ? data.timestamp : null,
        itemType: typeof data.currently_playing_type === 'string' ? data.currently_playing_type : data.item?.type ?? null
      };
    },
    devices,
    async setDevice(id) {
      if (id == null || id === '') { selectedDeviceId = null; return { selectedDeviceId: null }; }
      if (typeof id !== 'string' || !DEVICE_ID.test(id)) throw providerError(400, 'INVALID_DEVICE', 'Die Spotify-Gerätekennung ist ungültig.');
      const found = (await devices()).find(device => device.id === id);
      if (!found) throw providerError(404, 'SPOTIFY_DEVICE_NOT_FOUND', 'Dieses Spotify-Gerät ist derzeit nicht verfügbar.');
      if (found.isRestricted) throw providerError(409, 'SPOTIFY_DEVICE_RESTRICTED', 'Dieses Spotify-Gerät erlaubt keine Warteschlangensteuerung.');
      selectedDeviceId = id;
      return { selectedDeviceId };
    },
    async connectivity() {
      const status = typeof auth.status === 'function' ? await auth.status() : null;
      return { mode: 'spotify', configured: true, connected: status?.connected === true || status?.authenticated === true, selectedDeviceId };
    }
  };
}
