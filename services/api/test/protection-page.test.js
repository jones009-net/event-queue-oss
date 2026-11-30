import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { protectionPage, protectionScript } from '../src/protection-page.js';

function status(overrides = {}) {
  return {
    configured: true, locked: false, owner: true,
    guard: { available: true, connected: true, locked: false, protectedWindows: 0 },
    ...overrides,
  };
}

async function page(t, initial, mutate = async () => ({})) {
  let current = initial;
  const elements = new Map();
  for (const [, id] of protectionPage.matchAll(/id="([^"]+)"/g)) {
    const element = {
      value: '', textContent: '', className: '', hidden: false, disabled: false,
      handlers: {}, attributes: {},
      addEventListener(type, callback) { this.handlers[type] = callback; },
      setAttribute(name, value) { this.attributes[name] = value; },
    };
    Object.defineProperty(element, 'innerHTML', { set() { throw new Error('Unsafe HTML update'); } });
    elements.set(id, element);
  }
  const requests = [];
  const timers = new Set();
  const context = vm.createContext({
    document: { getElementById(id) { assert.ok(elements.has(id), id); return elements.get(id); } },
    AbortController,
    setTimeout(callback, delay) { const timer = setTimeout(callback, delay); timers.add(timer); return timer; },
    clearTimeout(timer) { clearTimeout(timer); timers.delete(timer); },
    setInterval() { throw new Error('Idle polling is not allowed'); },
    localStorage: { setItem() { throw new Error('Password storage is forbidden'); } },
    console: { log() { throw new Error('Do not log passwords'); }, error() { throw new Error('Do not log passwords'); } },
    async fetch(path, options) {
      requests.push({ path, options });
      if (path === '/api/protection') return { ok: true, async json() { return structuredClone(current); } };
      const response = await mutate(path, JSON.parse(options.body), value => { current = value; });
      if (response instanceof Error) throw response;
      return { ok: response.status === undefined || response.status < 400, status: response.status ?? 200, async json() { return response.body ?? {}; } };
    },
  });
  t.after(() => { for (const timer of timers) clearTimeout(timer); });
  await vm.runInContext(protectionScript, context);
  return {
    element: id => elements.get(id), requests, timers,
    async submit(id) { await elements.get(id).handlers.submit({ preventDefault() {} }); },
    async click(id) { await elements.get(id).handlers.click(); },
    texts() { return [...elements.values()].map(element => element.textContent).join('\n'); },
  };
}

test('page uses password fields and describes the player-only protection boundary', () => {
  assert.match(protectionPage, /id="new-password"[^>]*type="password"[^>]*minlength="8"[^>]*maxlength="128"[^>]*autocomplete="new-password"/);
  assert.match(protectionPage, /id="confirm-password"[^>]*type="password"/);
  assert.match(protectionPage, /<form id="setup-form" method="post"/);
  assert.match(protectionPage, /<form id="unlock-form" method="post"/);
  assert.match(protectionPage, /id="current-password"[^>]*type="password"[^>]*autocomplete="current-password"/);
  assert.match(protectionPage, /Wiedergaberechner/);
  assert.match(protectionPage, /Windows-Programmwechsel/);
  assert.match(protectionPage, /Medientasten/);
  assert.match(protectionPage, /höchstens 5 Minuten/);
  assert.match(protectionPage, /Spotify-Connect-Geräte/);
  assert.doesNotMatch(protectionScript, /localStorage|sessionStorage|console\.|setInterval|innerHTML/);
});

test('opening the page reads once and setup requires the Spotify owner', async t => {
  const browser = await page(t, status({ configured: false, owner: false }));
  assert.equal(browser.requests.length, 1);
  assert.equal(browser.requests[0].path, '/api/protection');
  assert.equal(browser.element('setup-protection').disabled, true);
  assert.equal(browser.element('new-password').disabled, true);
  assert.match(browser.element('owner-state').textContent, /Spotify-Veranstalter/);
  assert.equal(browser.timers.size, 0);
  await browser.click('refresh-protection');
  assert.equal(browser.requests.length, 2);
  assert.equal(browser.timers.size, 0);
});

test('setup confirms the password without automatically locking or retaining inputs', async t => {
  const password = 'a-new-test-password';
  const browser = await page(t, status({ configured: false }), async (path, body, update) => {
    assert.equal(path, '/api/protection/setup');
    assert.deepEqual(body, { password, confirmPassword: password });
    update(status());
    return {};
  });
  browser.element('new-password').value = password;
  browser.element('confirm-password').value = password;
  await browser.submit('setup-form');
  assert.deepEqual(browser.requests.map(request => request.path), ['/api/protection', '/api/protection/setup', '/api/protection']);
  const mutation = browser.requests[1];
  assert.equal(mutation.options.method, 'POST');
  assert.equal(mutation.options.credentials, 'same-origin');
  assert.equal(mutation.options.headers['X-Event-Q-Organizer'], '1');
  assert.equal(mutation.options.headers['Content-Type'], 'application/json');
  assert.equal(browser.element('new-password').value, '');
  assert.equal(browser.element('confirm-password').value, '');
  assert.equal(browser.element('setup-section').hidden, true);
  assert.match(browser.element('message').textContent, /noch nicht gesperrt/);
  assert.doesNotMatch(browser.texts(), new RegExp(password));
});

test('mismatched confirmation is rejected locally without submitting a password', async t => {
  const browser = await page(t, status({ configured: false }));
  browser.element('new-password').value = 'a-new-test-password';
  browser.element('confirm-password').value = 'a-different-password';
  await browser.submit('setup-form');
  assert.equal(browser.requests.length, 1);
  assert.match(browser.element('message').textContent, /nicht überein/);
});

test('a configured password can unlock without an active Spotify owner after restart', async t => {
  const browser = await page(t, status({ owner: false, locked: true, guard: { available: true, connected: true, locked: true, protectedWindows: 2 } }), async (path, body, update) => {
    assert.equal(path, '/api/protection/unlock');
    assert.deepEqual(body, { password: 'existing-test-password' });
    update(status());
    return {};
  });
  assert.equal(browser.element('unlock-protection').disabled, false);
  browser.element('current-password').value = 'existing-test-password';
  await browser.submit('unlock-form');
  assert.equal(browser.element('current-password').value, '');
  assert.match(browser.element('message').textContent, /aufgehoben/);
  assert.equal(browser.element('message').className, 'success');
  assert.doesNotMatch(browser.texts(), /existing-test-password/);
});

test('lock is confirmed only after a fresh status with an effective native guard', async t => {
  const browser = await page(t, status(), async (path, body, update) => {
    assert.equal(path, '/api/protection/lock');
    assert.deepEqual(body, {});
    update(status({ locked: true, guard: { available: true, connected: true, locked: true, protectedWindows: 1 } }));
    return {};
  });
  await browser.click('lock-protection');
  assert.deepEqual(browser.requests.map(request => request.path), ['/api/protection', '/api/protection/lock', '/api/protection']);
  assert.equal(browser.element('protection-state').textContent, 'Spotify-Fenster sind geschützt.');
  assert.equal(browser.element('protection-state').className, 'success');
  assert.equal(browser.element('lock-protection').disabled, true);
});

test('unavailable guard and raw service errors cannot become a successful lock', async t => {
  const unsafe = '<img src=x onerror=alert(1)> internal error with secret';
  const browser = await page(t, status(), async (_path, _body, update) => {
    update(status({ locked: true, guard: { available: false, connected: false, locked: false, protectedWindows: 0, error: unsafe } }));
    return {};
  });
  await browser.click('lock-protection');
  assert.equal(browser.element('protection-state').className, 'error');
  assert.equal(browser.element('guard-state').className, 'error');
  assert.match(browser.element('message').textContent, /nicht bestätigt/);
  assert.doesNotMatch(browser.texts(), /internal error|<img|secret/);
});

test('zero protected windows never claims a confirmed lock', async t => {
  const browser = await page(t, status({ locked: true, guard: { available: true, connected: true, locked: true, protectedWindows: 0 } }));
  assert.match(browser.element('protection-state').textContent, /nicht wirksam bestätigt/);
  assert.equal(browser.element('protection-state').className, 'error');
  assert.match(browser.element('guard-state').textContent, /Noch kein/);
});

test('failed mutations refresh status but never retry or render raw network errors', async t => {
  const browser = await page(t, status(), async () => new Error('<script>secret error</script>'));
  await browser.click('lock-protection');
  assert.deepEqual(browser.requests.map(request => request.path), ['/api/protection', '/api/protection/lock', '/api/protection']);
  assert.match(browser.element('message').textContent, /keine automatische Wiederholung/);
  assert.doesNotMatch(browser.texts(), /script|secret error/);
  assert.equal(browser.timers.size, 0);
});

test('unlock acceptance does not claim released windows when the helper is unavailable', async t => {
  const browser = await page(t, status({ locked: true }), async (_path, _body, update) => {
    update(status({ guard: { available: false, connected: false, locked: false, protectedWindows: 0 } }));
    return {};
  });
  browser.element('current-password').value = 'existing-test-password';
  await browser.submit('unlock-form');
  assert.equal(browser.element('message').className, 'warning');
  assert.match(browser.element('message').textContent, /noch nicht bestätigt/);
});

test('malformed status fails closed and cannot inject protected-window text', async t => {
  const browser = await page(t, status({ locked: true, guard: { available: true, connected: true, locked: true, protectedWindows: '<img secret>' } }));
  assert.equal(browser.element('protection-state').className, 'error');
  assert.match(browser.element('protection-state').textContent, /unbekannt/);
  assert.equal(browser.element('lock-protection').disabled, true);
  assert.equal(browser.element('setup-protection').disabled, true);
  assert.doesNotMatch(browser.texts(), /<img|secret/);
});


test('the unlock deadline is shown without scheduling idle status queries', async t => {
  const browser = await page(t, status({ unlockedUntil: Date.now() + 300000 }));
  assert.match(browser.element('lease-state').textContent, /Freigabe bis .*Ortszeit/);
  assert.match(browser.element('checked-state').textContent, /Zuletzt geprüft/);
  assert.equal(browser.requests.length, 1);
  assert.equal(browser.timers.size, 0);
});
