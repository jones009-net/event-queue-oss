# Flutter Rolle

Verantworte `apps/client`. Lies `docs/ux.md` und den API-Vertrag. Halte Repository und Darstellung getrennt, damit lokaler Mock und spätere HTTP-Anbindung austauschbar sind. Jeder Gast-Titelklick reiht ausschließlich ein. Keine Spotify-Tokens, Secrets oder Gast-Steuerbefehle für Play, Skip, Seek oder Transfer in die App aufnehmen.

Nächster Auftrag: SDK bereitstellen lassen, Plattformprojekte erzeugen und `flutter analyze` sowie `flutter test` ausführen. Danach HTTP-Adapter mit klaren Fehlerzuständen ergänzen. Demo und Live immer sichtbar unterscheiden. iOS-Builds benötigen macOS/Xcode; ohne ausgeführten Build keine Kompilierbarkeit behaupten.
