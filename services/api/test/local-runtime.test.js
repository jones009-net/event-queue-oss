import test from 'node:test';
import assert from 'node:assert/strict';
import { createSpotifyConnection } from '../src/spotify-connection.js';

test('fresh portable desktop can show setup while keeping Spotify mode and denying unauthenticated writes', async () => {
  const connection = createSpotifyConnection({ mode: 'spotify', allowUnconfigured: true, clientId: '' });
  assert.equal(connection.provider.mode, 'spotify');
  assert.equal(connection.status({ headers: {} }).configured, false);
  assert.equal(connection.status({ headers: {} }).connected, false);
  await assert.rejects(connection.provider.add('A'.repeat(22)), error => error.status === 401);
  assert.throws(() => createSpotifyConnection({ mode: 'spotify', clientId: '' }), /not configured/);
});
