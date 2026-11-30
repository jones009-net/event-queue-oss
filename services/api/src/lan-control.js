import { execFile } from 'node:child_process';
import { readFile, writeFile, mkdir, rename } from 'node:fs/promises';
import { networkInterfaces } from 'node:os';
import { resolve, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';
import { X509Certificate, createHash } from 'node:crypto';
import { createLanGateway, isPrivateLanAddress } from './lan-gateway.js';

const run = promisify(execFile);
const projectRoot = fileURLToPath(new URL('../../../', import.meta.url));
const failure = (status, code, message) => Object.assign(new Error(message), { status, code });
const psOptions = { windowsHide: true, timeout: 15000, maxBuffer: 32768 };

export async function privateWindowsNetworks() {
  if (process.platform !== 'win32') return [];
  const script = `$ErrorActionPreference='Stop'; $result=@(Get-NetAdapter -Physical | Where-Object Status -eq 'Up' | ForEach-Object { $adapter=$_; $profile=Get-NetConnectionProfile -InterfaceIndex $adapter.ifIndex -ErrorAction SilentlyContinue; if ($profile.NetworkCategory -eq 'Private') { Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 | Where-Object AddressState -eq 'Preferred' | ForEach-Object { [pscustomobject]@{address=$_.IPAddress;prefixLength=$_.PrefixLength;name=$adapter.Name} } } }); ConvertTo-Json -InputObject $result -Compress`;
  try {
    const { stdout } = await run('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', script], psOptions);
    const rows = JSON.parse(stdout.replace(/^\uFEFF/, '').trim());
    return (Array.isArray(rows) ? rows : []).filter(item => isPrivateLanAddress(item.address) &&
      Number.isInteger(item.prefixLength) && item.prefixLength >= 8 && item.prefixLength <= 30)
      .map(({ address, prefixLength, name }) => ({ address, prefixLength, name: String(name).slice(0, 100) }));
  } catch { throw failure(503, 'LAN_NETWORK_UNAVAILABLE', 'Private Windows-Netzwerke konnten nicht gelesen werden.'); }
}

/** Local administration only. The gateway never receives this object. */
export function createLanControl({ backendPort = 8787, webDirectory, root = projectRoot,
  networks = privateWindowsNetworks, gatewayFactory = createLanGateway, loadTls,
  prepareTls, now = Date.now, addressPresent = address => Object.values(networkInterfaces()).flat().some(item => item?.address === address),
  monitorMs = 30000 } = {}) {
  const local = resolve(root, '.local', 'lan');
  const configFile = join(local, 'gateway.json');
  let gateway;
  let config = null;
  let certificate = null;
  let lastError = null;
  let closed = false;
  let tail = Promise.resolve();
  let monitor;
  let monitoring = false;
  const serialize = action => { const pending = tail.then(action); tail = pending.catch(() => {}); return pending; };
  const readJson = async file => {
    const data = await readFile(file, 'utf8');
    if (data.length > 16384) throw new Error('oversize');
    return JSON.parse(data);
  };
  const provision = prepareTls ?? (async address => {
    if (process.platform !== 'win32') throw new Error('Windows required');
    await run('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
      join(root, 'scripts', 'setup-lan-tls.ps1'), '-Address', address], { ...psOptions, timeout: 120000 });
  });
  const credentials = loadTls ?? (async address => {
    const metadata = await readJson(join(local, 'tls.json'));
    if (metadata.address !== address || metadata.pfxFile !== 'server.pfx' || metadata.rootCertificateFile !== 'root.cer' ||
        metadata.passphraseFile !== 'server.passphrase.dpapi' || !Number.isFinite(Date.parse(metadata.expiresAt)) || Date.parse(metadata.expiresAt) <= now()) throw new Error('invalid certificate');
    const rootCertificate = await readFile(join(local, 'root.cer'));
    const ca = new X509Certificate(rootCertificate);
    const fingerprint = createHash('sha256').update(ca.raw).digest('hex').toUpperCase();
    if (!ca.ca || fingerprint !== metadata.rootSha256 || Date.parse(ca.validTo) <= now()) throw new Error('invalid CA');
    const { stdout } = await run('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File',
      join(root, 'scripts', 'read-lan-tls.ps1')], psOptions);
    const { passphrase } = JSON.parse(stdout.replace(/^\uFEFF/, '').trim());
    if (typeof passphrase !== 'string' || !passphrase || passphrase.length > 1024) throw new Error('invalid passphrase');
    certificate = { fingerprint, expiresAt: metadata.expiresAt };
    return { pfx: await readFile(join(local, 'server.pfx')), passphrase };
  });
  const save = async next => {
    await mkdir(local, { recursive: true });
    const temporary = configFile + '.tmp';
    await writeFile(temporary, JSON.stringify(next, null, 2), { mode: 0o600 });
    await rename(temporary, configFile);
    config = next;
  };
  const stopGateway = async () => {
    clearInterval(monitor); monitor = undefined;
    const previous = gateway; gateway = undefined;
    await previous?.stop();
  };
  const start = async (next, authorize) => {
    if (closed) throw failure(503, 'LAN_STOPPED', 'Event-Q wird beendet.');
    if (!webDirectory) throw failure(409, 'LAN_WEB_MISSING', 'Bitte zuerst die Web-App bauen.');
    const available = await networks();
    const match = available.find(item => item.address === next.address && item.prefixLength === next.prefixLength);
    if (!match) throw failure(409, 'LAN_NETWORK_CHANGED', 'Das gewählte private Netzwerk ist nicht mehr verfügbar. WLAN-Zugang neu einrichten.');
    let tls;
    try { tls = await credentials(next.address); }
    catch { throw failure(409, 'LAN_TLS_REQUIRED', 'Das lokale HTTPS-Zertifikat fehlt oder ist abgelaufen. WLAN-Zugang erneut einrichten.'); }
    if (closed) throw failure(503, 'LAN_STOPPED', 'Event-Q wird beendet.');
    authorize?.();
    await stopGateway();
    const candidate = gatewayFactory({ ...next, backendPort, tls, webDirectory });
    try { await candidate.start(); }
    catch { await candidate.stop(); throw failure(503, 'LAN_LISTEN_FAILED', 'Der HTTPS-Zugang konnte nicht gestartet werden. Netzwerk und Port 8788 prüfen.'); }
    try {
      if (closed) throw failure(503, 'LAN_STOPPED', 'Event-Q wird beendet.');
      authorize?.();
    } catch (cause) { await candidate.stop(); throw cause; }
    gateway = candidate;
    if (monitorMs > 0) {
      monitor = setInterval(() => {
        if (monitoring) return;
        monitoring = true;
        void serialize(async () => {
          if (gateway !== candidate) return;
          let valid = false;
          try { valid = addressPresent(next.address) && (await networks()).some(item => item.address === next.address && item.prefixLength === next.prefixLength) && (!certificate || Date.parse(certificate.expiresAt) > now()); }
          catch { /* Network discovery errors revoke access rather than extend trust. */ }
          if (!valid) { lastError = 'Privates Netzwerk oder Zertifikat nicht mehr verfügbar. WLAN-Zugang neu einrichten.'; await stopGateway(); }
        }).catch(() => { lastError = 'WLAN-Zugang gestoppt. Bitte Einrichtung prüfen.'; }).finally(() => { monitoring = false; });
      }, monitorMs);
      monitor.unref();
    }
    lastError = null;
  };
  const publicState = () => ({ enabled: config?.enabled === true, active: gateway?.status().active === true,
    address: config?.address ?? null, port: 8788, clients: gateway?.status().clients ?? 0,
    pendingTickets: gateway?.status().pendingTickets ?? 0, certificate, error: lastError,
    certificateUrl: '/api/lan/certificate', sessionHours: 8 });
  return Object.freeze({
    async status() { return { ...publicState(), networks: await networks() }; },
    async rootCertificate() {
      const bytes = await readFile(join(local, 'root.cer'));
      if (bytes.length > 32768) throw failure(503, 'LAN_CERTIFICATE_INVALID', 'Zertifikat nicht verfügbar.');
      return bytes;
    },
    startConfigured() { return serialize(async () => {
      try {
        config = await readJson(configFile);
        if (config.enabled === false) return;
        if (config.version !== 1 || config.enabled !== true || config.port !== 8788 || !isPrivateLanAddress(config.address) || !Number.isInteger(config.prefixLength)) throw new Error('invalid config');
        await start(config);
      } catch (cause) {
        if (cause.code === 'ENOENT') { config = null; return; }
        lastError = cause.status ? cause.message : 'Gespeicherter WLAN-Zugang ungültig. Bitte neu einrichten.';
        await stopGateway();
      }
    }); },
    enable(address, authorize) { return serialize(async () => {
      if (closed) throw failure(503, 'LAN_STOPPED', 'Event-Q wird beendet.');
      if (!webDirectory) throw failure(409, 'LAN_WEB_MISSING', 'Bitte zuerst die Web-App bauen.');
      authorize?.();
      const match = (await networks()).find(item => item.address === address);
      if (!match) throw failure(400, 'INVALID_LAN_NETWORK', 'Bitte ein verfügbares privates Netzwerk wählen.');
      try { await provision(address); }
      catch { throw failure(503, 'LAN_TLS_SETUP_FAILED', 'HTTPS-Einrichtung fehlgeschlagen. Den lokalen Zertifikatsschritt prüfen.'); }
      authorize?.();
      const next = { version: 1, enabled: true, address, prefixLength: match.prefixLength, port: 8788 };
      await start(next, authorize);
      try { await save(next); } catch { await stopGateway(); throw failure(503, 'LAN_SAVE_FAILED', 'WLAN-Zugang konnte nicht gespeichert werden und wurde gestoppt.'); }
      return publicState();
    }); },
    disable() { return serialize(async () => { await stopGateway(); await save({ ...(config ?? {}), version: 1, enabled: false }); return publicState(); }); },
    pair(authorize) { return serialize(async () => {
      const match = (await networks()).some(item => item.address === config?.address && item.prefixLength === config?.prefixLength);
      if (!match) { await stopGateway(); throw failure(409, 'LAN_NETWORK_CHANGED', 'Privates Netzwerk nicht verfügbar.'); }
      if (!gateway) throw failure(409, 'LAN_INACTIVE', 'Bitte WLAN-Zugang zuerst aktivieren.');
      authorize?.();
      return gateway.createPairingTicket();
    }); },
    revoke() { return serialize(async () => { gateway?.revokeAll(); return publicState(); }); },
    close() { closed = true; const stopping = stopGateway(); return serialize(() => stopping); }
  });
}
