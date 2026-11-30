import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const defaultFile = fileURLToPath(new URL('../../../.local/queue-settings.json', import.meta.url));

/** Only a public preference is persisted. Request history stays in server memory. */
export function createQueuePolicy({ file = defaultFile } = {}) {
  let preventConsecutiveDuplicates = true;
  if (file != null) {
    try {
      const saved = JSON.parse(readFileSync(file, 'utf8').replace(/^\uFEFF/, ''));
      if (!saved || Array.isArray(saved) || Object.keys(saved).length !== 1 ||
          typeof saved.preventConsecutiveDuplicates !== 'boolean') throw new Error('Invalid setting');
      preventConsecutiveDuplicates = saved.preventConsecutiveDuplicates;
    } catch (cause) {
      if (cause.code !== 'ENOENT') throw new Error('Die lokale Warteschlangeneinstellung ist ungültig.');
    }
  }
  const status = () => ({ preventConsecutiveDuplicates });
  return Object.freeze({
    status,
    set(value) {
      if (typeof value !== 'boolean') throw new TypeError('Duplicate protection must be boolean.');
      if (file != null) {
        mkdirSync(dirname(file), { recursive: true });
        writeFileSync(file, JSON.stringify({ preventConsecutiveDuplicates: value }) + '\n', { mode: 0o600 });
      }
      preventConsecutiveDuplicates = value;
      return status();
    }
  });
}
