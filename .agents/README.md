# Rollen für die Entwicklung

Diese Dateien sind dauerhafte Aufgabenbeschreibungen für zukünftige Agenten. Sie installieren oder starten keine Sub-Agents automatisch. Die aktuell gestarteten Agenten existieren nur in der laufenden Codex-Aufgabe.

| Rolle | Arbeitsbereich | Übergabe |
| --- | --- | --- |
| Backend | `services/api`, `packages/contracts` | [backend.md](backend.md) |
| Flutter | `apps/client` | [flutter.md](flutter.md) |
| UX | `docs/ux.md` | [ux.md](ux.md) |
| Qualität | Tests und Review über alle Module; Änderungen koordinieren | [qa.md](qa.md) |

Vor Änderungen Auftrag und aktuelle Dateien lesen. Gemeinsame Verträge zuerst abstimmen. Keine fremden Änderungen überschreiben. Jede Übergabe nennt geänderte Dateien, ausgeführte Prüfungen, nicht geprüfte Punkte und den nächsten konkreten Schritt. Keine Commits, Veröffentlichung oder neuen Cloud-Ressourcen ohne entsprechenden Auftrag. Niemals Secrets hinzufügen.
