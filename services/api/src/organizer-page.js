export const organizerPage = `<!doctype html><html lang="de"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Event-Q · Spotify verbinden</title>
<style>body{background:#101412;color:#f2f5f3;font:16px/1.5 system-ui;margin:auto;max-width:800px;padding:32px 20px}section{background:#1b221e;border-radius:16px;padding:24px;margin:20px 0}h1{line-height:1.2}a{color:#70e5bc}button,input,select{font:inherit;padding:12px;border-radius:8px;max-width:100%;box-sizing:border-box}button{cursor:pointer;background:#70e5bc;border:0;margin:8px 4px 8px 0}input{width:100%}input[type=checkbox]{width:auto;margin-right:8px}code{overflow-wrap:anywhere}label{display:block;margin:12px 0 6px}.muted{color:#b3bdb6}#message{white-space:pre-wrap}button:disabled{opacity:.5}pre{white-space:pre-wrap;overflow-wrap:anywhere}</style>
<h1>Spotify mit Event-Q verbinden</h1><a href="/">Zur Musikauswahl</a> · <a href="/protection">Spotify mit Passwort schützen</a> · <a href="/network">Tablets im WLAN verbinden</a><p>Nur die Warteschlange wird verändert. Event-Q startet, pausiert, spult oder überspringt keine Musik.</p>
<section><h2>1 · Spotify-App</h2><p id="state" role="status">Verbindung wird geprüft …</p><label for="client-id">Öffentliche Client ID</label><input id="client-id" maxlength="32" autocomplete="off" spellcheck="false"><p class="muted">Kein Client Secret und kein Spotify-Passwort eintragen.</p><button id="save">Client ID speichern</button><p>Im <a href="https://developer.spotify.com/dashboard" target="_blank" rel="noopener noreferrer">Spotify Developer Dashboard</a> diese Redirect URI hinterlegen:</p><code id="redirect"></code></section>
<section><h2>2 · Konto verbinden</h2><p>Spotify fragt nach Zugriff auf Wiedergabestatus, Warteschlange sowie private und gemeinsame Playlists (nur lesen). Anmeldung und Zustimmung erfolgen ausschließlich bei Spotify.</p><a id="connect" href="/auth/spotify/start">Mit Spotify anmelden</a><button id="disconnect" disabled>Verbindung trennen</button><p class="muted">Access- und Refresh-Tokens bleiben nur im Arbeitsspeicher dieses lokalen Servers. Nach einem Serverneustart ist eine neue Anmeldung nötig. Die öffentliche Client ID wird lokal außerhalb von Git gespeichert.</p></section>
<section><h2>3 · Wiedergabegerät</h2><p>Öffne Spotify auf dem gewünschten Gerät und starte dort selbst einen Titel. Das folgende Menü wählt nur das Ziel für neue Warteschlangeneinträge; es überträgt keine Wiedergabe.</p><button id="devices">Geräte laden</button><label for="device">Gerät für Musikwünsche</label><select id="device"><option value="">Aktives Spotify-Gerät verwenden</option></select><button id="device-save">Gerät merken</button><button id="playback">Wiedergabestatus lesen</button><pre id="playback-state"></pre></section>
<section><h2>4 · Warteschlangenschutz</h2><label for="duplicates"><input id="duplicates" type="checkbox" checked>Gleichen Titel nicht direkt hintereinander einreihen</label><p class="muted">A → A wird blockiert. A → B → A bleibt erlaubt. Gilt für Wünsche aus Event-Q; andere Spotify-Apps werden dadurch nicht gesperrt.</p><button id="policy-save" disabled>Warteschlangenschutz speichern</button></section>
<section><h2>5 · Abendverlauf</h2><p id="history-state" role="status">Abendverlauf wird geladen …</p><p class="muted">Erfasst nur, solange Event-Q geöffnet ist. Uhrzeit: zuerst beobachtete laufende Wiedergabe. Der Abend bleibt über Mitternacht und eine erneute Spotify-Anmeldung erhalten.</p><button id="history-refresh">Abendverlauf neu laden</button><button id="history-reset" disabled>Neuen Abend beginnen</button><p class="muted">Setzt nur die Gespielt-Markierungen des aktuellen Abends zurück. Planung, Warteschlange und Wiedergabe bleiben erhalten.</p></section>
<p id="message" role="status"></p><p class="muted">Nur lokal auf diesem Rechner. Für öffentliche Freigaben sind zusätzliche sichere Sitzungen erforderlich.</p>
<script src="/organizer.js"></script></html>`;

export const organizerScript = `const $ = id => document.getElementById(id);
let historyEventId = null;
let mayResetHistory = false;
async function request(path, body) {
  const r = await fetch(path, { method: body ? 'POST' : 'GET', headers: body ? { 'Content-Type': 'application/json', 'X-Event-Q-Organizer': '1' } : {}, body: body ? JSON.stringify(body) : undefined });
  const data = await r.json();
  if (!r.ok) {
    const cause = new Error(data.error?.message || 'Anfrage fehlgeschlagen');
    cause.code = data.error?.code;
    cause.eventId = data.error?.eventId;
    throw cause;
  }
  return data;
}
async function loadHistory() {
  historyEventId = null;
  try {
    const h = await request('/api/history');
    historyEventId = h.eventId;
    $('history-state').textContent = 'Abend seit ' + new Date(h.startedAt).toLocaleString('de-DE') + ' · ' + h.items.length + ' Titel gespielt.' + (h.persistent ? ' Lokal gespeichert, auch nach einem Serverneustart.' : ' Nur in dieser Demo-Sitzung gespeichert.');
  } catch (cause) {
    if (typeof cause.eventId === 'string' && /^[a-f0-9-]{36}$/.test(cause.eventId)) historyEventId = cause.eventId;
    $('history-state').textContent = cause.message;
  }
  $('history-reset').disabled = !mayResetHistory || !historyEventId;
}
async function status() {
  const s = await request('/api/connection');
  $('state').textContent = s.connected ? 'Spotify ist verbunden.' : s.configured ? 'Spotify-App konfiguriert. Bitte Konto verbinden.' : 'Noch keine Spotify-App konfiguriert.';
  $('client-id').value = s.clientId || '';
  $('redirect').textContent = s.redirectUri || '';
  $('disconnect').disabled = !s.owner;
  $('save').disabled = s.connected && !s.owner;
  $('duplicates').checked = s.preventConsecutiveDuplicates !== false;
  $('policy-save').disabled = s.mode === 'spotify' && !s.owner;
  mayResetHistory = s.mode !== 'spotify' || s.owner;
  await loadHistory();
}
async function run(action) {
  try { $('message').textContent = ''; await action(); }
  catch (cause) { $('message').textContent = cause.message; }
}
$('save').onclick = () => run(async () => { await request('/api/spotify/config', { clientId: $('client-id').value.trim() }); await status(); $('message').textContent = 'Client ID gespeichert. Jetzt mit Spotify anmelden.'; });
$('disconnect').onclick = () => run(async () => { await request('/api/spotify/disconnect', {}); await status(); $('message').textContent = 'Spotify-Verbindung getrennt; Tokens gelöscht.'; });
$('devices').onclick = () => run(async () => {
  const s = await request('/api/spotify/devices');
  $('device').replaceChildren(new Option('Aktives Spotify-Gerät verwenden', ''));
  for (const d of s.devices) { const option = new Option(d.name + (d.isActive ? ' · aktiv' : ''), d.id); option.disabled = d.isRestricted; $('device').append(option); }
});
$('device-save').onclick = () => run(async () => { await request('/api/spotify/device', { deviceId: $('device').value }); $('message').textContent = 'Zielgerät gemerkt. Die Wiedergabe wurde nicht verändert.'; });
$('policy-save').onclick = () => run(async () => { await request('/api/queue/policy', { preventConsecutiveDuplicates: $('duplicates').checked }); await status(); $('message').textContent = 'Warteschlangenschutz gespeichert.'; });
$('playback').onclick = () => run(async () => { $('playback-state').textContent = JSON.stringify(await request('/api/playback'), null, 2); });
$('history-refresh').onclick = () => run(loadHistory);
$('history-reset').onclick = () => run(async () => {
  if (!mayResetHistory || !historyEventId) return;
  if (!confirm('Neuen Abend beginnen? Die bisherigen Gespielt-Markierungen dieses Abends werden gelöscht. Warteschlange und Wiedergabe bleiben erhalten.')) return;
  const expectedEvent = historyEventId;
  $('history-reset').disabled = true;
  try { await request('/api/history/reset', { eventId: expectedEvent }); await status(); $('message').textContent = 'Neuer Abend begonnen. Die Gespielt-Markierungen wurden zurückgesetzt.'; }
  catch (cause) { await loadHistory(); throw cause; }
});
run(status);`;
