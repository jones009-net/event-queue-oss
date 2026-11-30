import { randomUUID } from 'node:crypto';
import { mkdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const defaultFile = fileURLToPath(new URL('../../../.local/playlist-library.json', import.meta.url));
const MODES = ['demo', 'spotify'];
const MAX_FILE_BYTES = 2000000;
const SPOTIFY_ID = /^[A-Za-z0-9]{22}$/;
const DEMO_ID = /^[A-Za-z0-9_-]{1,100}$/;
const REVISION = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;
const IMAGE_HOSTS = new Set(['i.scdn.co', 'mosaic.scdn.co', 'image-cdn-ak.spotifycdn.com', 'image-cdn-fa.spotifycdn.com']);
const fail = (status, code, message) => Object.assign(new Error(message), { status, code });
const object = value => value && typeof value === 'object' && !Array.isArray(value);
const exact = (value, keys) => object(value) && Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
const validId = (mode, id) => typeof id === 'string' && (mode === 'spotify' ? SPOTIFY_ID : DEMO_ID).test(id);
const clone = value => structuredClone(value);

/** Parse only fixed Spotify playlist identifiers; never fetch or follow a supplied URL. */
export function parsePlaylistReference(value) {
  const invalid = () => fail(400, 'INVALID_PLAYLIST_REFERENCE', 'Bitte einen vollständigen Spotify-Playlist-Link oder eine spotify:playlist:-Kennung eingeben.');
  if (typeof value !== 'string' || value.length > 2048) throw invalid();
  const reference = value.trim();
  if (SPOTIFY_ID.test(reference)) return reference;
  const uri = /^spotify:playlist:([A-Za-z0-9]{22})$/.exec(reference);
  if (uri) return uri[1];
  let url;
  try { url = new URL(reference); } catch { throw invalid(); }
  const rawPath = /^https:\/\/[^/?#]+([^?#]*)/.exec(reference)?.[1];
  const path = /^\/(?:intl-[a-z]{2}\/)?playlist\/([A-Za-z0-9]{22})\/?$/.exec(rawPath ?? '');
  if (url.protocol !== 'https:' || url.hostname !== 'open.spotify.com' || url.username || url.password || url.port || url.hash || !path || rawPath !== url.pathname) throw invalid();
  // Share tracking parameters are discarded. The caller uses only the validated ID.
  return path[1];
}

function playlist(mode, value) {
  if (!object(value) || !validId(mode, value.id) || typeof value.name !== 'string' || !value.name.trim() || value.name.length > 1000 ||
      typeof value.owner !== 'string' || value.owner.length > 500 ||
      !(value.trackCount === null || Number.isSafeInteger(value.trackCount) && value.trackCount >= 0 && value.trackCount <= 10000000)) {
    throw fail(400, 'INVALID_PLAYLIST', 'Die Playlist-Metadaten sind ungültig.');
  }
  let imageUrl;
  if (value.imageUrl !== undefined) {
    let url;
    try { url = new URL(value.imageUrl); } catch { throw fail(400, 'INVALID_PLAYLIST', 'Das Playlist-Cover ist ungültig.'); }
    if (typeof value.imageUrl !== 'string' || value.imageUrl.length > 4096 || url.href.length > 4096 || url.protocol !== 'https:' || !IMAGE_HOSTS.has(url.hostname) || url.port || url.username || url.password) {
      throw fail(400, 'INVALID_PLAYLIST', 'Das Playlist-Cover ist ungültig.');
    }
    imageUrl = url.href;
  }
  return { id: value.id, name: value.name, owner: value.owner, trackCount: value.trackCount,
    ...(mode === 'spotify' ? { spotifyUrl: `https://open.spotify.com/playlist/${value.id}` } : {}),
    ...(imageUrl ? { imageUrl } : {}) };
}

function atomicWrite(file, value) {
  mkdirSync(dirname(file), { recursive: true });
  const temporary = file + '.' + randomUUID() + '.tmp';
  try {
    writeFileSync(temporary, JSON.stringify(value) + '\n', { mode: 0o600, flag: 'wx' });
    renameSync(temporary, file);
  } finally {
    try { unlinkSync(temporary); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
}

/** Event-Q navigation preferences only. Never changes a Spotify playlist or following state. */
export function createPlaylistLibrary({ file = defaultFile, maxAdded = 500, maxHidden = 2000, writeImpl = atomicWrite } = {}) {
  if (!Number.isInteger(maxAdded) || maxAdded < 1 || maxAdded > 500 || !Number.isInteger(maxHidden) || maxHidden < 1 || maxHidden > 2000 || typeof writeImpl !== 'function') throw new TypeError('Invalid playlist library options.');
  const empty = () => ({ revision: randomUUID(), hiddenIds: [], added: [] });
  let saved = { version: 1, modes: { demo: empty(), spotify: empty() } };
  let storageError = false;
  if (file != null) {
    try {
      if (statSync(file).size > MAX_FILE_BYTES) throw new Error('Library exceeds size limit');
      const stored = JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
      if (!exact(stored, ['version', 'modes']) || stored.version !== 1 || !exact(stored.modes, MODES)) throw new Error('Invalid library');
      for (const mode of MODES) {
        const bucket = stored.modes[mode];
        if (!exact(bucket, ['revision', 'hiddenIds', 'added']) || !REVISION.test(bucket.revision ?? '') || !Array.isArray(bucket.hiddenIds) || bucket.hiddenIds.length > maxHidden ||
            new Set(bucket.hiddenIds).size !== bucket.hiddenIds.length || bucket.hiddenIds.some(id => !validId(mode, id)) ||
            !Array.isArray(bucket.added) || bucket.added.length > maxAdded || new Set(bucket.added.map(item => item?.id)).size !== bucket.added.length) throw new Error('Invalid library section');
        for (const item of bucket.added) {
          if (!object(item) || Object.keys(item).some(key => !['id', 'name', 'owner', 'trackCount', 'spotifyUrl', 'imageUrl'].includes(key))) throw new Error('Invalid playlist fields');
          const normalized = playlist(mode, item);
          if (JSON.stringify(normalized) !== JSON.stringify(item)) {
            // Property order is not significant; normalized values are.
            if (Object.keys(normalized).length !== Object.keys(item).length || Object.entries(normalized).some(([key, value]) => value !== item[key])) throw new Error('Invalid playlist metadata');
          }
        }
      }
      saved = stored;
    } catch (error) {
      if (error.code !== 'ENOENT') storageError = true;
    }
  }
  function bucket(mode) {
    if (!MODES.includes(mode)) throw new TypeError('Invalid playlist mode.');
    if (storageError) throw fail(503, 'PLAYLIST_LIBRARY_UNAVAILABLE', 'Die gespeicherte Playlist-Auswahl kann nicht gelesen werden. Sie wurde nicht zurückgesetzt.');
    return saved.modes[mode];
  }
  function change(mode, expectedRevision, mutation) {
    const current = bucket(mode);
    if (typeof expectedRevision !== 'string' || current.revision !== expectedRevision) throw fail(409, 'PLAYLIST_LIBRARY_CONFLICT', 'Die Playlist-Auswahl wurde inzwischen geändert. Bitte neu laden.');
    const next = clone(current);
    if (!mutation(next)) return clone(current);
    next.revision = randomUUID();
    const updated = { ...saved, modes: { ...saved.modes, [mode]: next } };
    if (Buffer.byteLength(JSON.stringify(updated) + '\n', 'utf8') > MAX_FILE_BYTES) throw fail(429, 'PLAYLIST_LIBRARY_CAPACITY', 'Die gespeicherte Playlist-Auswahl ist zu groß. Bitte zuerst einen gespeicherten Link entfernen.');
    try { if (file != null) writeImpl(file, updated); }
    catch { throw fail(503, 'PLAYLIST_LIBRARY_UNAVAILABLE', 'Die Playlist-Auswahl konnte nicht gespeichert werden. Bitte erneut laden.'); }
    saved = updated;
    return clone(next);
  }
  return Object.freeze({
    snapshot(mode) { return clone(bucket(mode)); },
    visible(mode, items) {
      const state = bucket(mode);
      const hidden = new Set(state.hiddenIds);
      return [...new Map([...state.added, ...items].filter(item => !hidden.has(item.id)).map(item => [item.id, clone(item)])).values()];
    },
    add(mode, value, expectedRevision) {
      const item = playlist(mode, value);
      return change(mode, expectedRevision, next => {
        const index = next.added.findIndex(old => old.id === item.id);
        const wasHidden = next.hiddenIds.includes(item.id);
        next.hiddenIds = next.hiddenIds.filter(id => id !== item.id);
        if (index >= 0) {
          if (!wasHidden && JSON.stringify(next.added[index]) === JSON.stringify(item)) return false;
          next.added[index] = item;
        } else {
          if (next.added.length >= maxAdded) throw fail(429, 'PLAYLIST_LIBRARY_CAPACITY', 'Die Playlist-Auswahl ist voll. Bitte zuerst einen gespeicherten Link entfernen.');
          next.added.push(item);
        }
        return true;
      });
    },
    setVisibility(mode, id, visible, expectedRevision) {
      if (!validId(mode, id) || typeof visible !== 'boolean') throw fail(400, 'INVALID_PLAYLIST_VISIBILITY', 'Bitte Playlist und Sichtbarkeit angeben.');
      return change(mode, expectedRevision, next => {
        const hidden = next.hiddenIds.includes(id);
        if (visible === !hidden) return false;
        if (visible) next.hiddenIds = next.hiddenIds.filter(old => old !== id);
        else {
          if (next.hiddenIds.length >= maxHidden) throw fail(429, 'PLAYLIST_LIBRARY_CAPACITY', 'Zu viele ausgeblendete Playlists. Bitte zuerst wieder eine einblenden.');
          next.hiddenIds.push(id);
        }
        return true;
      });
    },
    remove(mode, id, expectedRevision) {
      if (!validId(mode, id)) throw fail(400, 'INVALID_PLAYLIST', 'Die Playlistkennung ist ungültig.');
      return change(mode, expectedRevision, next => {
        if (!next.added.some(item => item.id === id)) return false;
        next.added = next.added.filter(item => item.id !== id);
        return true;
      });
    }
  });
}
