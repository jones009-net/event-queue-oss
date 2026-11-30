# Playlists and radio

Search or browse available provider playlists, open a playlist and request individual tracks. Playlist search and lookup use fixed provider routes and validated identifiers. The local library records only the user's chosen visible playlist links; it does not follow/unfollow them on Spotify.

The demo uses fictional playlists and tracks. Spotify results depend on the authenticated account and the provider's current API permissions and restrictions. Missing or inaccessible playlists are shown as errors and are not replaced with invented contents.

Song-radio functionality is capability-dependent. The included official Spotify Web API does not provide the former experimental native desktop radio integration. The interface must display an unsupported/error result where the provider cannot satisfy it; it must not start playback or silently open a different player.

Local selections are generated in ignored `.local/playlist-library.json`; they are not bundled with source or release artifacts.
