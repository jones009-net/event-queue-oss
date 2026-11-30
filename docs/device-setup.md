# Device setup

## Local browser

Install Node.js 22+ and Flutter with Dart 3.13+. Run `npm ci --prefix services/api`, then build the Flutter web client from `apps/client` with `flutter pub get` and `flutter build web`. From the repository root run `node scripts/start-web.mjs`, or on Windows use `npm run build:web` followed by `Start-Event-Q-Web.cmd`.

The client and API are served from the same loopback address, normally `http://127.0.0.1:8787`. Keep the process running; Ctrl+C stops the service it started. A compatible already-running Event Queue API is reused and is not replaced or killed.

## Native Windows

Install Flutter's Windows build prerequisites. From the root run `npm run build:windows`, then `Start-Event-Q.cmd`. The full Flutter release directory is required, not just its `.exe`. An optional portable-package script can bundle an existing Windows/web build, Node runtime and the Windows window helper. Packaging never includes local account state.

## Phone or tablet browser

A loopback address on the tablet points to the tablet, not the Windows playback computer. A second device requires the explicitly configured private-LAN HTTPS gateway. Follow [LAN setup](lan-setup.md); device certificate trust, firewall reachability and real-device flows must be tested on the user's own hardware. Native iOS/Android project scaffolding is not included.

## Optional window helper

The optional `integrations/windows-guard` helper can restrict windows of the installed Spotify application in the logged-in Windows session after organizer authorization. It is not an operating-system kiosk or security boundary and does not stop browser players, media keys or other devices. It never changes Windows sign-in credentials. See its [technical documentation](../integrations/windows-guard/README.md).
