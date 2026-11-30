import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { mkdtempSync, readFileSync, unlinkSync, rmdirSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import { createWindowsGuard } from '../src/windows-guard.js';

function fixture(t, handle) {
  const directory = mkdtempSync(join(tmpdir(), 'event-q-guard-test-'));
  const configFile = join(directory, 'guard.json');
  const messages = [];
  let child;
  const spawns = [];
  const guard = createWindowsGuard({ configFile, platform: 'win32', existsImpl: () => true,
    spawnImpl(executable, args, options) {
      spawns.push({ executable, args, options });
      child = new EventEmitter(); child.stdout = new PassThrough(); child.stderr = new PassThrough();
      child.stdin = new Writable({ write(chunk, encoding, callback) {
        const message = JSON.parse(chunk.toString()); messages.push(message);
        queueMicrotask(() => child.stdout.write(JSON.stringify(handle(message)) + '\n')); callback();
      } });
      queueMicrotask(() => child.stdout.write('{"type":"ready","protocol":1}\n'));
      return child;
    } });
  t.after(() => { guard.close(); try { unlinkSync(configFile); } catch {} rmdirSync(directory); });
  return { guard, messages, spawns, configFile, get child() { return child; } };
}

test('native IPC contains only fixed actions and no password or pairing credential', async t => {
  const f = fixture(t, message => ({ id: message.id, ok: true, value: { locked: message.action === 'lock', protectedWindows: message.action === 'lock' ? 2 : 0, available: true } }));
  const status = await f.guard.setLocked(true);
  assert.equal(status.locked, true); assert.equal(status.protectedWindows, 2);
  await f.guard.setLocked(false);
  assert.deepEqual(f.messages.map(message => message.action), ['lock', 'unlock']);
  const config = JSON.parse(readFileSync(f.configFile, 'utf8'));
  assert.equal(JSON.stringify(f.messages).includes(config.secret), false);
  assert.equal(JSON.stringify(f.spawns).includes(config.secret), false);
  assert.equal(f.spawns[0].options.windowsHide, true);
  assert.equal(f.spawns[0].args[0], '--config');
});

test('bad native state fails instead of confirming a lock', async t => {
  const f = fixture(t, message => ({ id: message.id, ok: true, value: { locked: 'yes', protectedWindows: 1 } }));
  await assert.rejects(f.guard.setLocked(true), { code: 'WINDOW_GUARD_PROTOCOL' });
  assert.equal(f.guard.status().connected, false);
});

test('disconnect loses confirmation and does not automatically issue unlock', async t => {
  const f = fixture(t, message => ({ id: message.id, ok: true, value: { locked: true, protectedWindows: 1 } }));
  await f.guard.setLocked(true);
  f.child.emit('exit', 1);
  assert.equal(f.guard.status().connected, false);
  assert.equal(f.guard.status().locked, true);
  assert.deepEqual(f.messages.map(message => message.action), ['lock']);
});

test('partial native protection and stream errors remain unconfirmed', async t => {
  const f = fixture(t, message => ({ id: message.id, ok: true, value: { locked: true, protectedWindows: 2, failures: 1, armed: true } }));
  await assert.rejects(f.guard.setLocked(true), { code: 'WINDOW_GUARD_INCOMPLETE' });
  assert.equal(f.guard.status().error, 'WINDOW_GUARD_INCOMPLETE');
  f.child.stdin.emit('error', new Error('EPIPE'));
  assert.equal(f.guard.status().connected, false);
});
