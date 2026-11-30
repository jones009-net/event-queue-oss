# Event Queue

A local music request queue with a Flutter interface for Windows and the web, backed by a Node.js API. Guests can search and request tracks without gaining playback controls. The built-in demo uses fictional tracks and needs no account.

## Features

- Search, playlists and a shared request queue.
- Consecutive-duplicate protection and explicit handling of uncertain submissions.
- A separate planning list with reorder controls before requests are sent.
- Played-track history and a locally managed playlist library.
- Server-sent queue updates, optional organizer protection and a separately enabled HTTPS gateway for a private LAN.
- Optional integration with the official Spotify Web API using the user's own developer application and OAuth with PKCE.

This source release includes no modification of the Spotify desktop client, no native Spotify queue adapter and no bundled credentials. Official Web API limitations still apply: actual Spotify queue entries cannot be freely reordered or removed through this integration. The planning list operates only on requests that have not yet been sent. Android and iOS native builds are not included; tablet-browser use requires separate testing and setup.

## Quick start

Requirements: Node.js 22 or newer and a compatible Flutter SDK (Dart 3.13 or newer). For a native Windows build, install the Flutter Windows C++/CMake prerequisites.

```sh
npm ci --prefix services/api
npm run dev:api
```

This starts a loopback-only API at `http://127.0.0.1:8787`. Without a local Spotify client ID it is explicitly in demo mode and plays no audio.

In a second terminal, build and serve the interface:

```sh
npm run build:web
npm run demo:web
```

The build scripts use PowerShell; on other platforms use `flutter build web` from `apps/client`, then `node scripts/start-web.mjs` from the repository root. Open the printed local address. `Start-Event-Q-Web.cmd` provides the Windows browser launcher after the web build exists.

For the Windows client, run `npm run build:windows` and then `Start-Event-Q.cmd` or `npm run demo:windows`. The API and client share a single queue. See [device setup](docs/device-setup.md).

## Optional Spotify connection

Use your own Spotify developer app. Configure its loopback redirect URI as described in [Spotify setup](docs/spotify-setup.md), then open `/organizer` locally. Never put a client secret, password or token in source code. This release does not include or modify Spotify itself. Access, account eligibility, quota and branding requirements are controlled by Spotify; this release does not claim approval or unrestricted public/commercial use.

## Development

```sh
npm test
npm run test:all
cd apps/client
flutter pub get
flutter analyze
flutter test
```

Tests use fixtures and mocks; they do not authenticate a real account or play music. `npm run test:windows` is a separate native integration check requiring an interactive Windows session. Existing live-test results from a private workstation are deliberately not part of this release; validate the build and optional provider on your own setup.

## Documentation

- [Architecture and provider capabilities](docs/architecture.md)
- [Device setup](docs/device-setup.md)
- [Security and local data](docs/security.md)
- [Spotify setup](docs/spotify-setup.md)
- [Private-LAN gateway](docs/lan-setup.md)
- [Planning queue](docs/queue-planning.md)
- [Playlists and radio](docs/playlists-and-radio.md)
- [API contract](packages/contracts/README.md)

## Maintainer and contribution history

[Jones-009](https://github.com/Jones-009) and
[jones009-net](https://github.com/jones009-net) are operated by the same maintainer.
See [MAINTAINERS.md](MAINTAINERS.md) for the account declaration and earlier
public diagnostic work.

## License

Original project code and original geometric application icons are licensed under [MIT](LICENSE). External packages, SDK components, fonts and runtime libraries retain their own licenses; see [third-party notices](THIRD_PARTY_NOTICES.md). Service-provided metadata and artwork are not covered by the project's license.
