import test from 'node:test';
import http from 'node:http';
import assert from 'node:assert/strict';
import { createApp } from '../src/app.js';

test('organizer mutations need same-origin marker and owner cookie',async t=>{
 let changed=0;
 const spotify={generation:1,provider:{mode:'spotify',search:async()=>[],queue:async()=>({currentlyPlaying:null,items:[]})},status:()=>({mode:'spotify',configured:true,connected:false,owner:false}),auth:{requireOwner(){throw Object.assign(new Error('Owner required'),{status:401,code:'ORGANIZER_REQUIRED'});}},configure(){changed++;},disconnect(){throw Object.assign(new Error('Owner required'),{status:401,code:'ORGANIZER_REQUIRED'});}};
 const app=createApp({spotify});await new Promise(resolve=>app.listen(0,'127.0.0.1',resolve));t.after(()=>new Promise(resolve=>app.close(resolve)));const base='http://127.0.0.1:'+app.address().port;
 assert.equal((await fetch(base+'/health').then(r=>r.json())).mode,'spotify');
 assert.equal((await fetch(base+'/organizer')).status,200);
 const post=(path,headers={})=>fetch(base+path,{method:'POST',headers:{'Content-Type':'application/json',...headers},body:'{}'});
 assert.equal((await post('/api/spotify/config')).status,403);
 assert.equal((await post('/api/spotify/config',{Origin:'https://evil.example','X-Event-Q-Organizer':'1'})).status,403);
 assert.equal((await post('/api/spotify/disconnect',{Origin:base,'X-Event-Q-Organizer':'1'})).status,401);
 assert.equal((await fetch(base+'/api/spotify/devices')).status,401);
 for(const path of ['/api/player/play','/api/player/pause','/api/player/next','/api/player/previous','/api/player/seek'])assert.equal((await post(path)).status,404);
 assert.equal(changed,0);
});

test('queue request cannot cross a connection change while its body arrives', async t => {
  let writes = 0;
  const provider = {
    mode: 'spotify',
    async add() { writes++; throw new Error('A stale provider must not be used'); }
  };
  let captured;
  const capture = new Promise(resolve => { captured = resolve; });
  const spotify = {
    generation: 1,
    get provider() { captured(); return provider; }
  };
  const app = createApp({ spotify });
  await new Promise(resolve => app.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => app.close(resolve)));
  const body = JSON.stringify({ trackId: 'A'.repeat(22) });
  let outgoing;
  const response = new Promise((resolve, reject) => {
    outgoing = http.request({
      hostname: '127.0.0.1', port: app.address().port, path: '/api/queue', method: 'POST',
      headers: { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body),
        'Idempotency-Key': 'connection-change-request' }
    }, incoming => {
      const chunks = [];
      incoming.on('data', chunk => chunks.push(chunk));
      incoming.on('end', () => resolve({ status: incoming.statusCode, body: JSON.parse(Buffer.concat(chunks)) }));
    });
    outgoing.on('error', reject);
    outgoing.write(body.slice(0, 10));
  });
  await capture;
  spotify.generation++;
  outgoing.end(body.slice(10));
  const result = await response;
  assert.equal(result.status, 409);
  assert.equal(result.body.error.code, 'CONNECTION_CHANGED');
  assert.equal(writes, 0);
});
