export const demoTracks = Object.freeze([
  { id: 'demo-1', title: 'Midnight Lights', artist: 'Demo Ensemble', album: 'Night Session · Demo', durationMs: 214000 },
  { id: 'demo-2', title: 'Golden Hour', artist: 'Demo Ensemble', album: 'Night Session · Demo', durationMs: 192000 },
  { id: 'demo-3', title: 'Afterglow', artist: 'Studio Friends', album: 'Studio Sessions · Demo', durationMs: 238000 },
  { id: 'demo-4', title: 'Together Tonight', artist: 'Studio Friends', album: 'Studio Sessions · Demo', durationMs: 201000 }
]);

export function createDemoProvider() {
  const entries = [];
  const playlists = [
    { id: 'demo-playlist-1', name: 'Gemeinsam feiern', owner: 'Event-Q Demo', trackCount: 3 },
    { id: 'demo-playlist-2', name: 'Später am Abend', owner: 'Event-Q Demo', trackCount: 2 }
  ];
  const playlistTracks = { 'demo-playlist-1': demoTracks.slice(0, 3), 'demo-playlist-2': demoTracks.slice(2) };
  const validOffset = offset => {
    if (!Number.isInteger(offset) || offset < 0 || offset > 100000) throw Object.assign(new Error('Invalid page offset'), { status: 400, code: 'INVALID_OFFSET' });
  };
  const track = trackId => {
    const found = demoTracks.find(t => t.id === trackId);
    if (!found) throw Object.assign(new Error('Unknown demo track'), { status: 404, code: 'TRACK_NOT_FOUND' });
    return { ...found };
  };
  return {
    mode: 'demo',
    async track(trackId) { return track(trackId); },
    async playlists({ offset = 0 } = {}) {
      validOffset(offset);
      return { items: playlists.slice(offset, offset + 20).map(item => ({ ...item })), nextOffset: null };
    },
    async searchPlaylists(query, { offset = 0 } = {}) {
      if (typeof query !== 'string' || query.trim().length > 100) throw Object.assign(new Error('Invalid query'), { status: 400, code: 'INVALID_QUERY' });
      if (!Number.isInteger(offset) || offset < 0 || offset > 1000) throw Object.assign(new Error('Invalid page offset'), { status: 400, code: 'INVALID_OFFSET' });
      const term = query.trim().toLocaleLowerCase();
      const items = term ? playlists.filter(item => `${item.name} ${item.owner}`.toLocaleLowerCase().includes(term)) : [];
      return { items: items.slice(offset, offset + 10).map(item => ({ ...item })), nextOffset: null };
    },
    async playlist(playlistId) {
      const value = playlists.find(item => item.id === playlistId);
      if (!value) throw Object.assign(new Error('Playlist not found'), { status: 404, code: 'PLAYLIST_NOT_FOUND' });
      return { ...value };
    },
    async playlistTracks(playlistId, { offset = 0 } = {}) {
      validOffset(offset);
      if (!Object.hasOwn(playlistTracks, playlistId)) throw Object.assign(new Error('Playlist not found'), { status: 404, code: 'PLAYLIST_NOT_FOUND' });
      return { playlistId, items: playlistTracks[playlistId].slice(offset, offset + 50).map(item => ({ ...item })), nextOffset: null };
    },
    async search(query) {
      const term = query.toLocaleLowerCase();
      return demoTracks.filter(t => `${t.title} ${t.artist}`.toLocaleLowerCase().includes(term));
    },
    async queue() { return { currentlyPlaying: null, items: entries.map(e => ({ ...e, track: { ...e.track } })) }; },
    async add(trackId) {
      const track = demoTracks.find(t => t.id === trackId);
      if (!track) throw Object.assign(new Error('Unknown demo track'), { status: 404, code: 'TRACK_NOT_FOUND' });
      const item = { id: crypto.randomUUID(), track, addedAt: new Date().toISOString() };
      entries.push(item);
      return item;
    }
  };
}

export { createSpotifyProvider } from './spotify-provider.js';
