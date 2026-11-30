import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve, relative, isAbsolute } from 'node:path';
import { createLanControl } from '../src/lan-control.js';

const network = { address: '192.168.50.10', prefixLength: 24, name: 'Private WLAN' };
const configPath = root => join(root, '.local', 'lan', 'gateway.json');
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}
async function fixture(t, options = {}) {
  const temporary = resolve(tmpdir());
  const root = await mkdtemp(join(temporary, 'eventq-lan-control-'));
  const candidates = [];
  const prepared = [];
  const loaded = [];
  let available = [network];
  let addressIsPresent = true;
  const control = createLanControl({ root, backendPort: 9876, webDirectory: 'test-web-build', monitorMs: 0,
    networks: async () => available,
    addressPresent: () => addressIsPresent,
    prepareTls: async address => { prepared.push(address); },
    loadTls: async address => { loaded.push(address); return { pfx: Buffer.from('PUBLIC-TEST-PFX'), passphrase: 'PRIVATE-TEST-PASSPHRASE' }; },
    gatewayFactory: settings => {
      const calls = { settings, starts: 0, stops: 0, revokes: 0, tickets: 0, active: false };
      candidates.push(calls);
      return {
        async start() { calls.starts++; calls.active = true; },
        async stop() { calls.stops++; calls.active = false; },
        revokeAll() { calls.revokes++; },
        createPairingTicket() { calls.tickets++; return { ticket: 'PUBLIC-TEST-TICKET', joinUrl: 'https://192.168.50.10:8788/join#ticket=PUBLIC-TEST-TICKET', expiresAt: 300000 }; },
        status() { return { active: calls.active, clients: 2, pendingTickets: 3, passphrase: 'PRIVATE-TEST-PASSPHRASE' }; }
      };
    }, ...options });
  t.after(async () => {
    await control.close();
    // The only recursively removed path is the verified generated child of tmpdir.
    const child = relative(temporary, root);
    assert.equal(isAbsolute(child) || child.startsWith('..') || !child.startsWith('eventq-lan-control-'), false);
    await rm(root, { recursive: true, force: true });
  });
  return { root, control, candidates, prepared, loaded,
    setNetworks: value => { available = value; },
    setAddressPresent: value => { addressIsPresent = value; },
    async persist(value) { await mkdir(join(root, '.local', 'lan'), { recursive: true }); await writeFile(configPath(root), typeof value === 'string' ? value : JSON.stringify(value)); }
  };
}
async function waitFor(predicate, milliseconds = 1000) {
  const deadline = Date.now() + milliseconds;
  while (!predicate()) {
    if (Date.now() >= deadline) assert.fail('Expected the LAN monitor to stop the gateway.');
    await new Promise(resolve => setTimeout(resolve, 5));
  }
}

test('disabled first run has no TLS provisioning, network listener or implicit pairing', async t => {
  const { control, candidates, prepared } = await fixture(t);
  await control.startConfigured();
  const status = await control.status();
  assert.equal(status.enabled, false);
  assert.equal(status.active, false);
  assert.equal(candidates.length, 0);
  assert.deepEqual(prepared, []);
  await assert.rejects(control.pair(), cause => cause.status === 409);
});

test('enable persists only selected network settings and exposes no gateway credentials or tickets in status', async t => {
  const { root, control, candidates, prepared, loaded } = await fixture(t);
  const state = await control.enable(network.address);
  assert.equal(state.active, true);
  assert.equal(state.enabled, true);
  assert.deepEqual(prepared, [network.address]);
  assert.deepEqual(loaded, [network.address]);
  assert.equal(candidates[0].settings.backendPort, 9876);
  assert.equal(candidates[0].settings.webDirectory, 'test-web-build');
  assert.equal(candidates[0].settings.prefixLength, 24);
  assert.equal(candidates[0].settings.port, 8788);
  assert.equal(candidates[0].settings.tls.passphrase, 'PRIVATE-TEST-PASSPHRASE');
  const stored = JSON.parse(await readFile(configPath(root), 'utf8'));
  assert.deepEqual(stored, { version: 1, enabled: true, address: network.address, prefixLength: 24, port: 8788 });
  const status = await control.status();
  assert.equal(status.clients, 2);
  assert.equal(status.pendingTickets, 3);
  assert.equal(JSON.stringify(status).includes('PRIVATE'), false);
  assert.equal(JSON.stringify(status).includes('TEST-TICKET'), false);
  const pair = await control.pair();
  assert.match(pair.joinUrl, /^https:/);
  assert.equal(candidates[0].tickets, 1);
  await control.revoke();
  assert.equal(candidates[0].revokes, 1);
  assert.equal((await control.status()).active, true);
});

test('disable stops and revokes through gateway stop, persists opt-out and never auto-starts on reload', async t => {
  const { root, control, candidates } = await fixture(t);
  await control.enable(network.address);
  const disabled = await control.disable();
  assert.equal(disabled.enabled, false);
  assert.equal(disabled.active, false);
  assert.equal(candidates[0].stops, 1);
  assert.equal(JSON.parse(await readFile(configPath(root), 'utf8')).enabled, false);
  await control.startConfigured();
  assert.equal(candidates.length, 1);
});

test('saved enabled configuration reuses existing TLS without provisioning or issuing tickets', async t => {
  const { control, persist, prepared, loaded, candidates } = await fixture(t);
  await persist({ version: 1, enabled: true, address: network.address, prefixLength: 24, port: 8788 });
  await control.startConfigured();
  assert.equal((await control.status()).active, true);
  assert.deepEqual(prepared, []);
  assert.deepEqual(loaded, [network.address]);
  assert.equal(candidates[0].tickets, 0);
});

test('malformed, wildcard, wrong-port and changed-subnet persisted configuration fail closed', async t => {
  for (const value of ['{', { version: 1, enabled: true, address: '0.0.0.0', prefixLength: 24, port: 8788 },
    { version: 1, enabled: true, address: network.address, prefixLength: 24, port: 80 },
    { version: 1, enabled: true, address: network.address, prefixLength: 16, port: 8788 },
    { version: 2, enabled: true, address: network.address, prefixLength: 24, port: 8788 }]) {
    await t.test(JSON.stringify(value), async t => {
      const { control, persist, candidates } = await fixture(t);
      await persist(value);
      await control.startConfigured();
      const state = await control.status();
      assert.equal(state.active, false);
      assert.equal(candidates.length, 0);
      assert.ok(state.error);
    });
  }
});

test('unavailable network never provisions TLS and missing web build never creates a gateway', async t => {
  const unavailable = await fixture(t);
  unavailable.setNetworks([]);
  await assert.rejects(unavailable.control.enable(network.address), { code: 'INVALID_LAN_NETWORK' });
  assert.equal(unavailable.prepared.length, 0);
  assert.equal(unavailable.candidates.length, 0);
  const noWeb = await fixture(t, { webDirectory: null });
  await assert.rejects(noWeb.control.enable(network.address), { code: 'LAN_WEB_MISSING' });
  assert.equal(noWeb.candidates.length, 0);
});

test('TLS setup or credential failure never enables the gateway and returns only fixed errors', async t => {
  const setup = await fixture(t, { prepareTls: async () => { throw new Error('PRIVATE SETUP SECRET'); } });
  await assert.rejects(setup.control.enable(network.address), cause => cause.code === 'LAN_TLS_SETUP_FAILED' && !cause.message.includes('PRIVATE'));
  assert.equal(setup.candidates.length, 0);
  const credentials = await fixture(t, { loadTls: async () => { throw new Error('PRIVATE PFX SECRET'); } });
  await assert.rejects(credentials.control.enable(network.address), cause => cause.code === 'LAN_TLS_REQUIRED' && !cause.message.includes('PRIVATE'));
  assert.equal(credentials.candidates.length, 0);
  assert.equal((await credentials.control.status()).enabled, false);
});

test('listener failure stops the candidate and does not persist an enabled configuration', async t => {
  let stopped = 0;
  const { control, root } = await fixture(t, { gatewayFactory: () => ({
    start: async () => { throw new Error('PRIVATE LISTENER DETAILS'); }, stop: async () => { stopped++; }
  }) });
  await assert.rejects(control.enable(network.address), cause => cause.code === 'LAN_LISTEN_FAILED' && !cause.message.includes('PRIVATE'));
  assert.equal(stopped, 1);
  assert.equal((await control.status()).active, false);
  await assert.rejects(readFile(configPath(root)), { code: 'ENOENT' });
});

test('persistence failure stops a successfully started listener and leaves guest access disabled', async t => {
  const { control, root, candidates } = await fixture(t);
  await mkdir(configPath(root), { recursive: true });
  await assert.rejects(control.enable(network.address), { code: 'LAN_SAVE_FAILED' });
  assert.equal(candidates[0].starts, 1);
  assert.equal(candidates[0].stops, 1);
  assert.equal((await control.status()).active, false);
  assert.equal((await control.status()).enabled, false);
});

test('pairing rechecks the actual private network and stops active guests after profile or subnet changes', async t => {
  const { control, setNetworks, candidates } = await fixture(t);
  await control.enable(network.address);
  setNetworks([{ ...network, prefixLength: 16 }]);
  await assert.rejects(control.pair(), { code: 'LAN_NETWORK_CHANGED' });
  assert.equal(candidates[0].stops, 1);
  assert.equal(candidates[0].tickets, 0);
  assert.equal((await control.status()).active, false);
});

test('monitor stops active guest access when the selected IP disappears', async t => {
  const { control, setAddressPresent, candidates } = await fixture(t, { monitorMs: 5 });
  await control.enable(network.address);
  setAddressPresent(false);
  await waitFor(() => candidates[0].stops > 0);
  const state = await control.status();
  assert.equal(state.active, false);
  assert.ok(state.error);
});

test('monitor fails closed when the private Windows profile disappears while the IP remains present', async t => {
  const { control, setNetworks, candidates } = await fixture(t, { monitorMs: 5 });
  await control.enable(network.address);
  setNetworks([]);
  await waitFor(() => candidates[0].stops > 0);
  assert.equal((await control.status()).active, false);
});

test('network discovery failure revokes existing guest access and never publishes the discovery error', async t => {
  let failing = false;
  const { control, candidates } = await fixture(t, { monitorMs: 5,
    networks: async () => { if (failing) throw new Error('PRIVATE NETWORK DISCOVERY'); return [network]; }
  });
  await control.enable(network.address);
  failing = true;
  await waitFor(() => candidates[0].stops > 0);
  failing = false;
  const state = await control.status();
  assert.equal(state.active, false);
  assert.equal(state.error.includes('PRIVATE'), false);
});

test('disable waits for an in-flight enable and stops the only listener before persisting opt-out', async t => {
  let releaseCredentials;
  let credentialsEntered;
  const entered = new Promise(resolve => { credentialsEntered = resolve; });
  const pendingCredentials = new Promise(resolve => { releaseCredentials = resolve; });
  const { control, candidates, root } = await fixture(t, { loadTls: async () => {
    credentialsEntered(); await pendingCredentials; return { pfx: Buffer.from('PUBLIC-TEST-PFX') };
  } });
  const enabling = control.enable(network.address);
  await entered;
  const disabling = control.disable();
  assert.equal(candidates.length, 0);
  releaseCredentials();
  await enabling;
  const result = await disabling;
  assert.equal(result.active, false);
  assert.equal(result.enabled, false);
  assert.equal(candidates.length, 1);
  assert.equal(candidates[0].starts, 1);
  assert.equal(candidates[0].stops, 1);
  assert.equal(JSON.parse(await readFile(configPath(root), 'utf8')).enabled, false);
});

test('close during asynchronous TLS loading cannot start or persist a new guest listener', async t => {
  let releaseCredentials;
  let credentialsEntered;
  const entered = new Promise(resolve => { credentialsEntered = resolve; });
  const pendingCredentials = new Promise(resolve => { releaseCredentials = resolve; });
  const { control, candidates, root } = await fixture(t, { loadTls: async () => {
    credentialsEntered(); await pendingCredentials; return { pfx: Buffer.from('PUBLIC-TEST-PFX') };
  } });
  const enabling = control.enable(network.address);
  await entered;
  const closing = control.close();
  releaseCredentials();
  await assert.rejects(enabling, { code: 'LAN_STOPPED' });
  await closing;
  assert.equal(candidates.length, 0);
  await assert.rejects(readFile(configPath(root)), { code: 'ENOENT' });
});

test('authorization revoked during TLS provisioning or credential loading cannot activate a listener', async t => {
  for (const stage of ['prepareTls', 'loadTls']) await t.test(stage, async t => {
    const entered = deferred();
    const pending = deferred();
    let authorized = true;
    const authorize = () => { if (!authorized) throw Object.assign(new Error('Locked'), { status: 423, code: 'PARTY_PROTECTION_LOCKED' }); };
    const options = { [stage]: async () => { entered.resolve(); await pending.promise; return { pfx: Buffer.from('PUBLIC-TEST-PFX') }; } };
    const { control, candidates, root } = await fixture(t, options);
    const enabling = control.enable(network.address, authorize);
    await entered.promise;
    authorized = false;
    pending.resolve();
    await assert.rejects(enabling, { code: 'PARTY_PROTECTION_LOCKED' });
    assert.equal(candidates.length, 0);
    assert.equal((await control.status()).active, false);
    await assert.rejects(readFile(configPath(root)), { code: 'ENOENT' });
  });
});

test('authorization revoked while listener startup is pending stops the candidate before accepting it', async t => {
  const entered = deferred();
  const pending = deferred();
  let authorized = true;
  let stopped = 0;
  const { control, root } = await fixture(t, { gatewayFactory: () => ({
    async start() { entered.resolve(); await pending.promise; }, async stop() { stopped++; }
  }) });
  const enabling = control.enable(network.address, () => {
    if (!authorized) throw Object.assign(new Error('Locked'), { status: 423, code: 'PARTY_PROTECTION_LOCKED' });
  });
  await entered.promise;
  authorized = false;
  pending.resolve();
  await assert.rejects(enabling, { code: 'PARTY_PROTECTION_LOCKED' });
  assert.equal(stopped, 1);
  assert.equal((await control.status()).active, false);
  await assert.rejects(readFile(configPath(root)), { code: 'ENOENT' });
});

test('pairing rechecks authorization after asynchronous network discovery and issues no ticket after locking', async t => {
  const entered = deferred();
  const pending = deferred();
  let waiting = false;
  let authorized = true;
  const { control, candidates } = await fixture(t, { networks: async () => {
    if (waiting) { entered.resolve(); await pending.promise; }
    return [network];
  } });
  await control.enable(network.address);
  waiting = true;
  const pairing = control.pair(() => {
    if (!authorized) throw Object.assign(new Error('Locked'), { status: 423, code: 'PARTY_PROTECTION_LOCKED' });
  });
  await entered.promise;
  authorized = false;
  pending.resolve();
  await assert.rejects(pairing, { code: 'PARTY_PROTECTION_LOCKED' });
  assert.equal(candidates[0].tickets, 0);
});

test('close immediately stops an existing gateway even when a later enable is waiting for TLS', async t => {
  const entered = deferred();
  const pending = deferred();
  let loads = 0;
  const { control, candidates } = await fixture(t, { loadTls: async () => {
    if (++loads > 1) { entered.resolve(); await pending.promise; }
    return { pfx: Buffer.from('PUBLIC-TEST-PFX') };
  } });
  await control.enable(network.address);
  const enabling = control.enable(network.address);
  await entered.promise;
  const closing = control.close();
  assert.equal(candidates[0].stops, 1);
  assert.equal(candidates[0].active, false);
  pending.resolve();
  await assert.rejects(enabling, { code: 'LAN_STOPPED' });
  await closing;
  assert.equal(candidates.length, 1);
  assert.equal((await control.status()).active, false);
});

test('close stops the gateway and prevents subsequent enabled access', async t => {
  const { control, candidates } = await fixture(t);
  await control.enable(network.address);
  await control.close();
  assert.equal(candidates[0].stops, 1);
  assert.equal((await control.status()).active, false);
  await assert.rejects(control.enable(network.address), { code: 'LAN_STOPPED' });
  assert.equal(candidates.length, 1);
});

test('root certificate download is bounded and does not expose private TLS files', async t => {
  const { control, root } = await fixture(t);
  const local = join(root, '.local', 'lan');
  await mkdir(local, { recursive: true });
  await writeFile(join(local, 'root.cer'), Buffer.from('PUBLIC ROOT CERTIFICATE'));
  await writeFile(join(local, 'server.pfx'), 'PRIVATE PFX');
  assert.equal((await control.rootCertificate()).toString(), 'PUBLIC ROOT CERTIFICATE');
  await writeFile(join(local, 'root.cer'), Buffer.alloc(32769));
  await assert.rejects(control.rootCertificate(), { code: 'LAN_CERTIFICATE_INVALID' });
});
