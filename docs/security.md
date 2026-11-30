# Security and local data

## Trust boundary

The main API binds to loopback. Never expose it directly to the internet. The optional private-LAN gateway uses HTTPS, limited guest sessions, exact host/origin checks, revocation and fixed route allowlists. Organizer authorization, configuration and account sign-in remain local.

Spotify OAuth uses PKCE and server-held tokens. Guest clients do not receive provider tokens, passwords or owner cookies. Tokens are held in memory and are lost on restart. An organizer PIN or screen alone is not authorization; the server checks roles. An uncertain queue write is not retried automatically.

## Files generated during use

The ignored `.local/` directory can contain the user's public Spotify client ID, played-track history, playlist selections, duplicate policy, password verifiers, helper state and LAN certificates/configuration. These are local runtime data, not publication fixtures. Never commit or distribute `.local`, `.env`, logs, browser profile data, cookies, OAuth tokens, private certificates, build caches or recordings/screenshots containing real accounts.

Browser-side sessions and storage are not part of this repository. A clean source export does not export a browser session. If producing a distributable, build from a fresh checkout and use the packager's positive file list; inspect any added data or screenshots separately.

## Password and certificate boundaries

Event Queue's optional password authorizes only its local organizer/window-helper controls. Use a separate application password. The helper does not lock Windows or control every external Spotify client. A fixed PEM key in `services/api/test/lan-test-fixture.js` exists solely for isolated TLS tests and must never be used outside tests.

LAN certificate creation and firewall setup are explicit local administrator operations. Private keys and password verifiers must never be included in a source release or portable package. Real-device certificate trust and network behavior require independent acceptance testing.

## Optional service integration

This project is not affiliated with Spotify. Provider availability, quotas, user access and acceptable use are controlled by the provider. Service metadata and artwork remain third-party content. Review the provider's current documentation and terms before enabling or distributing that integration. The included release does not patch the desktop client.
