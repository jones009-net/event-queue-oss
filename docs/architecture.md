# Architecture

The Flutter client in `apps/client` talks to the local Node API in `services/api`. The client is the same for web and native Windows. Web builds use their own origin; native Windows uses loopback unless `API_BASE_URL` is explicitly supplied at build time.

The default runtime selects fictional demo data when no Spotify configuration exists. Configuring the user's own client ID enables the official Spotify Web API with server-side OAuth/PKCE. Credentials never belong in guest clients. Each normal guest click adds to the request queue; it must not start, pause, skip, seek or transfer playback.

The API and Flutter contract retain optional generic provider capabilities for occurrence-based native queues. They are covered by fixture tests, but no native provider or desktop-client modification is bundled in this release. The included demo and Spotify Web API use the separate unsent planning list.

Queue mutations use request identifiers, revisions where supported and conservative handling of ambiguous results. Do not automatically retry writes after losing a response. Server-sent events carry invalidation notifications instead of continuously polling the full queue.

The optional private-LAN HTTPS gateway is separate from the loopback API. It exposes only allowlisted guest operations, not organizer setup. See [security](security.md) and [LAN setup](lan-setup.md).
