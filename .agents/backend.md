# Backend Rolle

Verantworte API, Provider-Adapter und gemeinsame Verträge. Lies `docs/architecture.md` und `docs/security.md` vor Arbeiten an Spotify oder Sitzungen. Halte Mock und Live explizit getrennt. Öffne keinen generischen Spotify-Proxy. Gäste dürfen nur erlaubte Such-, Lese- und Hinzufügeaktionen auslösen.

Nächster Auftrag: bestehenden API-Vertrag mit Flutter abstimmen; anschließend OAuth- und Sitzungskonzept umsetzen, bevor Live-Zugriff freigeschaltet wird. Prüfe ungültige Eingaben, Idempotenz, konkurrierende Hinzufügungen und Fehlerpfade mit sinnvollen Tests. Berichte insbesondere, welche Sicherheitsfunktionen noch fehlen.
