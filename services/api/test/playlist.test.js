import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpotifyProvider } from '../src/spotify-provider.js';
import { createApp } from '../src/app.js';
import { SPOTIFY_SCOPES } from '../src/spotify-auth.js';

const playlistId = 'P'.repeat(22);
const trackId = 'T'.repeat(22);
const track = {
  id: trackId, type: 'track', name: 'Playlist song', duration_ms: 180000,
  artists: [{ name: 'Fixture artist' }], album: { images: [{ url: 'https://i.scdn.co/image/cover' }] }
};
const playlist = {
  id: playlistId, name: 'Private fixture', owner: { display_name: 'Fixture owner' },
  items: { total: 12 }, images: [{ url: 'https://i.scdn.co/image/playlist-cover' }]
};
const json = (value, status = 200) => new Response(JSON.stringify(value), { status });
const auth = { getAccessToken: async () => 'fixture-token' };

async function fixture(t, options = {}) {
  const app = createApp(options);
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  return 'http://127.0.0.1:' + app.address().port;
}

test('playlist list maps modern and legacy metadata and only exposes bounded numeric pagination', async () => {
  const calls = [];
  const provider = createSpotifyProvider({
    auth,
    fetchImpl: async (url, options) => {
      calls.push({ url: new URL(url), method: options.method });
      return json({
        items: [playlist, { ...playlist, id: 'L'.repeat(22), items: undefined, tracks: { total: 7 },
          images: [{ url: 'https://untrusted.example/image' }] }],
        next: 'https://untrusted.example/arbitrary?offset=999'
      });
    }
  });
  const [page, duplicate] = await Promise.all([provider.playlists(), provider.playlists()]);
  assert.equal(calls.length, 1);
  assert.equal(page, duplicate);
  assert.equal(page.nextOffset, 20);
  assert.deepEqual(page.items[0], {
    id: playlistId, name: 'Private fixture', owner: 'Fixture owner', trackCount: 12,
    spotifyUrl: 'https://open.spotify.com/playlist/' + playlistId,
    imageUrl: 'https://i.scdn.co/image/playlist-cover'
  });
  assert.equal(page.items[1].trackCount, 7);
  assert.equal(page.items[1].imageUrl, undefined);
  assert.equal(calls[0].method, 'GET');
  assert.equal(calls[0].url.pathname, '/v1/me/playlists');
  assert.equal(calls[0].url.searchParams.get('limit'), '20');
  await provider.playlists({ offset: 20 });
  assert.equal(calls[1].url.origin, 'https://api.spotify.com');
  assert.equal(calls[1].url.searchParams.get('offset'), '20');
});

test('playlist items use the current items endpoint and skip unsupported or unavailable content', async () => {
  const calls = [];
  const provider = createSpotifyProvider({
    auth,
    fetchImpl: async (url, options) => {
      const parsed = new URL(url);
      calls.push([options.method, parsed.pathname, parsed.searchParams.get('offset'), parsed.searchParams.get('limit')]);
      return json({
        items: [{ item: track }, { track: { ...track, id: 'U'.repeat(22) } }, { item: null },
          { item: { ...track, type: 'episode' } }, { is_local: true, item: track },
          { item: { ...track, is_playable: false } }],
        next: 'https://api.spotify.com/next'
      });
    }
  });
  const page = await provider.playlistTracks(playlistId, { offset: 50 });
  assert.equal(page.playlistId, playlistId);
  assert.equal(page.items.length, 2);
  assert.equal(page.items[0].title, 'Playlist song');
  assert.equal(page.items[0].spotifyUrl, 'https://open.spotify.com/track/' + trackId);
  assert.equal(page.nextOffset, 100);
  assert.deepEqual(calls, [['GET', '/v1/playlists/' + playlistId + '/items', '50', '50']]);
  await provider.playlistTracks(playlistId, { offset: 50 });
  assert.equal(calls.length, 1);
});

test('playlist validation rejects proxy paths and invalid offsets before contacting Spotify', async () => {
  let calls = 0;
  const provider = createSpotifyProvider({ auth, fetchImpl: async () => { calls++; throw new Error('No request expected'); } });
  for (const value of [-1, 100001, 1.5, '20']) {
    await assert.rejects(provider.playlists({ offset: value }), error => error.status === 400 && error.code === 'INVALID_OFFSET');
    await assert.rejects(provider.playlistTracks(playlistId, { offset: value }), error => error.status === 400);
  }
  for (const value of ['../../me/player/play', 'https://evil.example', 'short', null]) {
    await assert.rejects(provider.playlistTracks(value), error => error.status === 400 && error.code === 'INVALID_PLAYLIST');
  }
  assert.equal(calls, 0);
});

test('restricted playlist content does not remove its metadata or leak Spotify error text', async () => {
  const provider = createSpotifyProvider({
    auth,
    fetchImpl: async url => new URL(url).pathname === '/v1/me/playlists'
      ? json({ items: [playlist], next: null })
      : json({ error: { message: 'sensitive upstream diagnostic fixture-token' } }, 403)
  });
  assert.equal((await provider.playlists()).items[0].name, playlist.name);
  await assert.rejects(provider.playlistTracks(playlistId), error =>
    error.status === 403 && error.code === 'PLAYLIST_CONTENTS_RESTRICTED' &&
    !error.message.includes('fixture-token'));
  assert.equal((await provider.playlists()).items[0].id, playlistId);
  assert.equal(provider.play, undefined);
  assert.equal(provider.skip, undefined);
});

test('private playlist cache is cleared explicitly and is never served after failed token access', async () => {
  let connected = true;
  let reads = 0;
  const provider = createSpotifyProvider({
    auth: { getAccessToken: async () => { if (!connected) throw new Error('Logged out'); return 'fixture-token'; } },
    fetchImpl: async () => { reads++; return json({ items: [playlist], next: null }); }
  });
  await provider.playlists();
  await provider.playlists();
  assert.equal(reads, 1);
  provider.clearPlaylistCache();
  await provider.playlists();
  assert.equal(reads, 2);
  connected = false;
  await assert.rejects(provider.playlists(), error => error.code === 'SPOTIFY_AUTH_REQUIRED');
  assert.equal(reads, 2);
});

test('demo playlist routes browse and paginate without changing playback or queue', async t => {
  const base = await fixture(t);
  const list = await fetch(base + '/api/playlists').then(response => response.json());
  assert.equal(list.mode, 'demo');
  assert.equal(list.items.length, 2);
  const page = await fetch(base + '/api/playlists/' + list.items[0].id + '/tracks').then(response => response.json());
  assert.equal(page.playlistId, list.items[0].id);
  assert.equal(page.items.length, 3);
  assert.equal((await fetch(base + '/api/playlists?offset=20').then(response => response.json())).items.length, 0);
  for (const query of ['offset=-1', 'offset=100001', 'offset=1.1', 'offset=0&offset=20']) {
    assert.equal((await fetch(base + '/api/playlists?' + query)).status, 400);
  }
  assert.equal((await fetch(base + '/api/playlists/missing/tracks')).status, 404);
  assert.equal((await fetch(base + '/api/playlists/demo-playlist-1/tracks', { method: 'POST' })).status, 404);
  const queue = await fetch(base + '/api/queue').then(response => response.json());
  assert.deepEqual(queue.items, []);
  assert.equal(queue.currentlyPlaying, null);
});

test('OAuth callback clears cached private playlists before a newly connected account can read them', async t => {
  let reads = 0;
  const provider = createSpotifyProvider({
    auth, fetchImpl: async () => { reads++; return json({ items: [playlist], next: null }); }
  });
  const spotify = {
    provider, generation: 1,
    async callback(req, res) { this.generation++; res.writeHead(303, { Location: '/' }); res.end(); }
  };
  const base = await fixture(t, { spotify });
  assert.equal((await fetch(base + '/api/playlists')).status, 200);
  assert.equal(reads, 1);
  const callback = await fetch(base + '/auth/spotify/callback', { redirect: 'manual' });
  assert.equal(callback.status, 303);
  assert.equal((await fetch(base + '/api/playlists')).status, 200);
  assert.equal(reads, 2);
});

test('playlist reads cannot return a previous connection response after an account change', async t => {
  let resolvePage;
  let started;
  const began = new Promise(resolve => { started = resolve; });
  const provider = createSpotifyProvider({
    auth, fetchImpl: async () => { started(); return new Promise(resolve => { resolvePage = resolve; }); }
  });
  const spotify = { provider, generation: 1 };
  const base = await fixture(t, { spotify });
  const response = fetch(base + '/api/playlists');
  await began;
  spotify.generation++;
  provider.clearPlaylistCache();
  resolvePage(json({ items: [playlist], next: null }));
  const result = await response;
  assert.equal(result.status, 409);
  assert.equal((await result.json()).error.code, 'CONNECTION_CHANGED');
});

test('playlist OAuth scopes request read access without playlist mutation permissions', () => {
  assert.ok(SPOTIFY_SCOPES.includes('playlist-read-private'));
  assert.ok(SPOTIFY_SCOPES.includes('playlist-read-collaborative'));
  assert.equal(SPOTIFY_SCOPES.some(scope => scope.startsWith('playlist-modify-')), false);
});
