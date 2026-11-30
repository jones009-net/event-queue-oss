import { spawn } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const executablePath = fileURLToPath(new URL('../../../integrations/windows-guard/build/EventQ.WindowGuard.exe', import.meta.url));
const defaultConfig = fileURLToPath(new URL('../../../.local/window-guard.json', import.meta.url));
const fail = code => Object.assign(new Error('Der lokale Spotify-Fensterschutz konnte nicht bestätigt werden. Bitte Event-Q auf dem Abspielgerät prüfen.'), { status: 503, code });

/** Private child IPC only. No HTTP caller can select a process or Windows command. */
export function createWindowsGuard({ executable = executablePath, configFile = defaultConfig, spawnImpl = spawn,
  existsImpl = existsSync, platform = process.platform, timeoutMs = 7000, onDisconnect } = {}) {
  let child;
  let starting;
  let ready = false;
  let closed = false;
  let buffer = '';
  let state = { locked: false, protectedWindows: 0 };
  let lastError;
  const requests = new Map();
  const available = () => platform === 'win32' && existsImpl(executable);
  const status = () => ({ available: available(), connected: Boolean(child && ready), ...state,
    ...(lastError ? { error: lastError } : {}) });
  function lost(instance, code = 'WINDOW_GUARD_DISCONNECTED') {
    if (child !== instance) return;
    ready = false; child = undefined; lastError = code;
    for (const pending of requests.values()) { clearTimeout(pending.timer); pending.reject(fail(code)); }
    requests.clear();
    try { instance.stdin.end(); } catch { /* Broker locks itself after pipe loss. */ }
    if (!closed) onDisconnect?.();
  }
  function configuration() {
    let config;
    try { config = JSON.parse(readFileSync(configFile, 'utf8').replace(/^\uFEFF/, '')); }
    catch (error) {
      if (error.code !== 'ENOENT') throw fail('WINDOW_GUARD_CONFIG_INVALID');
      config = { pipeName: 'EventQ-Guard-' + randomUUID(), secret: randomBytes(32).toString('base64url') };
      mkdirSync(dirname(configFile), { recursive: true });
      writeFileSync(configFile, JSON.stringify(config) + '\n', { mode: 0o600, flag: 'wx' });
    }
    if (!/^EventQ-Guard-[a-f0-9-]{36}$/.test(config?.pipeName ?? '') || !/^[A-Za-z0-9_-]{43,128}$/.test(config?.secret ?? '')) throw fail('WINDOW_GUARD_CONFIG_INVALID');
  }
  async function ensure() {
    if (closed || !available()) throw fail('WINDOW_GUARD_UNAVAILABLE');
    if (ready && child) return;
    if (starting) return starting;
    configuration();
    starting = new Promise((resolve, reject) => {
      let instance;
      try { instance = spawnImpl(executable, ['--config', configFile], { windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] }); }
      catch { reject(fail('WINDOW_GUARD_UNAVAILABLE')); return; }
      child = instance; buffer = '';
      const timer = setTimeout(() => { lost(instance); reject(fail('WINDOW_GUARD_TIMEOUT')); }, timeoutMs);
      timer.unref();
      const rejectStart = () => { clearTimeout(timer); reject(fail('WINDOW_GUARD_DISCONNECTED')); };
      instance.stdin.on('error', () => { rejectStart(); lost(instance); });
      instance.stdout.on('error', () => { rejectStart(); lost(instance); });
      instance.stderr?.on('data', () => {}); // Never forward native diagnostics or credentials.
      instance.on('error', () => { rejectStart(); lost(instance); });
      instance.on('exit', () => { rejectStart(); lost(instance); });
      instance.stdout.setEncoding('utf8');
      instance.stdout.on('data', chunk => {
        if (child !== instance) return;
        buffer += chunk;
        if (buffer.length > 65536) { rejectStart(); lost(instance, 'WINDOW_GUARD_PROTOCOL'); return; }
        let end;
        while ((end = buffer.indexOf('\n')) >= 0) {
          const line = buffer.slice(0, end).trim(); buffer = buffer.slice(end + 1);
          let message;
          try { if (!line || line.length > 4096) throw new Error(); message = JSON.parse(line); }
          catch { rejectStart(); lost(instance, 'WINDOW_GUARD_PROTOCOL'); return; }
          if (!ready && message.type === 'ready' && message.protocol === 1) {
            ready = true; lastError = undefined; clearTimeout(timer); resolve(); continue;
          }
          const pending = requests.get(message.id);
          if (!ready || !pending || typeof message.ok !== 'boolean') { rejectStart(); lost(instance, 'WINDOW_GUARD_PROTOCOL'); return; }
          requests.delete(message.id); clearTimeout(pending.timer);
          if (!message.ok) { lastError = 'WINDOW_GUARD_REJECTED'; pending.reject(fail(lastError)); continue; }
          const value = message.value;
          if (!value || typeof value.locked !== 'boolean' || !Number.isInteger(value.protectedWindows) || value.protectedWindows < 0 || value.protectedWindows > 10000 ||
              value.failures !== undefined && (!Number.isInteger(value.failures) || value.failures < 0 || value.failures > 10000) ||
              value.armed !== undefined && typeof value.armed !== 'boolean') {
            pending.reject(fail('WINDOW_GUARD_PROTOCOL')); lost(instance, 'WINDOW_GUARD_PROTOCOL'); return;
          }
          state = { locked: value.locked, protectedWindows: value.protectedWindows,
            ...(value.armed !== undefined ? { armed: value.armed } : {}) };
          lastError = value.error || Number.isInteger(value.failures) && value.failures > 0 ? 'WINDOW_GUARD_INCOMPLETE' : undefined;
          pending.resolve(status());
        }
      });
    }).finally(() => { starting = undefined; });
    return starting;
  }
  async function command(action) {
    if (!['lock', 'unlock', 'status'].includes(action)) throw fail('WINDOW_GUARD_COMMAND');
    await ensure();
    if (requests.size >= 8) throw fail('WINDOW_GUARD_BUSY');
    const instance = child;
    return new Promise((resolve, reject) => {
      const id = randomUUID();
      const timer = setTimeout(() => { requests.delete(id); reject(fail('WINDOW_GUARD_TIMEOUT')); lost(instance); }, timeoutMs);
      timer.unref(); requests.set(id, { resolve, reject, timer });
      instance.stdin.write(JSON.stringify({ id, action }) + '\n', error => { if (error) lost(instance); });
    });
  }
  return {
    status,
    read: () => command('status'),
    async setLocked(locked) {
      const result = await command(locked ? 'lock' : 'unlock');
      if (result.locked !== locked || result.error) throw fail('WINDOW_GUARD_INCOMPLETE');
      return result;
    },
    close() { closed = true; if (child) lost(child); }
  };
}
