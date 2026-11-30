# Third-party notices

The MIT license in this repository covers original Event Queue code and the original geometric queue icons. It does not replace any dependency or service license.

- The Node API uses `qrcode-generator`; its package license is MIT (see `services/api/package-lock.json` and the dependency's license file).
- Flutter, Dart, the Flutter-generated Windows platform scaffolding, the `material_ui`, `http`, `url_launcher` and other transitive packages retain their own license notices. A Flutter release includes its generated license registry; retain those notices when redistributing binaries.
- A portable Windows package may contain Node.js and DLLs; retain the matching Node license and third-party notices. The packaging script copies the matching runtime license.
- System fonts are requested by family name and are not copied into this repository.
- Spotify is a third-party service and trademark. No Spotify logo, desktop client, account session or album-cover files are bundled. Metadata and artwork fetched at runtime remain the rights holders' content and are outside this repository's MIT grant.

Do not add externally sourced assets or binary runtimes without retaining their applicable notices. The source release does not include dependency caches, compiled binaries or private runtime configuration.
