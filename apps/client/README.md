# Flutter client

A shared German-language queue interface for native Windows and the browser. It uses the local Node API; it never stores provider secrets. The default demo is clearly labeled and uses fictional data. Android and iOS native projects are not included.

From this directory run `flutter pub get`, `flutter analyze` and `flutter test`. Use `flutter build web` or `flutter build windows` for a release build. The root PowerShell scripts provide equivalent Windows build entry points.

The browser uses its own page origin. Native Windows defaults to `http://127.0.0.1:8787`; an alternative may be supplied with `--dart-define=API_BASE_URL=...`. Do not expose the loopback API directly; follow [device setup](../../docs/device-setup.md) for optional private-LAN access.

The client distinguishes pending, confirmed and unknown requests and never retries uncertain queue writes automatically. Optional generic queue capabilities are contract-tested; this release has no bundled native Spotify adapter. See [architecture](../../docs/architecture.md), [security](../../docs/security.md) and the [API contract](../../packages/contracts/README.md).
