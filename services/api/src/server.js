import { createPlaylistLibrary } from './playlist-library.js';
import { createPlayedHistory } from './played-history.js';
import { createQueuePolicy } from './queue-policy.js';
import { existsSync } from 'node:fs';
import { resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createLocalRuntime } from './local-runtime.js';

const mode = process.env.PROVIDER_MODE;
if (mode && !['demo', 'spotify'].includes(mode)) throw new Error('PROVIDER_MODE must be demo or spotify.');
const port = Number(process.env.PORT ?? 8787);
if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid PORT.');
const defaultWeb = fileURLToPath(new URL('../../../apps/client/build/web/', import.meta.url));
const webDirectory = process.env.WEB_DIRECTORY === 'none' ? undefined :
  process.env.WEB_DIRECTORY ? resolve(process.env.WEB_DIRECTORY) :
  existsSync(resolve(defaultWeb, 'index.html')) ? defaultWeb : undefined;
const app = createLocalRuntime({ port, mode, webDirectory, playlistLibrary: createPlaylistLibrary({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }), queuePolicy: createQueuePolicy({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }), playedHistory: createPlayedHistory({ file: process.env.EVENT_Q_TEST_SESSION === '1' ? null : undefined }) });
app.listen(port, '127.0.0.1', () => {
  console.log(`Event-Q API: http://127.0.0.1:${port} (local only)`);
  if (webDirectory) console.log(`Event-Q web app: http://127.0.0.1:${port}`);
});
