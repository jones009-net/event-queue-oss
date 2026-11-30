# Local API

Node.js 22+ service supporting the fictional demo and optional official Spotify Web API. Run `npm ci` and `npm start` from this directory, or use the root scripts. `npm test` runs the Node regression suite without signing in to a real provider.

The default port is 8787 and the listener is loopback-only. `PORT`, `PROVIDER_MODE`, `SPOTIFY_CLIENT_ID` and `WEB_DIRECTORY` configure the local process. No account configuration is bundled. The ignored `.local` directory holds local runtime state; tokens remain in memory.

Guest operations include validated search/read/queue requests. Requests must not start, pause, skip, seek or transfer playback. Writes use request IDs and explicit uncertainty. Organizer and optional LAN operations enforce server-side roles and origin/host constraints. No native Spotify desktop modification is included.

See [security](../../docs/security.md), [Spotify setup](../../docs/spotify-setup.md), [LAN setup](../../docs/lan-setup.md) and the [contract](../../packages/contracts/README.md).
