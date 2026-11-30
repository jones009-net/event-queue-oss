import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpotifyProvider } from '../src/spotify-provider.js';
import { createDemoProvider } from '../src/providers.js';

const a = 'A'.repeat(22), b = 'B'.repeat(22);
const raw = (id = a) => ({ id, name: 'Actual catalogue playlist', owner: { display_name: 'Actual owner' }, items: { total: 321 }, images: [{ url: 'https://i.scdn.co/image/cover' }] });
const json = (value, status = 200) => new Response(JSON.stringify(value), { status });
const auth = { getAccessToken: async () => 'fixture-token' };

test('playlist catalogue search uses fixed official read route, ten-result pages and trusted metadata', async () => {
  const calls = [];
  const provider = createSpotifyProvider({ auth, fetchImpl: async (url, options) => {
    calls.push({ url: new URL(url), method: options.method });
    return json({ playlists: { items: [raw(), null, { ...raw(b), images: [{ url: 'https://other.example/image' }], items: undefined }], next: 'https://evil.example/not-followed?offset=999' } });
  } });
  const [page, same] = await Promise.all([provider.searchPlaylists(' party '), provider.searchPlaylists('party')]);
  assert.equal(calls.length, 1); assert.equal(page, same);
  assert.equal(page.items.length, 2); assert.equal(page.items[0].owner, 'Actual owner');
  assert.equal(page.items[0].trackCount, 321); assert.equal(page.items[1].trackCount, null);
  assert.equal(page.items[1].imageUrl, undefined); assert.equal(page.nextOffset, 10);
  assert.equal(calls[0].method, 'GET'); assert.equal(calls[0].url.origin, 'https://api.spotify.com');
  assert.equal(calls[0].url.pathname, '/v1/search');
  assert.equal(calls[0].url.searchParams.get('type'), 'playlist'); assert.equal(calls[0].url.searchParams.get('limit'), '10');
  assert.equal(calls[0].url.searchParams.get('q'), 'party'); assert.equal(calls[0].url.searchParams.get('offset'), '0');
  const last = await provider.searchPlaylists('party', { offset: 1000 });
  assert.equal(last.nextOffset, null);
  assert.equal(calls[1].url.origin, 'https://api.spotify.com');
});

test('adding a validated search result or followed playlist resolves metadata without another catalogue request', async () => {
  const calls = [];
  const provider = createSpotifyProvider({ auth, fetchImpl: async url => {
    const path = new URL(url).pathname; calls.push(path);
    if (path === '/v1/search') return json({ playlists: { items: [raw(a)], next: null } });
    if (path === '/v1/me/playlists') return json({ items: [raw(b)], next: null });
    return json({ error: { message: 'Should not require another lookup' } }, 403);
  } });
  await provider.searchPlaylists('party');
  await provider.playlists();
  assert.equal((await provider.playlist(a)).name, 'Actual catalogue playlist');
  assert.equal((await provider.playlist(b)).id, b);
  assert.deepEqual(calls, ['/v1/search', '/v1/me/playlists']);
  provider.clearPlaylistCache();
  await assert.rejects(provider.playlist(a), error => error.status === 403 && error.code === 'SPOTIFY_PLAYLIST_UNAVAILABLE');
  assert.equal(calls.at(-1), '/v1/playlists/' + a);
});

test('playlist URL lookup requests only fixed metadata fields and accepts non-owned content omission', async () => {
  let call;
  const provider = createSpotifyProvider({ auth, fetchImpl: async (url, options) => {
    call = { url: new URL(url), method: options.method };
    return json({ ...raw(a), items: undefined, owner: { id: 'actual-owner-id' } });
  } });
  const playlist = await provider.playlist(a);
  assert.equal(playlist.id, a); assert.equal(playlist.owner, 'actual-owner-id'); assert.equal(playlist.trackCount, null);
  assert.equal(call.method, 'GET'); assert.equal(call.url.pathname, '/v1/playlists/' + a);
  assert.equal(call.url.searchParams.get('fields'), 'id,name,owner(display_name,id),images,items(total),tracks(total)');
  assert.equal(provider.followPlaylist, undefined); assert.equal(provider.unfollowPlaylist, undefined);
});

test('playlist search/lookup reject invalid inputs and malformed responses without leaking upstream errors', async () => {
  let calls = 0;
  const provider = createSpotifyProvider({ auth, fetchImpl: async () => { calls++; return json({ error: { message: 'private-token-and-diagnostics' } }, 403); } });
  for (const value of [-1, 1001, 0.5, '10']) await assert.rejects(provider.searchPlaylists('party', { offset: value }), error => error.status === 400);
  for (const value of ['../me/player/play', 'https://evil.example', 'short', null]) await assert.rejects(provider.playlist(value), error => error.status === 400);
  await assert.rejects(provider.searchPlaylists('x'.repeat(101)), error => error.status === 400);
  assert.deepEqual(await provider.searchPlaylists(''), { items: [], nextOffset: null });
  assert.equal(calls, 0);
  await assert.rejects(provider.playlist(a), error => error.status === 403 && error.code === 'SPOTIFY_PLAYLIST_UNAVAILABLE' && !error.message.includes('private'));
  const malformed = createSpotifyProvider({ auth, fetchImpl: async () => json({ playlists: { items: Array.from({ length: 11 }, () => raw()) } }) });
  await assert.rejects(malformed.searchPlaylists('party'), error => error.code === 'SPOTIFY_INVALID_RESPONSE');
  const mismatched = createSpotifyProvider({ auth, fetchImpl: async () => json(raw(b)) });
  await assert.rejects(mismatched.playlist(a), error => error.code === 'SPOTIFY_INVALID_RESPONSE');
});

test('cleared or unauthenticated metadata cannot seed a fresh account from an old in-flight search', async () => {
  let release, started, connected = true;
  const began = new Promise(resolve => { started = resolve; });
  const provider = createSpotifyProvider({ auth: { getAccessToken: async () => { if (!connected) throw new Error('No authentication'); return 'fixture-token'; } }, fetchImpl: async url => {
    if (new URL(url).pathname === '/v1/search') { started(); return new Promise(resolve => { release = resolve; }); }
    return json({ error: {} }, 403);
  } });
  const pending = provider.searchPlaylists('party'); await began;
  provider.clearPlaylistCache(); release(json({ playlists: { items: [raw(a)], next: null } })); await pending;
  await assert.rejects(provider.playlist(a), error => error.code === 'SPOTIFY_PLAYLIST_UNAVAILABLE');
  connected = false;
  await assert.rejects(provider.playlist(a), error => error.code === 'SPOTIFY_AUTH_REQUIRED');
});

test('demo playlist search/lookup remain explicitly demo and never synthesize Spotify metadata', async () => {
  const provider = createDemoProvider();
  const page = await provider.searchPlaylists('feiern');
  assert.equal(page.items.length, 1); assert.equal(page.items[0].id, 'demo-playlist-1');
  assert.equal((await provider.playlist(page.items[0].id)).owner, 'Event-Q Demo');
  await assert.rejects(provider.playlist(a), error => error.status === 404);
});
