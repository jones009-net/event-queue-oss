# Event Queue development

Read README.md and docs before changes. Keep changes inside this repository.

## Product invariants

- Guest track selection only adds to the queue. Never start, skip, seek, pause or transfer playback as a side effect.
- Demo mode is clearly labeled. Do not claim Spotify integration or authentication is implemented until it is tested.
- Spotify access and refresh tokens belong only in the trusted server layer, never in guest clients or git.
- An organizer PIN screen alone is not authorization. Enforce future roles on the server.
- Do not retry ambiguous Spotify queue mutations automatically. Distinguish pending, confirmed and unknown results.
- External Spotify clients cannot be locked through this application.

## Ownership and agents

Role handoff instructions live in .agents/. These documents are reusable task guidance, not installed background services. Delegate nonoverlapping files and integrate changes before reporting completion.

## Verification

Run npm test for API changes. When Flutter SDK is available, run flutter pub get, flutter analyze and flutter test in apps/client. State checks that could not run. Keep mock contract and client behavior aligned; do not substitute mock success for live verification.
