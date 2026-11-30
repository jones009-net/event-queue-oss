import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/playlist.dart';
import 'playlist_browser.dart';
import 'queue_controller.dart';

class PlaylistLibraryPanel extends StatefulWidget {
  const PlaylistLibraryPanel({
    super.key,
    required this.controller,
    required this.onOpen,
  });
  final QueueController controller;
  final void Function(PlaylistSummary) onOpen;
  @override
  State<PlaylistLibraryPanel> createState() => _PlaylistLibraryPanelState();
}

class _PlaylistLibraryPanelState extends State<PlaylistLibraryPanel> {
  late final TextEditingController _query = TextEditingController(
    text: widget.controller.playlistSearchQuery,
  );
  final _reference = TextEditingController();
  Timer? _debounce;
  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    _reference.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PlaylistLibraryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller.libraryView != LibraryView.search) {
      _debounce?.cancel();
    }
  }

  void _search(String value) {
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 300),
      () => unawaited(widget.controller.searchPlaylists(value)),
    );
  }

  Future<void> _addReference() async {
    final saved = await widget.controller.addPlaylistReference(_reference.text);
    if (mounted && saved) _reference.clear();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.controller;
    final managing = state.libraryView == LibraryView.manage;
    final all = state.allPlaylists;
    return Material(
      color: Colors.transparent,
      child: Padding(
        key: Key(managing ? 'library-manager-panel' : 'playlist-search-panel'),
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextButton.icon(
              key: const Key('close-library-view'),
              onPressed: state.closeLibraryView,
              icon: const Icon(Icons.arrow_back),
              label: const Text('Zur Musikauswahl'),
            ),
            const SizedBox(height: 10),
            Text(
              managing ? 'Playlists verwalten' : 'Playlists suchen',
              style: const TextStyle(fontSize: 27, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            const Text(
              'Wähle die Playlists für Event-Q. Die Auswahl gilt für alle Event-Q-Fenster auf diesem Wiedergaberechner.',
              style: TextStyle(color: Color(0xFFB3B3B3), fontSize: 12),
            ),
            const SizedBox(height: 8),
            const Text(
              'Hinzufügen und Ausblenden ändern nur die Event-Q-Anzeige. Spotify-Playlists und Wiedergabe bleiben unverändert.',
              style: TextStyle(color: Color(0xFFB3B3B3), fontSize: 12),
            ),
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  key: const Key('library-refresh'),
                  onPressed: state.libraryBusy
                      ? null
                      : () => unawaited(state.refreshLibrary()),
                  icon: const Icon(Icons.refresh),
                  label: const Text('Status neu laden'),
                ),
                TextButton.icon(
                  onPressed: managing
                      ? state.showPlaylistSearch
                      : state.showLibraryManager,
                  icon: Icon(managing ? Icons.search : Icons.tune),
                  label: Text(
                    managing ? 'Playlists suchen' : 'Sichtbarkeit verwalten',
                  ),
                ),
              ],
            ),
            if (state.refreshingLibrary || state.libraryBusy)
              const LinearProgressIndicator(),
            if (state.libraryError case final String error) _notice(error),
            if (state.libraryNotice case final String notice)
              Semantics(
                liveRegion: true,
                child: _notice(notice, key: const Key('library-notice')),
              ),
            if (!state.canEditLibrary &&
                !state.refreshingLibrary &&
                !state.libraryBusy &&
                state.libraryError == null)
              _notice(
                'Die Bibliothek kann derzeit nicht bearbeitet werden. Lade den Status erneut, sobald die lokale Verbindung bereit ist.',
              ),
            const SizedBox(height: 16),
            TextField(
              key: const Key('playlist-link-input'),
              controller: _reference,
              maxLength: 1000,
              keyboardType: TextInputType.url,
              onSubmitted: state.canEditLibrary
                  ? (_) => unawaited(_addReference())
                  : null,
              decoration: const InputDecoration(
                labelText: 'Spotify-Playlist-Link, URI oder ID',
                hintText: 'https://open.spotify.com/playlist/…',
                border: OutlineInputBorder(),
                counterText: '',
              ),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('add-playlist-link'),
              onPressed: state.canEditLibrary
                  ? () => unawaited(_addReference())
                  : null,
              icon: const Icon(Icons.add_link),
              label: const Text('Link hinzufügen'),
            ),
            const SizedBox(height: 22),
            if (managing) ...[
              const Text(
                'In Bibliothek und Startansicht anzeigen',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              if (all.isEmpty && !state.loadingPlaylists)
                const Text('Noch keine Playlists geladen.'),
              for (final playlist in all)
                SwitchListTile(
                  key: Key('library-visibility-${playlist.id}'),
                  contentPadding: EdgeInsets.zero,
                  secondary: PlaylistCover(playlist: playlist, size: 42),
                  title: Text(
                    playlist.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    playlist.owner,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  value: state.isPlaylistVisible(playlist.id),
                  onChanged: state.canEditLibrary
                      ? (visible) => unawaited(
                          state.setPlaylistVisibility(playlist.id, visible),
                        )
                      : null,
                ),
              for (final id in state.hiddenPlaylistsWithoutMetadata)
                SwitchListTile(
                  key: Key('library-visibility-$id'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Ausgeblendete Playlist'),
                  subtitle: Text(id),
                  value: false,
                  onChanged: state.canEditLibrary
                      ? (visible) =>
                            unawaited(state.setPlaylistVisibility(id, visible))
                      : null,
                ),
              if (state.loadingPlaylists) const LinearProgressIndicator(),
              if (state.playlistsError case final String error) _notice(error),
              if (state.nextPlaylistsOffset != null)
                TextButton(
                  key: const Key('manager-more-playlists'),
                  onPressed: state.loadingPlaylists
                      ? null
                      : () => unawaited(state.loadPlaylists(more: true)),
                  child: const Text('Weitere Playlists laden'),
                ),
            ] else ...[
              TextField(
                key: const Key('playlist-search-input'),
                controller: _query,
                maxLength: 100,
                onChanged: _search,
                onSubmitted: (value) {
                  _debounce?.cancel();
                  unawaited(state.searchPlaylists(value));
                },
                decoration: const InputDecoration(
                  labelText: 'Playlist suchen',
                  prefixIcon: Icon(Icons.search),
                  border: OutlineInputBorder(),
                  counterText: '',
                ),
              ),
              const SizedBox(height: 10),
              if (state.searchingPlaylists) const LinearProgressIndicator(),
              if (state.playlistSearchError case final String error) ...[
                _notice(error),
                TextButton(
                  onPressed: () =>
                      unawaited(state.searchPlaylists(_query.text)),
                  child: const Text('Erneut suchen'),
                ),
              ],
              if (!state.searchingPlaylists &&
                  state.playlistSearchError == null &&
                  state.playlistSearchResults.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Text(
                    state.playlistSearchQuery.isEmpty
                        ? 'Suche nach einer Playlist oder füge oben ihren Spotify-Link ein.'
                        : 'Keine Playlists gefunden.',
                  ),
                ),
              for (final playlist in state.playlistSearchResults)
                _searchResult(playlist),
              if (state.nextPlaylistSearchOffset != null)
                TextButton(
                  key: const Key('more-playlist-search'),
                  onPressed: state.searchingPlaylists
                      ? null
                      : () => unawaited(
                          state.searchPlaylists(
                            state.playlistSearchQuery,
                            more: true,
                          ),
                        ),
                  child: const Text('Mehr Suchergebnisse laden'),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _searchResult(PlaylistSummary playlist) {
    final state = widget.controller;
    final present = state.containsPlaylist(playlist.id);
    final visible = present && state.isPlaylistVisible(playlist.id);
    return Card(
      key: Key('playlist-result-${playlist.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                PlaylistCover(playlist: playlist, size: 54),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        playlist.name,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                      Text(
                        playlist.owner,
                        style: const TextStyle(
                          color: Color(0xFFB3B3B3),
                          fontSize: 12,
                        ),
                      ),
                      if (playlist.trackCount != null)
                        Text(
                          '${playlist.trackCount} Titel',
                          style: const TextStyle(
                            color: Color(0xFFB3B3B3),
                            fontSize: 12,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  key: Key('open-playlist-result-${playlist.id}'),
                  onPressed: () => widget.onOpen(playlist),
                  icon: const Icon(Icons.folder_open),
                  label: const Text('Öffnen'),
                ),
                OutlinedButton.icon(
                  key: Key('add-playlist-result-${playlist.id}'),
                  onPressed: state.canEditLibrary && !visible
                      ? () => unawaited(state.addPlaylistReference(playlist.id))
                      : null,
                  icon: Icon(visible ? Icons.check : Icons.playlist_add),
                  label: Text(
                    visible
                        ? 'In Bibliothek'
                        : present
                        ? 'Einblenden'
                        : 'Zur Bibliothek',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _notice(String value, {Key? key}) => Padding(
    key: key,
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Text(
      value,
      style: const TextStyle(color: Color(0xFFFFD180), fontSize: 12),
    ),
  );
}
