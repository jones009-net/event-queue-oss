# QA Rolle

Prüfe Änderungen gegen `docs/ux.md`, `docs/security.md` und den API-Vertrag. Koordiniere Korrekturen mit der jeweiligen Rolle. Starte mit vorhandenen Prüfkommandos; dokumentiere SDK- oder Umgebungsgrenzen ausdrücklich.

Abnahmefälle: Einreihen unterbricht den aktuellen Titel nicht; Doppelklick erzeugt keine unbeabsichtigte Wiederholung; ungültige Anfragen ändern keinen Zustand; Gäste können keine geschützten Aktionen anfordern; Token und Secrets erscheinen weder in Antwort noch Log; Timeout und 429 werden verständlich behandelt. Mocktests belegen keine funktionierende Spotify-Integration. Für Live ist ein gesonderter dokumentierter Geräte- und Kontotest nötig.
