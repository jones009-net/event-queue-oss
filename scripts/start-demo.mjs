import { createPlaylistLibrary } from '../services/api/src/playlist-library.js';
import { createPlayedHistory } from '../services/api/src/played-history.js';
import { createQueuePolicy } from '../services/api/src/queue-policy.js';
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { createLocalRuntime } from '../services/api/src/local-runtime.js';

const root = fileURLToPath(new URL('../', import.meta.url));
const webBuild = fileURLToPath(new URL('../apps/client/build/web/', import.meta.url));
const webDirectory = existsSync(fileURLToPath(new URL('../apps/client/build/web/index.html', import.meta.url))) ? webBuild : undefined;
const executable = fileURLToPath(new URL('../apps/client/build/windows/x64/runner/Release/event_queue_client.exe', import.meta.url));
let ownedServer;
let app;
let stopRequested = false;

async function main() {
  if (process.platform !== 'win32') throw new Error('Diese Demo benötigt Windows.');
  if (!existsSync(executable)) {
    throw new Error('Windows-Build fehlt. Zuerst im Projektordner "npm run build:windows" ausführen.');
  }
  let existing;
  try {
    const response = await fetch('http://127.0.0.1:8787/health', { signal: AbortSignal.timeout(2000) });
    if (!response.ok) throw new Error('Der Dienst auf Port 8787 antwortet nicht mit einer gültigen Demo.');
    existing = await response.json();
  } catch (error) {
    if (error.cause?.code !== 'ECONNREFUSED') throw error;
  }
  if (existing) {
    if (existing.status !== 'ok' || !['demo', 'spotify'].includes(existing.mode)) {
      throw new Error('Port 8787 gehört keiner Event-Q-Demo. Der Dienst wird nicht verändert.');
    }
    console.log('Vorhandene lokale Event-Q-API wird verwendet.');
  } else {
    ownedServer = createLocalRuntime({ port: 8787, webDirectory, queuePolicy: createQueuePolicy(), playlistLibrary: createPlaylistLibrary({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }), playedHistory: createPlayedHistory({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }) });
    await new Promise((resolve, reject) => {
      ownedServer.once('error', reject);
      ownedServer.listen(8787, '127.0.0.1', resolve);
    });
    console.log('Event-Q-API gestartet: http://127.0.0.1:8787 (nur lokal).');
  }
  console.log('Event-Q wird geöffnet. Spotify wird nur über die Warteschlange gesteuert.');
  app = spawn(executable, [], { cwd: root, stdio: 'ignore', windowsHide: false });
  await new Promise((resolve, reject) => {
    app.once('error', reject);
    app.once('exit', (code, signal) => {
      if (code === 0 || signal) resolve();
      else reject(new Error('Die Windows-App wurde mit Code ' + code + ' beendet.'));
    });
  });
}

function stop() {
  stopRequested = true;
  app?.kill();
  if (ownedServer?.listening) ownedServer.close();
}
process.once('SIGINT', stop);
process.once('SIGTERM', stop);
try {
  await main();
  if (ownedServer?.listening && webDirectory && !stopRequested) {
    console.log('Windows-App geschlossen. Die gemeinsame Web-API bleibt auf http://127.0.0.1:8787 aktiv. Strg+C beendet sie.');
    await new Promise(resolve => ownedServer.once('close', resolve));
  }
} catch (error) {
  console.error('Event-Q konnte nicht gestartet werden: ' + error.message);
  process.exitCode = 1;
} finally {
  if (ownedServer?.listening) await new Promise(resolve => ownedServer.close(resolve));
}
