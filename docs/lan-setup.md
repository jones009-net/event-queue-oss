# Optional private-LAN HTTPS gateway

The API and organizer pages remain on `127.0.0.1:8787`. To give tablets access, the Windows playback computer can explicitly enable a separate HTTPS guest gateway on a selected private physical adapter, normally port 8788. No public server or router port forwarding is required.

After local organizer authorization, open `/network` on the playback computer. Use the provided configuration flow for certificate creation, one-time pairing links/QR codes, session expiry and revocation. The user must independently install/trust the generated local CA on each device. The firewall script requires an explicit administrator/UAC step and changes only the application's selected private-network rule.

Do not copy the generated CA private key, certificates, paired cookies or `.local` state into a release. Only guest search/read/queue operations are available through the gateway. Owner/OAuth setup, protection management and network administration are excluded. The main API is never turned into a general public HTTP proxy.

Automated loopback TLS tests exercise allowlists, origin/host checks, pairing, expiry and revocation with synthetic addresses. They do not prove real-device trust, Wi-Fi reachability, standby behavior or uninterrupted audio. Validate these on the intended device combination before use.
