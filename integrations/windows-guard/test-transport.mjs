// Integration test for the fake backend only. Never selects the live pipe namespace.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtemp, writeFile, unlink, rmdir } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomBytes, randomUUID } from 'node:crypto';
import { createInterface } from 'node:readline';
import { fileURLToPath } from 'node:url';

if (process.platform !== 'win32') throw new Error('Windows transport test requires Windows.');
const directory = await mkdtemp(join(tmpdir(), 'EventQGuardTest-'));
const config = join(directory, 'guard.test.json');
await writeFile(config, JSON.stringify({ pipeName: 'EventQ-Guard-' + randomUUID(), secret: randomBytes(32).toString('base64url') }));
const executable = fileURLToPath(new URL('./build/EventQ.WindowGuard.exe', import.meta.url));
const owned = [];
function start() {
  const child = spawn(executable, ['--config', config, '--dry-run'], { windowsHide: true, stdio: ['pipe', 'pipe', 'pipe'] });
  owned.push(child);
  child.stdin.on('error', () => {});
  const lines = [], waiting = [];
  const reader = createInterface({ input: child.stdout });
  reader.on('line', line => waiting.length ? waiting.shift()(JSON.parse(line)) : lines.push(JSON.parse(line)));
  const next = () => lines.length ? Promise.resolve(lines.shift()) : new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Guard test response timeout')), 8000);
    waiting.push(value => { clearTimeout(timer); resolve(value); });
  });
  return { child, next, async command(action) {
    child.stdin.write(JSON.stringify({ id: randomUUID(), action }) + '\n');
    return next();
  } };
}
try {
  const first = start();
  assert.equal((await first.next()).type, 'ready');
  const initial = await first.command('status');
  assert.equal(initial.value.locked, false);
  assert.equal(initial.value.armed, false);
  assert.equal((await first.command('lock')).value.locked, true);
  first.child.stdin.end();
  // EOF delivery and the UI-thread disconnect action are asynchronous.
  await new Promise(resolve => setTimeout(resolve, 250));
  assert.equal(first.child.exitCode, null, 'Armed fake broker must survive its parent input closing.');
  const recovered = start();
  assert.equal((await recovered.next()).type, 'ready');
  assert.equal((await recovered.command('status')).value.locked, true);
  assert.equal((await recovered.command('shutdown')).error.code, 'GUARD_LOCKED');
  assert.equal((await recovered.command('unlock')).value.locked, false);
  assert.equal((await recovered.command('shutdown')).value.armed, false);
  recovered.child.stdin.end();
  await new Promise(resolve => setTimeout(resolve, 250));
  assert.equal(first.child.exitCode, 0);
  assert.equal(recovered.child.exitCode, 0);
  console.log(JSON.stringify({ passed: true, nativeWindowsTouched: false, tested: 'fake lock, EOF fail-closed, authenticated reconnect, unlock, shutdown' }));
} finally {
  // Only test children started above, all with the explicit isolated --dry-run backend.
  for (const child of owned) if (child.exitCode === null) child.kill();
  await unlink(config).catch(() => {});
  await rmdir(directory).catch(() => {});
}
