import test from 'node:test';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';
import { createPlaylistLibrary } from '../src/playlist-library.js';
const first = { id: 'A'.repeat(22), name: 'First playlist', owner: 'Fixture', trackCount: 99, spotifyUrl: 'https://open.spotify.com/playlist/' + 'A'.repeat(22) };
const second = { ...first, id: 'B'.repeat(22), name: 'Second playlist', spotifyUrl: 'https://open.spotify.com/playlist/' + 'B'.repeat(22) };
async function fixture(t, options = {}) {
  const calls = [];
  const provider = options.provider ?? {
    mode: 'spotify', queueSource: 'native-queue',
    async searchPlaylists(q, { offset }) { calls.push(['search', q, offset]); return { items: offset ? [second] : [first], nextOffset: offset ? null : 10 }; },
    async playlist(id) { calls.push(['metadata', id]); return { ...(id === first.id ? first : second), id }; },
    async queue() { return { currentlyPlaying: null, items: [] }; },
    async add() { throw new Error('Library must not queue songs'); },
    async playback() { throw new Error('Library must not control playback'); }
  };
  const app = createApp({ provider, queueSettleDelaysMs: [], ...options });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const base = 'http://127.0.0.1:' + app.address().port;
  const get = path => fetch(base + path);
  const post = (path, body, headers = {}) => fetch(base + path, { method: 'POST', headers: { 'Content-Type': 'application/json', Origin: base, 'X-Event-Q-Library': '1', ...headers }, body: JSON.stringify(body) });
  return { app, base, get, post, provider, calls };
}
test('playlist search is paginated and read-only; local link addition and hiding share revisions', async t => {
  const f = await fixture(t);
  const initial = await f.get('/api/library').then(r => r.json());
  assert.equal(initial.canEdit, true); assert.deepEqual(initial.added, []);
  const page = await f.get('/api/playlists/search?q=party&offset=0').then(r => r.json());
  assert.equal(page.items[0].id, first.id); assert.equal(page.nextOffset, 10);
  assert.equal((await f.get('/api/playlists/search?q=party&offset=10').then(r => r.json())).items[0].id, second.id);
  assert.deepEqual((await f.get('/api/library').then(r => r.json())).added, []);
  const add = await f.post('/api/library/add', { revision: initial.revision, reference: first.spotifyUrl + '?si=share-tracking' });
  assert.equal(add.status, 200);
  const saved = await add.json();
  assert.equal(saved.added[0].id, first.id); assert.notEqual(saved.revision, initial.revision);
  const hidden = await f.post('/api/library/visibility', { revision: saved.revision, playlistId: first.id, visible: false }).then(r => r.json());
  assert.deepEqual(hidden.hiddenIds, [first.id]);
  const reshown = await f.post('/api/library/add', { revision: hidden.revision, reference: 'spotify:playlist:' + first.id }).then(r => r.json());
  assert.equal(reshown.added.length, 1); assert.deepEqual(reshown.hiddenIds, []);
  assert.deepEqual(f.calls, [['search', 'party', 0], ['search', 'party', 10], ['metadata', first.id], ['metadata', first.id]]);
  const remove = await f.post('/api/library/remove', { revision: reshown.revision, playlistId: first.id }).then(r => r.json());
  assert.deepEqual(remove.added, []);
});
test('concurrent library edits conflict rather than lose another window selection', async t => {
  const f = await fixture(t);
  const state = await f.get('/api/library').then(r => r.json());
  const responses = await Promise.all([first.id, second.id].map(playlistId => f.post('/api/library/visibility', { playlistId, revision: state.revision, visible: false })));
  assert.deepEqual(responses.map(r => r.status).sort(), [200, 409]);
  assert.equal((await f.get('/api/library').then(r => r.json())).hiddenIds.length, 1);
  assert.deepEqual(f.calls, []);
});
test('foreign origins, absent marker, arbitrary URLs and malformed library changes never reach catalog', async t => {
  const f = await fixture(t);
  const { revision } = await f.get('/api/library').then(r => r.json());
  const change = { revision, reference: first.spotifyUrl };
  assert.equal((await f.post('/api/library/add', change, { Origin: 'https://other.example' })).status, 403);
  assert.equal((await f.post('/api/library/add', change, { 'X-Event-Q-Library': '' })).status, 403);
  for (const reference of ['https://evil.example/playlist/' + first.id, 'http://127.0.0.1:8787/api/protection', 'spotify:track:' + first.id]) {
    assert.equal((await f.post('/api/library/add', { revision, reference })).status, 400);
  }
  assert.equal((await f.post('/api/library/add', { ...change, extra: 'field' })).status, 400);
  assert.equal((await f.post('/api/library/visibility', { revision, playlistId: first.id, visible: 'yes' })).status, 400);
  assert.deepEqual(f.calls, []);
});
test('invalid search bounds are refused before a Spotify read and empty search stays empty', async t => {
  const f = await fixture(t);
  for (const query of ['q=a&q=b', 'q=' + 'x'.repeat(101), 'q=x&offset=1001', 'q=x&offset=-1', 'q=x&offset=0&offset=10']) {
    assert.equal((await f.get('/api/playlists/search?' + query)).status, 400);
  }
  assert.deepEqual((await f.get('/api/playlists/search?q= ').then(r => r.json())).items, []);
  assert.deepEqual(f.calls, []);
});
test('account replacement during link metadata lookup cannot persist an old connection result', async t => {
  let release, began;
  const started = new Promise(resolve => { began = resolve; });
  const provider = { mode: 'spotify', async playlist() { began(); return new Promise(resolve => { release = resolve; }); } };
  const spotify = { provider, generation: 1 };
  const f = await fixture(t, { spotify });
  const { revision } = await f.get('/api/library').then(r => r.json());
  const writing = f.post('/api/library/add', { revision, reference: first.id });
  await started; spotify.generation++; release(first);
  assert.equal((await writing).status, 409);
  assert.deepEqual((await f.get('/api/library').then(r => r.json())).added, []);
});
test('native local display preferences stay available during the Spotify window lock', async t => {
  const protection = { status: () => ({ locked: true }), requireUnlocked() { throw Object.assign(new Error('Locked'), { status: 423 }); } };
  const f = await fixture(t, { protection });
  const { revision } = await f.get('/api/library').then(r => r.json());
  const result = await f.post('/api/library/visibility', { revision, playlistId: first.id, visible: false });
  assert.equal(result.status, 200);
  assert.deepEqual((await result.json()).hiddenIds, [first.id]);
  // This permission grants no Spotify configuration or playback privilege.
  assert.equal((await f.post('/api/spotify/device', { deviceId: 'anything' })).status, 423);
});
test('demo playlist references remain local and never fetch a user-supplied URL', async t => {
  const f = await fixture(t, { provider: { mode: 'demo', async playlist(id) { assert.equal(id, 'demo-playlist-1'); return { id, name: 'Demo', owner: 'Event-Q', trackCount: 3 }; } } });
  const { revision } = await f.get('/api/library').then(r => r.json());
  const added = await f.post('/api/library/add', { revision, reference: 'demo-playlist-1' });
  assert.equal(added.status, 200); assert.equal((await added.json()).added[0].id, 'demo-playlist-1');
});
