import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpotifyProvider } from '../src/spotify-provider.js';
import { createApp } from '../src/app.js';

const id='A'.repeat(22);
const track={id,type:'track',name:'Live fixture',duration_ms:240000,artists:[{name:'Fixture artist'}],album:{images:[{url:'https://i.scdn.co/image/test'}]}};
const json=value=>new Response(JSON.stringify(value),{status:200});
const auth={getAccessToken:async()=> 'test-token',status:()=>({connected:true})};

test('search and one enqueue use no playback-interrupting request',async()=>{
 const calls=[];const provider=createSpotifyProvider({auth,fetchImpl:async(url,options)=>{const u=new URL(url);calls.push([options.method,u.pathname,u.search]);if(u.pathname==='/v1/search')return json({tracks:{items:[track]}});if(u.pathname==='/v1/me/player/queue'&&options.method==='POST')return new Response(null,{status:204});throw new Error('Unexpected call');}});
 const results=await provider.search('Fixture');assert.equal(results[0].id,id);assert.equal(results[0].spotifyUrl,'https://open.spotify.com/track/'+id);
 const added=await provider.add(id);assert.equal(added.track.id,id);assert.equal(calls.filter(c=>c[0]==='POST').length,1);assert.deepEqual(calls.map(c=>c.slice(0,2)),[['GET','/v1/search'],['POST','/v1/me/player/queue']]);assert.match(calls[1][2],/uri=spotify%3Atrack%3A/);
});

test('playback and queue read preserve remote state and occurrence IDs',async()=>{
 const provider=createSpotifyProvider({auth,fetchImpl:async url=>new URL(url).pathname.endsWith('/queue')?json({currently_playing:track,queue:[track,track]}):json({item:track,is_playing:true,progress_ms:42000,timestamp:123,device:{id:'device1',name:'Test device',is_active:true}})});
 const a=await provider.queue();const b=await provider.queue();assert.equal(a.currentlyPlaying.id,id);assert.deepEqual(a.items.map(x=>x.id),b.items.map(x=>x.id));assert.notEqual(a.items[0].id,a.items[1].id);
 const playback=await provider.playback();assert.equal(playback.isPlaying,true);assert.equal(playback.progressMs,42000);assert.equal(playback.device.id,'device1');
});

test('uncertain POST is never retried and same logical API key remains blocked',async t=>{
 let writes=0;const provider=createSpotifyProvider({auth,fetchImpl:async(url,options)=>{if(options.method==='GET')return json(track);writes++;throw new TypeError('lost acknowledgement');}});
 const app=createApp({provider});await new Promise(resolve=>app.listen(0,'127.0.0.1',resolve));t.after(()=>new Promise(resolve=>app.close(resolve)));const base='http://127.0.0.1:'+app.address().port;
 const post=()=>fetch(base+'/api/queue',{method:'POST',headers:{'Content-Type':'application/json','Idempotency-Key':'logical-live-request'},body:JSON.stringify({trackId:id})});
 assert.equal((await post()).status,502);const retry=await post();assert.equal(retry.status,502);assert.equal((await retry.json()).error.deliveryUnknown,true);assert.equal(writes,1);
});

test('Spotify 429 is reported without retry and forbidden playback routes stay absent',async()=>{
 let count=0;const provider=createSpotifyProvider({auth,fetchImpl:async()=>{count++;return new Response(JSON.stringify({error:{reason:'QUOTA_EXCEEDED'}}),{status:429,headers:{'Retry-After':'30'}});}});
 await assert.rejects(provider.search('song'),e=>e.code==='SPOTIFY_RATE_LIMITED'&&e.retryAfterSeconds===30&&e.reason==='QUOTA_EXCEEDED');assert.equal(count,1);assert.equal(provider.play,undefined);assert.equal(provider.skip,undefined);assert.equal(provider.pause,undefined);
});

test('album metadata follows search, playlist, queue, playback and cached append without extra Spotify reads', async () => {
  const calls = [];
  const withAlbum = { ...track, album: { ...track.album, name: 'Fixture album' } };
  const playlistId = 'P'.repeat(22);
  const provider = createSpotifyProvider({ auth, fetchImpl: async (url, options) => {
    const path = new URL(url).pathname;
    calls.push([options.method, path]);
    if (options.method === 'GET' && path === '/v1/search') return json({ tracks: { items: [withAlbum] } });
    if (options.method === 'GET' && path === '/v1/playlists/' + playlistId + '/items') return json({ items: [{ item: withAlbum }], next: null });
    if (options.method === 'GET' && path === '/v1/me/player/queue') return json({ currently_playing: withAlbum, queue: [withAlbum] });
    if (options.method === 'GET' && path === '/v1/me/player') return json({ item: withAlbum, is_playing: true, progress_ms: 2000 });
    if (options.method === 'POST' && path === '/v1/me/player/queue') return new Response(null, { status: 204 });
    throw new Error('Unexpected metadata or playback command: ' + options.method + ' ' + path);
  } });
  assert.equal((await provider.search('fixture'))[0].album, 'Fixture album');
  assert.equal((await provider.playlistTracks(playlistId)).items[0].album, 'Fixture album');
  const queued = await provider.queue();
  assert.equal(queued.currentlyPlaying.album, 'Fixture album');
  assert.equal(queued.items[0].track.album, 'Fixture album');
  assert.equal((await provider.playback()).currentlyPlaying.album, 'Fixture album');
  assert.equal((await provider.track(id)).album, 'Fixture album');
  assert.equal((await provider.add(id)).track.album, 'Fixture album');
  assert.deepEqual(calls, [
    ['GET', '/v1/search'], ['GET', '/v1/playlists/' + playlistId + '/items'],
    ['GET', '/v1/me/player/queue'], ['GET', '/v1/me/player'], ['POST', '/v1/me/player/queue']
  ]);
});

test('missing or non-text album metadata stays optional and does not discard otherwise available songs', async () => {
  const invalidNames = [undefined, null, '', '   ', 123, [], 'x'.repeat(1001)];
  const tracks = invalidNames.map((name, index) => ({ ...track, id: String(index).repeat(22), album: { name } }));
  tracks.push({ ...track, id: 'Z'.repeat(22), album: { name: '  Original album name  ' } });
  let requests = 0;
  const provider = createSpotifyProvider({ auth, fetchImpl: async (url, options) => {
    requests++;
    assert.equal(options.method, 'GET');
    assert.equal(new URL(url).pathname, '/v1/search');
    return json({ tracks: { items: tracks } });
  } });
  const results = await provider.search('fixture');
  assert.equal(results.length, tracks.length);
  assert.ok(results.slice(0, invalidNames.length).every(item => !Object.hasOwn(item, 'album')));
  assert.equal(results.at(-1).album, '  Original album name  ');
  assert.equal(requests, 1);
});

test('synthetic demo albums remain available consistently in browse, lookup and queue acknowledgments', async () => {
  const { createDemoProvider } = await import('../src/providers.js');
  const provider = createDemoProvider();
  const results = await provider.search('');
  assert.equal(new Set(results.map(item => item.album)).size, 2);
  assert.ok(results.every(item => typeof item.album === 'string' && item.album.includes('Demo')));
  const selected = results[0];
  assert.equal((await provider.track(selected.id)).album, selected.album);
  assert.equal((await provider.playlistTracks('demo-playlist-1')).items[0].album, selected.album);
  assert.equal((await provider.add(selected.id)).track.album, selected.album);
  assert.equal((await provider.queue()).items[0].track.album, selected.album);
});
