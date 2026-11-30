import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, readFile, writeFile, rm, readdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve, sep } from 'node:path';
import { createPlaylistLibrary, parsePlaylistReference } from '../src/playlist-library.js';

const a = 'A'.repeat(22), b = 'B'.repeat(22), c = 'C'.repeat(22);
const summary = (id = a) => ({ id, name: 'Party fixture', owner: 'Fixture owner', trackCount: 99,
  spotifyUrl: `https://open.spotify.com/playlist/${id}`, imageUrl: 'https://i.scdn.co/image/cover' });
async function fixture(t) {
  const directory = await mkdtemp(join(tmpdir(), 'event-q-library-'));
  assert.ok(resolve(directory).startsWith(resolve(tmpdir()) + sep));
  t.after(async () => { if (!resolve(directory).startsWith(resolve(tmpdir()) + sep)) throw new Error('Unsafe fixture cleanup'); await rm(directory, { recursive: true, force: true }); });
  return { directory, file: join(directory, 'library.json') };
}

test('playlist references accept only bounded fixed Spotify playlist forms without following URLs', () => {
  for (const reference of [a, `spotify:playlist:${a}`, `https://open.spotify.com/playlist/${a}`, ` https://open.spotify.com/playlist/${a}/?si=ignored&next=https://evil.example `,
    `https://open.spotify.com/intl-de/playlist/${a}`]) assert.equal(parsePlaylistReference(reference), a);
  for (const reference of [null, '', 'short', `http://open.spotify.com/playlist/${a}`, `https://open.spotify.com.evil.example/playlist/${a}`,
    `https://evil.example/playlist/${a}`, `https://open.spotify.com@evil.example/playlist/${a}`, `https://user:secret@open.spotify.com/playlist/${a}`,
    `https://open.spotify.com:8443/playlist/${a}`, `https://open.spotify.com/track/${a}`, `https://open.spotify.com/playlist/${a}/../${b}`,
    `https://open.spotify.com/playlist/${a}#fragment`, `spotify:track:${a}`, `https://spotify.link/short`, 'x'.repeat(2049)]) {
    assert.throws(() => parsePlaylistReference(reference), error => error.status === 400 && error.code === 'INVALID_PLAYLIST_REFERENCE');
  }
});

test('defaults show followed lists and added playlists deduplicate with current metadata', () => {
  const library = createPlaylistLibrary({ file: null });
  const initial = library.snapshot('spotify');
  assert.deepEqual(initial.hiddenIds, []); assert.deepEqual(initial.added, []);
  const added = library.add('spotify', summary(a), initial.revision);
  assert.notEqual(added.revision, initial.revision);
  const visible = library.visible('spotify', [{ ...summary(a), name: 'Refreshed followed title' }, summary(b)]);
  assert.deepEqual(visible.map(item => item.id), [a, b]);
  assert.equal(visible[0].name, 'Refreshed followed title');
  const repeated = library.add('spotify', summary(a), added.revision);
  assert.equal(repeated.revision, added.revision);
  assert.equal(repeated.added.length, 1);
});

test('hide and show are reversible local preferences; add unhides and revisions reject stale windows', () => {
  const library = createPlaylistLibrary({ file: null });
  const initial = library.snapshot('spotify');
  const hidden = library.setVisibility('spotify', a, false, initial.revision);
  assert.deepEqual(library.visible('spotify', [summary(a), summary(b)]).map(item => item.id), [b]);
  assert.throws(() => library.setVisibility('spotify', b, false, initial.revision), error => error.status === 409 && error.code === 'PLAYLIST_LIBRARY_CONFLICT');
  const duplicate = library.setVisibility('spotify', a, false, hidden.revision);
  assert.equal(duplicate.revision, hidden.revision);
  const added = library.add('spotify', summary(a), hidden.revision);
  assert.deepEqual(added.hiddenIds, []);
  const removed = library.remove('spotify', a, added.revision);
  assert.deepEqual(removed.added, []);
  assert.deepEqual(library.visible('spotify', [summary(a)]).map(item => item.id), [a]);
});

test('library survives atomic persistence, keeps demo isolated and returns no mutable internal objects', async t => {
  const { directory, file } = await fixture(t);
  const library = createPlaylistLibrary({ file });
  let state = library.snapshot('spotify');
  state = library.add('spotify', summary(a), state.revision);
  state = library.setVisibility('spotify', b, false, state.revision);
  const demo = library.snapshot('demo');
  assert.deepEqual(demo.added, []); assert.deepEqual(demo.hiddenIds, []);
  library.add('demo', { id: 'demo-playlist-1', name: 'Demo', owner: 'Fixture', trackCount: 2 }, demo.revision);
  const loaded = createPlaylistLibrary({ file });
  assert.deepEqual(loaded.snapshot('spotify'), state);
  const leaked = loaded.snapshot('spotify'); leaked.added[0].name = 'Changed copy'; leaked.hiddenIds.push(c);
  assert.deepEqual(loaded.snapshot('spotify'), state);
  assert.deepEqual(await readdir(directory), ['library.json']);
  const raw = JSON.parse(await readFile(file, 'utf8'));
  assert.equal(raw.version, 1); assert.equal(raw.modes.demo.added[0].name, 'Demo');
});

test('failed writes never publish a changed selection or consume its revision', () => {
  let failWrite = true, writes = 0;
  const library = createPlaylistLibrary({ file: join(tmpdir(), 'unused-event-q-library-fixture'), writeImpl() { writes++; if (failWrite) throw new Error('Disk fixture failure'); } });
  const initial = library.snapshot('spotify');
  assert.throws(() => library.add('spotify', summary(), initial.revision), error => error.status === 503 && error.code === 'PLAYLIST_LIBRARY_UNAVAILABLE');
  assert.deepEqual(library.snapshot('spotify'), initial);
  failWrite = false;
  assert.equal(library.add('spotify', summary(), initial.revision).added.length, 1);
  assert.equal(writes, 2);
});

test('corrupt and oversized storage do not stop construction or overwrite the damaged file', async t => {
  const { file } = await fixture(t);
  for (const body of ['{"version":1,"modes":{}}', 'x'.repeat(2000001)]) {
    await writeFile(file, body);
    const library = createPlaylistLibrary({ file });
    assert.throws(() => library.snapshot('spotify'), error => error.status === 503 && error.code === 'PLAYLIST_LIBRARY_UNAVAILABLE');
    assert.throws(() => library.setVisibility('spotify', a, false, 'irrelevant'), error => error.status === 503);
    assert.equal(await readFile(file, 'utf8'), body);
  }
});

test('invalid metadata, malicious artwork and bounded capacity never alter a valid library', () => {
  const library = createPlaylistLibrary({ file: null, maxAdded: 1, maxHidden: 1 });
  const initial = library.snapshot('spotify');
  for (const value of [{ ...summary(), id: 'short' }, { ...summary(), name: '' }, { ...summary(), owner: 'x'.repeat(501) },
    { ...summary(), trackCount: -1 }, { ...summary(), imageUrl: 'https://evil.example/image' }, { ...summary(), imageUrl: 'http://i.scdn.co/image' }]) {
    assert.throws(() => library.add('spotify', value, initial.revision), error => error.status === 400);
  }
  assert.deepEqual(library.snapshot('spotify'), initial);
  const added = library.add('spotify', summary(a), initial.revision);
  assert.throws(() => library.add('spotify', summary(b), added.revision), error => error.status === 429);
  const hidden = library.setVisibility('spotify', b, false, added.revision);
  assert.throws(() => library.setVisibility('spotify', c, false, hidden.revision), error => error.status === 429);
  assert.equal(library.snapshot('spotify').revision, hidden.revision);
  assert.throws(() => library.setVisibility('spotify', a, 'true', hidden.revision), error => error.status === 400);
});


test('UTF-8 serialized size is bounded before persistence and publication', () => {
  let writtenBytes = 0, writes = 0;
  const library = createPlaylistLibrary({
    file: join(tmpdir(), 'unused-event-q-size-fixture-' + Date.now()),
    writeImpl(file, value) { writtenBytes = Buffer.byteLength(JSON.stringify(value) + '\n', 'utf8'); writes++; assert.ok(writtenBytes <= 2000000); }
  });
  let state = library.snapshot('spotify');
  let rejected = false;
  for (let i = 0; i < 500; i++) {
    const id = i.toString(36).padStart(22, 'A');
    const before = state;
    try {
      state = library.add('spotify', { ...summary(id), name: '名'.repeat(1000), owner: '人'.repeat(500), imageUrl: 'https://i.scdn.co/image/' + 'a'.repeat(4000) }, state.revision);
    } catch (error) {
      assert.equal(error.status, 429); assert.equal(error.code, 'PLAYLIST_LIBRARY_CAPACITY');
      const after = library.snapshot('spotify');
      assert.equal(after.revision, before.revision); assert.equal(after.added.length, before.added.length);
      assert.deepEqual(after, before);
      assert.ok(after.added.length < 500);
      rejected = true; break;
    }
  }
  assert.equal(rejected, true); assert.ok(writes > 0); assert.ok(writtenBytes <= 2000000);
});
