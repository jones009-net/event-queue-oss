import { createPlaylistLibrary } from '../services/api/src/playlist-library.js';
import { createPlayedHistory } from '../services/api/src/played-history.js';
import { createQueuePolicy } from '../services/api/src/queue-policy.js';
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createLocalRuntime } from '../services/api/src/local-runtime.js';

const webDirectory = fileURLToPath(new URL('../apps/client/build/web/', import.meta.url));
const port = Number(process.env.PORT ?? 8787);
let ownedServer;

async function main() {
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('PORT muss zwischen 1 und 65535 liegen.');
  if (!existsSync(resolve(webDirectory, 'index.html'))) {
    throw new Error('Web-Build fehlt. Zuerst im Projektordner "npm run build:web" ausführen.');
  }
  const origin = `http://127.0.0.1:${port}`;
  let existing;
  try {
    const response = await fetch(`${origin}/health`, { signal: AbortSignal.timeout(2000) });
    if (!response.ok) throw new Error(`Der Dienst auf Port ${port} ist keine passende Event-Q-Demo.`);
    existing = await response.json();
  } catch (error) {
    if (error.cause?.code !== 'ECONNREFUSED') throw error;
  }
  if (existing) {
    if (existing.status !== 'ok' || !['demo', 'spotify'].includes(existing.mode) || existing.web !== true) {
      throw new Error(`Auf Port ${port} läuft bereits ein Dienst ohne Web-App. Er wird nicht verändert. Die alte Demo zuerst regulär beenden oder einen freien PORT wählen.`);
    }
    console.log('Vorhandene Event-Q-Web-Demo wird verwendet.');
  } else {
    ownedServer = createLocalRuntime({ port, webDirectory, queuePolicy: createQueuePolicy(), playlistLibrary: createPlaylistLibrary({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }), playedHistory: createPlayedHistory({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }) });
    await new Promise((resolve, reject) => {
      ownedServer.once('error', reject);
      ownedServer.listen(port, '127.0.0.1', resolve);
    });
    console.log('Event-Q Web gestartet (nur auf diesem Rechner).');
    console.log('Dieses Fenster offen lassen; Strg+C beendet nur diesen Demo-Dienst.');
  }
  console.log(`Im Browser öffnen: ${origin}`);
  console.log('Spotify-Einrichtung: /organizer. Geschützten Tablet-Zugang lokal unter /network einrichten.');
  if (process.argv.includes('--open') && process.platform === 'win32') {
    await new Promise((resolve, reject) => {
      const browser = spawn('rundll32.exe', ['url.dll,FileProtocolHandler', origin], { detached: true, stdio: 'ignore', windowsHide: true });
      browser.once('error', reject);
      browser.once('spawn', () => { browser.unref(); resolve(); });
    });
  }
}

function stop() {
  if (ownedServer?.listening) ownedServer.close();
}
process.once('SIGINT', stop);
process.once('SIGTERM', stop);
try {
  await main();
} catch (error) {
  console.error('Event-Q Web konnte nicht gestartet werden: ' + error.message);
  process.exitCode = 1;
  stop();
}
