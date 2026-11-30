# API contract

The local API uses UTF-8 JSON. The default base is `http://127.0.0.1:8787`; `mode` is `demo` or `spotify` and must remain visible in the interface. The optional HTTPS gateway exposes only its fixed guest-route allowlist and never makes organizer setup public.

## Guest endpoints

| Method | Path | Purpose |
| --- | --- | --- |
| GET | `/health` | Runtime status and explicit provider mode |
| GET | `/api/connection` | Public connection/owner state, not credentials |
| GET | `/api/tracks?q=...` | Search validated tracks |
| GET | `/api/playlists?offset=0` | Playlist page |
| GET | `/api/playlists/search?q=...&offset=0` | Search playlist metadata |
| GET | `/api/playlists/:id/tracks?offset=0` | Playlist tracks |
| GET | `/api/tracks/:id/radio?offset=0` | Optional provider capability; 501 when unsupported |
| GET | `/api/queue` | Current track and queued entries |
| POST | `/api/queue` | Request one track with `Idempotency-Key` and `{trackId}` |
| GET | `/api/queue/events` | Server-sent invalidation events |
| GET | `/api/playback` | Passive progress information; no seek/playback controls |
| GET | `/api/history` | Played-track annotations |
| GET | `/api/library` | Locally selected visible playlist links |
| GET | `/api/queue/policy` | Consecutive-duplicate policy |
| GET | `/api/plan` | Unsent session planning list |
| POST | `/api/plan` | Plan a track |
| POST | `/api/plan/move`, `/api/plan/remove`, `/api/plan/send` | Explicit revision-checked planning actions |

A normal request only appends to the queue. It must not start, pause, skip, seek or transfer playback. Repeated identical request IDs replay a confirmed response; conflicting reuse fails. A lost or ambiguous write is marked `deliveryUnknown` and must not be retried blindly. The client keeps pending, confirmed, failed and unknown states separate.

Consecutive duplicates can be blocked (A -> A), while A -> B -> A remains possible. Planning reorders only unsent requests. Planning state is session-only; persistent local history/library/policy files are ignored runtime data.

## Organizer endpoints

`/organizer`, `/auth/spotify/start` and `/auth/spotify/callback` provide local OAuth/PKCE setup. `/api/spotify/config`, `/api/spotify/disconnect` and `/api/spotify/device` are explicit organizer mutations; `/api/spotify/devices` lists available devices. These are not guest playback controls. Owner cookies, exact origin checks and server-side authorization apply.

`/protection` and `/api/protection` describe the optional application password/window-helper state. `/api/protection/setup`, `/api/protection/lock` and `/api/protection/unlock` use the application's own password, not a provider or Windows password. Password verifiers and helper keys are never returned. This helper is not an OS kiosk and does not protect other devices or media controls.

`/network`, `/api/lan` and `/api/lan/certificate` provide local gateway management. `/api/lan/enable`, `/api/lan/disable`, `/api/lan/pair` and `/api/lan/revoke` require local organizer authorization. Pairing is one-time and guest sessions expire or can be revoked. No organizer cookies, provider tokens or arbitrary upstream URLs are passed through the gateway.

`/api/history/reset`, `/api/queue/policy` mutations and `/api/library/add`, `/api/library/visibility`, `/api/library/remove` enforce organizer rights. Library changes affect only local display choices, not provider follows.

## Optional native-provider contract

The API/client regression fixtures support a generic `queueSource:"native-queue"` with occurrence IDs, observed revisions and `capabilities:{source,reorder,remove}`. Such a provider may implement `/api/queue/move` with `{entryId,beforeId,revision}` or `/api/queue/remove` with `{entryId,revision}`. Unsupported capabilities fail instead of pretending success. Requests use idempotency keys, stale revisions fail, and uncertain results are not automatically repeated. In this mode the separate planning list is disabled with `409 NATIVE_QUEUE_ONLY`.

No such native provider, desktop-client patch or installer is bundled in this release. Included runtimes are the fictional demo and the official Spotify Web API. The latter cannot freely reorder/remove native Spotify queue entries. See [architecture](../../docs/architecture.md), [security](../../docs/security.md) and [setup](../../docs/spotify-setup.md).
