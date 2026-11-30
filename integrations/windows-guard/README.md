# Lokale Windows-Sperre für Spotify-Fenster

Dieser Helfer ergänzt den Passwortschutz des lokalen Event-Q-Servers. Er prüft selbst kein Veranstalterpasswort. Nur der vertrauenswürdige Node-Prozess darf nach erfolgreicher Passwortprüfung seine festen Befehle verwenden.

Der Helfer ist vorbereitet und mit nachgebildeten Fenstern geprüft. Eine bestätigte echte Schutz-/Audioprüfung muss separat dokumentiert werden. Er ist kein Windows-Kiosk und sperrt keine anderen Spotify-Geräte.

## Bauen und isoliert prüfen

```powershell
powershell -NoProfile -File scripts/build-windows-guard.ps1 -Test
node integrations/windows-guard/test-transport.mjs
```

Ausgabe: `integrations/windows-guard/build/EventQ.WindowGuard.exe`. Das Verzeichnis ist über die bestehende Build-Regel von Git ausgeschlossen. Verwendet wird der bereits vorhandene .NET-Framework-C#-Compiler; kein zusätzliches Paket wird installiert.

Nicht neu kompilieren, während dieser Helfer läuft. Vor einem Austausch muss der Veranstalter regulär entsperren und der vertrauenswürdige Controller anschließend `shutdown` senden. Spotify selbst wird dabei weder beendet noch neu gestartet.

`--self-test` führt ausschließlich das nachgebildete Fenstermodell aus. `--dry-run` verwendet ebenfalls ein Fake-Backend und einen gesonderten Pipe-/Mutex-Namensraum mit `-DRY-RUN`; damit erreicht ein Test niemals einen vorhandenen echten Broker.

## Start und Protokoll

```text
EventQ.WindowGuard.exe --config <absoluter Pfad zur privaten Konfiguration>
```

Konfiguration, beispielsweise in der ignorierten Datei `.local/window-guard.json`:

```json
{"pipeName":"EventQ-Guard-<GUID>","secret":"<mindestens 32 zufällige Bytes als Base64url>"}
```

Der Schlüssel ist ein interner Event-Q-Kopplungsschlüssel, kein Spotify-Zugang und kein Veranstalterpasswort. Er wird nicht als Argument oder in Antworten ausgegeben. Der Server muss diese Datei privat halten.

Der aufrufende Node-Prozess verwendet stdin/stdout als JSON-Zeilen. Er sendet **kein** hello und keinen Schlüssel über stdin. Jede gestartete Helferinstanz liest ihre Konfiguration und erledigt die interne Pipe-Anmeldung selbst. Nach erfolgreichem Start beziehungsweise Wiederverbinden folgt:

```json
{"type":"ready","protocol":1}
```

Anfragen enthalten genau `id` und `action`. Erlaubt sind ausschließlich `lock`, `unlock`, `status` und `shutdown`:

```json
{"id":"request-1","action":"status"}
```

Antwort:

```json
{"id":"request-1","ok":true,"value":{"locked":false,"protectedWindows":0,"available":true,"armed":false,"failures":0}}
```

Fehler enthalten einen festen Code und keine Prozess-, Fenster- oder Zugangsdaten:

```json
{"id":"request-1","ok":false,"error":{"code":"GUARD_LOCKED"}}
```

`failures > 0` bedeutet unvollständigen oder unbestätigten Schutz. Der Server darf diesen Zustand nicht als erfolgreich geschützten Modus darstellen. Prozessnamen oder Fensterkennungen sind keine erlaubten Anfrageparameter.

## Fenster und Wiederherstellung

Beim ersten Start ohne vorherige Aktivierung bleibt der Helfer **unarmed und entsperrt**. Erst `lock` aktiviert die Fenstersperre. Die Native-Implementierung berücksichtigt ausschließlich Prozesse mit:

- tatsächlich aufgelöstem EXE-Dateinamen `Spotify.exe`;
- derselben Windows-Benutzer-SID;
- derselben Windows-Sitzung.

Vor und nach jeder Änderung werden HWND, PID und Prozessstartzeit erneut geprüft. Neu übernommene Fenster müssen sichtbar sein. Unsichtbare Chromium- und Nachrichtenfenster werden nicht vorsorglich deaktiviert. Ein bereits übernommenes Fenster bleibt auch nach dem Verbergen identifizierbar.

Der Helfer deaktiviert und verbirgt die betreffenden Fenster. Er verwendet keine Playerbefehle, Prozessbeendigung, Spotify-Neustarts, Eingabe-Hooks, Konten, Registry- oder Richtlinienänderungen. Foreground-, Create-/Destroy- und Show-Ereignisse lösen gebündelte Abgleiche auf einem gemeinsamen UI-Thread aus. Es gibt keine dauernde Prozess- oder Fensterabfrageschleife.

Vor Fensteränderungen wird die vorherige Sichtbarkeit/Aktivierung atomar unter `<Konfigurationspfad>.receipts.json` gespeichert. Die Datei enthält nur Wiederherstellungsdaten und einen Aktivierungsmarker. Entsperren stellt ausschließlich erfasste Zustände wieder her; zuvor anderweitig deaktivierte Fenster werden nicht aktiviert. Ein anderer Prozess mit wiederverwendetem PID/HWND erhält keine Wiederherstellungsaktion.

Nach einer bereits erfolgten Aktivierung gilt:

- Verbindung oder stdin gehen verloren: Der Broker bleibt aktiv und sperrt wieder. Er beendet Spotify nicht.
- Ein neuer Node-Prozess startet dieselbe EXE: Diese Instanz verbindet sich als Proxy mit dem vorhandenen Broker. Die ursprünglichen Wiederherstellungsdaten bleiben erhalten.
- Der Broker selbst stürzt ab: Der nächste Start liest das Journal und beginnt geschützt. Ein gespeicherter Aktivierungsmarker bleibt auch während eines vorübergehend entsperrten Zustands erhalten.
- `shutdown` ist nur entsperrt erlaubt. Es entfernt den Aktivierungsmarker dauerhaft und beendet den Helfer geordnet.

Die Named Pipe und der Mutex sind auf die aktuelle SID/Sitzung beschränkt. Zusätzlich verlangt die Pipe den privaten Kopplungsschlüssel. Nur ein Controller wird gleichzeitig angenommen. Das Tray-Symbol bietet den Weg zur lokalen Einrichtung und Wiederherstellungshinweise, aber keinen Passwort-Bypass.

## Schutzgrenzen

Diese Sperre verhindert gewöhnliche Maus-/Tastaturbedienung der erfassten Spotify-Fenster einschließlich neu sichtbarer Mini-Player. Sie hält den Benutzer nicht innerhalb des Event-Q-Fensters fest. Der Event-Q-Client muss seinen eigenen passwortgeschützten Ausgang separat behandeln.

Windows-Medientasten, System-Mediensteuerung, Task-Manager, andere Connect-Geräte und Programme mit denselben Windows-Benutzerrechten bleiben außerhalb dieser Schutzgrenze. Ein absichtlich handelndes Programm desselben Benutzers kann den privaten Schlüssel lesen oder Windows-Funktionen direkt aufrufen. Für eine Betriebssystem-Sicherheitsgrenze wäre eine separate Windows-Kioskkonfiguration nötig.

Quellen: [EnableWindow und seine Zustandsprüfung](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-enablewindow), [WinEvent-Beobachtung](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwineventhook), [Prozesspfad lesen](https://learn.microsoft.com/en-us/windows/win32/api/winbase/nf-winbase-queryfullprocessimagenamew).
