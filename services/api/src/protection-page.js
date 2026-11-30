export const protectionPage = `<!doctype html>
<html lang="de"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Event-Q · Spotify-Fensterschutz</title>
<style>
:root{color-scheme:dark}body{background:#101412;color:#f2f5f3;font:16px/1.5 system-ui;margin:auto;max-width:760px;padding:30px 20px}h1{line-height:1.2}h2{font-size:1.25rem}a{color:#70e5bc}section{background:#1b221e;border:1px solid #303c34;border-radius:14px;padding:22px;margin:20px 0}label{display:block;margin:14px 0 6px}button,input{font:inherit;padding:12px;border-radius:8px;box-sizing:border-box;max-width:100%}input{width:100%;background:#101412;color:inherit;border:1px solid #6d7d71}button{background:#70e5bc;color:#101412;border:0;cursor:pointer;margin:12px 8px 0 0;font-weight:650}button.secondary{background:transparent;color:#f2f5f3;border:1px solid #718077}button:disabled{opacity:.45;cursor:default}:focus-visible{outline:3px solid #a7f3d1;outline-offset:3px}.muted{color:#bdc7bf}.success{color:#92efbc}.warning{color:#ffd180}.error{color:#ffb4ab}#message{white-space:pre-wrap;overflow-wrap:anywhere;min-height:1.5em}[hidden]{display:none!important}
</style><script src="/protection.js" defer></script></head><body>
<h1>Spotify-Fensterschutz</h1><p><a href="/">Zur Musikauswahl</a> · <a href="/organizer">Spotify-Einrichtung</a></p>
<p>Ein eigenes Event-Q-Passwort schützt die Spotify-Fenster auf dem Wiedergaberechner. Richte das Passwort hier selbst ein. Verwende kein Spotify-Passwort und sende es nicht im Chat.</p>
<section aria-labelledby="status-title"><h2 id="status-title">Geprüfter Schutzstatus</h2><p id="protection-state" role="status" aria-live="polite">Status wird geprüft …</p><p id="guard-state" class="muted"></p><p id="lease-state" class="muted"></p><p id="owner-state" class="muted"></p><p id="checked-state" class="muted"></p><button id="refresh-protection" class="secondary" type="button">Status prüfen</button></section>
<section id="setup-section" aria-labelledby="setup-title"><h2 id="setup-title">Passwort einrichten</h2><p>Mindestens 8 und höchstens 128 Zeichen. Zum erstmaligen Einrichten muss dieses Browserfenster als Spotify-Veranstalter angemeldet sein.</p>
<form id="setup-form" method="post" action="/api/protection/setup"><label for="new-password">Neues Event-Q-Passwort</label><input id="new-password" name="new-password" type="password" minlength="8" maxlength="128" required autocomplete="new-password" autocapitalize="none" spellcheck="false" disabled><label for="confirm-password">Passwort wiederholen</label><input id="confirm-password" name="confirm-password" type="password" minlength="8" maxlength="128" required autocomplete="new-password" autocapitalize="none" spellcheck="false" disabled><button id="setup-protection" type="submit" disabled>Passwort speichern</button></form><p class="muted">Das Speichern aktiviert die Fenstersperre noch nicht. Wähle danach bewusst „Spotify sperren“.</p></section>
<section id="lock-section" hidden aria-labelledby="lock-title"><h2 id="lock-title">Spotify sperren</h2><p>Sperrt die Spotify-Fenster über den lokalen Helfer. Die laufende Musik und Warteschlange werden dabei nicht gesteuert.</p><button id="lock-protection" type="button" disabled>Spotify sperren</button></section>
<section id="unlock-section" hidden aria-labelledby="unlock-title"><h2 id="unlock-title">Mit Passwort entsperren</h2><p>Entsperren gibt Spotify für höchstens 5 Minuten frei. Danach wird der Fensterschutz automatisch wieder aktiviert.</p><form id="unlock-form" method="post" action="/api/protection/unlock"><label for="current-password">Event-Q-Passwort</label><input id="current-password" name="current-password" type="password" minlength="8" maxlength="128" required autocomplete="current-password" autocapitalize="none" spellcheck="false" disabled><button id="unlock-protection" type="submit" disabled>Entsperren</button></form><p class="muted">Das funktioniert mit deinem eingerichteten Event-Q-Passwort auch nach einem Serverneustart. Danach kannst du Spotify bei Bedarf in der Einrichtung erneut verbinden.</p></section>
<p id="message" role="status" aria-live="polite"></p>
<section aria-labelledby="limits-title"><h2 id="limits-title">Was dieser Schutz umfasst</h2><p>Der Schutz gilt für die installierte Spotify-App auf diesem Windows-Wiedergaberechner. Er sperrt weder Windows-Programmwechsel noch Betriebssystemdialoge. Spotify-Webplayer in anderen Browserfenstern, andere Spotify-Connect-Geräte und Medientasten bleiben außerhalb dieses Schutzes. Melde unbenötigte Webplayer deshalb vor der Veranstaltung ab.</p><p class="muted">Nur ein bestätigter, verbundener Helfer kann Spotify-Fenster schützen. Bei einem roten Status ist die Sperre nicht bestätigt. Der Status wird beim Öffnen, nach einer Aktion oder mit „Status prüfen“ gelesen; es gibt keine dauernden Abfragen.</p></section>
</body></html>`;

export const protectionScript = `const $ = id => document.getElementById(id);
let protection = null;
let busy = false;
let checkedAt = null;

function message(text, type = '') {
  $('message').textContent = text;
  $('message').className = type;
}

function confirmedLock(state) {
  return state.configured && state.locked && state.guard.available && state.guard.connected &&
    state.guard.locked && state.guard.protectedWindows > 0 && !state.guard.error;
}

function controls() {
  const configured = protection?.configured === true;
  $('setup-section').hidden = configured;
  $('lock-section').hidden = !configured;
  $('unlock-section').hidden = !configured;
  for (const id of ['new-password', 'confirm-password', 'setup-protection']) {
    $(id).disabled = busy || !protection || configured || !protection.owner || !protection.guard.available;
  }
  $('current-password').disabled = busy || !configured;
  $('unlock-protection').disabled = busy || !configured;
  $('lock-protection').disabled = busy || !configured || protection.locked;
  $('refresh-protection').disabled = busy;
  $('setup-form').setAttribute('aria-busy', String(busy));
  $('unlock-form').setAttribute('aria-busy', String(busy));
}

function validateState(value) {
  if (!value || typeof value.configured !== 'boolean' ||
      typeof value.locked !== 'boolean' || typeof value.owner !== 'boolean' ||
      !value.guard || typeof value.guard.available !== 'boolean' ||
      typeof value.guard.connected !== 'boolean' || typeof value.guard.locked !== 'boolean' ||
      !Number.isInteger(value.guard.protectedWindows) || value.guard.protectedWindows < 0 ||
      value.locked && !value.configured ||
      value.unlockedUntil != null && (!Number.isSafeInteger(value.unlockedUntil) ||
        value.unlockedUntil < 0 || !Number.isFinite(new Date(value.unlockedUntil).getTime()))) {
    throw { kind: 'invalid-status' };
  }
  return value;
}

function renderState() {
  const state = protection;
  if (!state) {
    $('protection-state').textContent = 'Schutzstatus unbekannt. Eine Sperre ist nicht bestätigt.';
    $('protection-state').className = 'error';
    $('guard-state').textContent = 'Status erneut prüfen, sobald der lokale Dienst erreichbar ist.';
    $('guard-state').className = 'error';
    $('owner-state').textContent = '';
    $('lease-state').textContent = '';
    $('checked-state').textContent = 'Kein bestätigter Status vorhanden.';
    controls();
    return;
  }
  const confirmed = confirmedLock(state);
  $('protection-state').textContent = !state.configured
    ? 'Noch kein Event-Q-Passwort eingerichtet.'
    : confirmed
      ? 'Spotify-Fenster sind geschützt.'
      : state.locked
        ? 'Sperre angefordert, aber nicht wirksam bestätigt.'
        : state.guard.connected && state.guard.locked
          ? 'Freigabe der Spotify-Fenster ist noch nicht bestätigt.'
          : 'Spotify-Fensterschutz ist nicht aktiviert.';
  $('protection-state').className = confirmed ? 'success' : state.locked || state.guard.connected && state.guard.locked ? 'error' : '';
  const guard = state.guard;
  if (guard.error || !guard.available) {
    $('guard-state').textContent = 'Der lokale Spotify-Fensterschutz ist nicht verfügbar. Eine Sperre ist nicht bestätigt.';
    $('guard-state').className = 'error';
  } else if (!state.configured && !guard.connected) {
    $('guard-state').textContent = 'Der Helfer ist vorbereitet und startet beim Speichern deines Event-Q-Passworts.';
    $('guard-state').className = 'muted';
  } else if (!guard.connected) {
    $('guard-state').textContent = 'Der lokale Helfer ist nicht verbunden. Eine Sperre ist nicht bestätigt.';
    $('guard-state').className = 'error';
  } else if (!state.locked && guard.locked) {
    $('guard-state').textContent = 'Der Helfer hat die Freigabe noch nicht bestätigt. Status prüfen.';
    $('guard-state').className = 'error';
  } else if (state.locked && (!guard.locked || guard.protectedWindows === 0)) {
    $('guard-state').textContent = 'Noch kein geschütztes Spotify-Fenster bestätigt. Spotify und den Helfer prüfen.';
    $('guard-state').className = 'error';
  } else {
    $('guard-state').textContent = confirmed
      ? guard.protectedWindows + ' Spotify-Fenster geschützt.'
      : 'Lokaler Helfer verbunden. Spotify ist derzeit nicht gesperrt.';
    $('guard-state').className = confirmed ? 'success' : 'muted';
  }
  $('lease-state').textContent = state.configured && !state.locked && state.unlockedUntil != null
    ? 'Freigabe bis ' + new Date(state.unlockedUntil).toLocaleTimeString('de-DE', { hour: '2-digit', minute: '2-digit', second: '2-digit' }) + ' (Ortszeit). Danach wird automatisch erneut gesperrt.'
    : '';
  $('checked-state').textContent = checkedAt
    ? 'Zuletzt geprüft: ' + checkedAt.toLocaleTimeString('de-DE', { hour: '2-digit', minute: '2-digit', second: '2-digit' }) + ' (Ortszeit). Für den aktuellen Stand „Status prüfen“ wählen.'
    : '';
  $('owner-state').textContent = !state.configured && !state.owner
    ? 'Zum Einrichten zuerst in diesem Browser als Spotify-Veranstalter anmelden.'
    : state.configured && !state.owner
      ? 'Zum Entsperren reicht dein Event-Q-Passwort; eine neue Spotify-Anmeldung ist dafür nicht nötig.'
      : 'Dieses Fenster hat Veranstalterzugriff.';
  controls();
}

function errorText(cause, action) {
  if (cause?.kind === 'invalid-status') return 'Der Dienst hat keinen gültigen Schutzstatus geliefert. Eine Sperre ist nicht bestätigt.';
  if (cause?.status === 429) return 'Zu viele Versuche. Bitte warten und danach erneut versuchen.';
  if (cause?.status === 400) return 'Bitte ein Passwort mit mindestens 8 Zeichen und höchstens 128 UTF-8-Bytes verwenden und die Eingaben prüfen.';
  if (cause?.status === 401 && action === 'unlock') return 'Das Passwort wurde nicht akzeptiert. Bitte prüfen und selbst erneut eingeben.';
  if (cause?.status === 401 || cause?.status === 403) return 'Diese Aktion ist in diesem Fenster nicht freigegeben. Als Spotify-Veranstalter anmelden oder mit dem Event-Q-Passwort entsperren.';
  if (cause?.status === 409) return 'Der Schutzstatus hat sich geändert. Aktuellen Status prüfen; die Aktion wurde nicht automatisch wiederholt.';
  return action
    ? 'Aktion nicht sicher bestätigt. Schutzstatus prüfen; keine automatische Wiederholung.'
    : 'Der lokale Schutzdienst ist nicht erreichbar. Eine Sperre ist nicht bestätigt.';
}

async function request(path, body) {
  const abort = new AbortController();
  const deadline = setTimeout(() => abort.abort(), 12000);
  try {
    const response = await fetch(path, {
      method: body === undefined ? 'GET' : 'POST',
      credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: abort.signal,
      headers: body === undefined ? { Accept: 'application/json' } : {
        Accept: 'application/json', 'Content-Type': 'application/json', 'X-Event-Q-Organizer': '1',
      },
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    if (!response.ok) throw { status: response.status };
    return await response.json();
  } finally { clearTimeout(deadline); }
}

async function refreshStatus() {
  try {
    protection = validateState(await request('/api/protection'));
    checkedAt = new Date();
  } catch (cause) {
    protection = null;
    checkedAt = null;
    throw cause;
  } finally { renderState(); }
}

async function run(action, kind) {
  if (busy) return;
  busy = true;
  controls();
  message('');
  try { await action(); }
  catch (cause) {
    if (kind) { try { await refreshStatus(); } catch { /* Unknown remains visible. */ } }
    message(errorText(cause, kind), 'error');
  } finally { busy = false; controls(); }
}

$('setup-form').addEventListener('submit', event => {
  event.preventDefault();
  const password = $('new-password').value;
  const confirmPassword = $('confirm-password').value;
  if (password.length < 8 || password.length > 128) {
    message('Bitte ein Passwort mit 8 bis 128 Zeichen eingeben.', 'error');
    return;
  }
  if (password !== confirmPassword) {
    message('Die beiden Passwörter stimmen nicht überein.', 'error');
    return;
  }
  if (busy || !protection?.owner || protection.configured) return;
  $('new-password').value = '';
  $('confirm-password').value = '';
  return run(async () => {
    await request('/api/protection/setup', { password, confirmPassword });
    await refreshStatus();
    if (!protection.configured) throw { kind: 'invalid-status' };
    message(protection.locked
      ? 'Passwort eingerichtet. Den aktuellen Spotify-Fensterschutz zeigt der Status oben.'
      : 'Passwort eingerichtet. Spotify ist noch nicht gesperrt. Wähle dafür „Spotify sperren“.', 'success');
  }, 'setup');
});

$('unlock-form').addEventListener('submit', event => {
  event.preventDefault();
  const password = $('current-password').value;
  if (password.length < 8 || password.length > 128) {
    message('Bitte dein Event-Q-Passwort mit 8 bis 128 Zeichen eingeben.', 'error');
    return;
  }
  if (busy || !protection?.configured) return;
  $('current-password').value = '';
  return run(async () => {
    await request('/api/protection/unlock', { password });
    await refreshStatus();
    if (protection.locked || protection.guard.locked || !protection.guard.available ||
        !protection.guard.connected || protection.guard.error) {
      message('Passwort angenommen. Die Freigabe der Spotify-Fenster ist noch nicht bestätigt. Status prüfen.', 'warning');
    } else {
      message('Passwort angenommen. Spotify-Fensterschutz aufgehoben.', 'success');
    }
  }, 'unlock');
});

$('lock-protection').addEventListener('click', () => {
  if (busy || !protection?.configured || protection.locked) return;
  return run(async () => {
    await request('/api/protection/lock', {});
    await refreshStatus();
    if (confirmedLock(protection)) {
      message('Spotify-Fenster sind geschützt.', 'success');
    } else {
      message('Die Sperre ist nicht bestätigt. Spotify und den lokalen Helfer prüfen.', 'error');
    }
  }, 'lock');
});
$('refresh-protection').addEventListener('click', () => run(refreshStatus));
run(refreshStatus);`;
