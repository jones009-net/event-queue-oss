import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpotifyAuth, SPOTIFY_SCOPES } from '../src/spotify-auth.js';

function response() {
  const headers = new Map();
  return { headers, setHeader(k,v){headers.set(k,v);}, getHeader(k){return headers.get(k);}, writeHead(status,h){this.status=status;for(const [k,v] of Object.entries(h??{}))headers.set(k,v);}, end(){this.ended=true;} };
}
const cookieHeader = res => res.headers.get('Set-Cookie').map(c=>c.split(';')[0]).join('; ');
const tokens = (extra={}) => new Response(JSON.stringify({access_token:'test-access',refresh_token:'test-refresh',token_type:'Bearer',expires_in:3600,scope:SPOTIFY_SCOPES.join(' '),...extra}),{status:200});
const clientId='1'.repeat(32);
async function connect(auth) {
  const begin=response(); auth.start({headers:{}},begin);
  const state=new URL(begin.headers.get('Location')).searchParams.get('state');
  const done=response(); await auth.callback({headers:{cookie:cookieHeader(begin)}},done,new URL('http://127.0.0.1:8787/auth/spotify/callback?state='+state+'&code=test-code'));
  return done;
}

test('PKCE binds callback to cookie, exchanges only server-side and returns no token',async()=>{
  const calls=[]; const auth=createSpotifyAuth({clientId,fetchImpl:async(url,options)=>{calls.push({url,options});return tokens();}});
  const begin=response(); auth.start({headers:{}},begin);
  const login=new URL(begin.headers.get('Location'));
  assert.equal(login.origin,'https://accounts.spotify.com');assert.equal(login.searchParams.get('code_challenge_method'),'S256');assert.equal(login.searchParams.get('scope'),SPOTIFY_SCOPES.join(' '));
  const callback=new URL('http://127.0.0.1:8787/auth/spotify/callback?state='+login.searchParams.get('state')+'&code=test-code');
  await assert.rejects(auth.callback({headers:{}},response(),callback),{code:'SPOTIFY_AUTH_STATE'});assert.equal(calls.length,0);
  const done=response();await auth.callback({headers:{cookie:cookieHeader(begin)}},done,callback);
  assert.equal(done.status,303);assert.equal(done.headers.get('Location'),'/?spotify=connected');assert.equal(await auth.getAccessToken(),'test-access');
  assert.equal(calls[0].url,'https://accounts.spotify.com/api/token');assert.equal(calls[0].options.body.get('grant_type'),'authorization_code');assert.ok(calls[0].options.body.get('code_verifier'));assert.equal(calls[0].options.body.has('client_secret'),false);
  assert.doesNotMatch(JSON.stringify(auth.status())+JSON.stringify([...done.headers]),/test-access|test-refresh|test-code/);
  assert.throws(()=>auth.requireOwner({headers:{}}),{code:'ORGANIZER_REQUIRED'});assert.equal(auth.requireOwner({headers:{cookie:cookieHeader(done)}}),true);
  await assert.rejects(auth.callback({headers:{cookie:cookieHeader(begin)}},response(),callback),{code:'SPOTIFY_AUTH_STATE'});
});

test('expired and denied authorization cannot connect',async()=>{
  let now=0;let calls=0;const auth=createSpotifyAuth({clientId,now:()=>now,fetchImpl:async()=>{calls++;return tokens();}});
  const start=response();auth.start({headers:{}},start);const state=new URL(start.headers.get('Location')).searchParams.get('state');
  now=600001;await assert.rejects(auth.callback({headers:{cookie:cookieHeader(start)}},response(),new URL('http://127.0.0.1:8787/auth/spotify/callback?state='+state+'&code=test')),{code:'SPOTIFY_AUTH_STATE'});assert.equal(calls,0);
  const denied=response();auth.start({headers:{}},denied);const s2=new URL(denied.headers.get('Location')).searchParams.get('state');
  await assert.rejects(auth.callback({headers:{cookie:cookieHeader(denied)}},response(),new URL('http://127.0.0.1:8787/auth/spotify/callback?state='+s2+'&error=access_denied')),{code:'SPOTIFY_AUTH_DENIED'});assert.equal(auth.status().connected,false);
});

test('refresh is single-flight and disconnect cannot revive in-flight tokens',async()=>{
  let now=0;let count=0;let resolveRefresh;
  const auth=createSpotifyAuth({clientId,now:()=>now,fetchImpl:async()=>{count++;if(count===1)return tokens({expires_in:2});return new Promise(resolve=>{resolveRefresh=resolve;});}});
  await connect(auth);now=1500;const one=auth.getAccessToken();const two=auth.getAccessToken();await new Promise(resolve=>setImmediate(resolve));assert.equal(count,2);
  auth.disconnect();resolveRefresh(tokens());await assert.rejects(one,{code:'SPOTIFY_AUTH_REQUIRED'});await assert.rejects(two,{code:'SPOTIFY_AUTH_REQUIRED'});assert.equal(auth.status().connected,false);
});
