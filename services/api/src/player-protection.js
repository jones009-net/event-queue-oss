import { createPartyProtection } from './party-protection.js';
import { createWindowsGuard } from './windows-guard.js';

/** Password authority and native window protection remain on the playback device. */
export function createPlayerProtection({ party = createPartyProtection(), guard, guardOptions } = {}) {
  const native = guard ?? createWindowsGuard({ ...guardOptions, onDisconnect: () => { if (party.status().configured) party.lock(); } });
  let closed = false;
  let tail = Promise.resolve();
  let failure;
  const status = () => ({ ...party.status(), guard: { ...native.status(), ...(failure ? { error: failure } : {}) } });
  function synchronize() {
    const operation = tail.catch(() => {}).then(async () => {
      if (closed || !party.status().configured) return;
      try {
        await native.setLocked(party.status().locked);
        failure = undefined;
      } catch (error) { failure = 'WINDOW_GUARD_NOT_CONFIRMED'; throw error; }
    });
    tail = operation;
    operation.catch(() => {});
    return operation;
  }
  const unsubscribe = party.subscribe(() => { void synchronize().catch(() => {}); });
  if (party.status().configured) void synchronize().catch(() => {});
  return {
    status,
    requireUnlocked: () => party.requireUnlocked(),
    async configure(password, options) {
      if (!native.status().available) throw Object.assign(new Error('Der Windows-Helfer fehlt auf dem Abspielgerät. Bitte zuerst die lokale Event-Q-Installation vervollständigen.'), { status: 503, code: 'WINDOW_GUARD_UNAVAILABLE' });
      await party.configure(password, options);
      await synchronize();
    },
    async lock() { party.lock(); await synchronize(); return status(); },
    async unlock(password) {
      await party.unlock(password);
      try { await synchronize(); }
      catch (error) { party.lock(); throw error; }
      return status();
    },
    async refresh() {
      if (party.status().configured) {
        try {
          const actual = await native.read();
          if (actual.locked !== party.status().locked || actual.error) failure = 'WINDOW_GUARD_NOT_CONFIRMED';
        } catch { failure = 'WINDOW_GUARD_NOT_CONFIRMED'; }
      }
      return status();
    },
    close() { closed = true; unsubscribe(); party.close(); native.close(); }
  };
}
