# Optional Spotify Web API setup

The default demo needs no Spotify account and plays no audio. To enable the official integration, create and control your own Spotify developer application. Follow the provider's current [Web API documentation](https://developer.spotify.com/documentation/web-api) and [PKCE flow](https://developer.spotify.com/documentation/web-api/tutorials/code-pkce-flow).

1. Install dependencies and start the local API.
2. Register the exact redirect URI `http://127.0.0.1:8787/auth/spotify/callback` for the default port. If changing `PORT`, use the matching loopback URI.
3. Open `http://127.0.0.1:8787/organizer` locally and enter the application's public 32-character client ID.
4. Complete the provider's own sign-in/consent flow. Never enter a client secret or provider password in a project file or chat.

The public client ID is stored in ignored `.local/spotify.json`; it is not included in the release. Tokens remain in the Node process memory. A restart requires sign-in again. Setting `PROVIDER_MODE=demo` explicitly keeps the fictional demo; setting `PROVIDER_MODE=spotify` requires configuration. `SPOTIFY_CLIENT_ID` may be used for local process configuration.

Normal guest requests use the official queue-add operation. The official integration does not implement arbitrary native queue reordering/removal, unrestricted radio playback or a modified desktop client. Use the unsent [planning list](queue-planning.md) for arranging requests before sending. Provider account requirements, quotas and content restrictions may change; an API permission or a successful local test is not a grant for public/commercial playback.
