import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/playlist.dart';
import 'queue_controller.dart';

/// The library and the home grid browse the same real playlist collection.
/// Scrolling belongs to their surrounding panel, never a shared controller.
class PlaylistBrowser extends StatelessWidget {
  const PlaylistBrowser({
    super.key,
    required this.controller,
    required this.onSelected,
    this.library = false,
    this.onSearchPlaylists,
    this.onManagePlaylists,
  });

  final QueueController controller;
  final void Function(PlaylistSummary) onSelected;
  final bool library;
  final VoidCallback? onSearchPlaylists;
  final VoidCallback? onManagePlaylists;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      if (!library) ...[
        Row(
          children: [
            const Expanded(
              child: Text(
                'Deine Playlists',
                style: TextStyle(fontSize: 23, fontWeight: FontWeight.w800),
              ),
            ),
            IconButton(
              tooltip: 'Playlists neu laden',
              onPressed: controller.loadingPlaylists
                  ? null
                  : () => unawaited(controller.loadPlaylists()),
              icon: const Icon(Icons.refresh, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          children: [
            TextButton.icon(
              key: const Key('home-playlist-search'),
              onPressed: onSearchPlaylists ?? controller.showPlaylistSearch,
              icon: const Icon(Icons.search, size: 18),
              label: const Text('Playlists suchen'),
            ),
            TextButton.icon(
              key: const Key('home-library-manager'),
              onPressed: onManagePlaylists ?? controller.showLibraryManager,
              icon: const Icon(Icons.tune, size: 18),
              label: const Text('Playlists verwalten'),
            ),
          ],
        ),
        const SizedBox(height: 12),
      ],
      if (controller.libraryError case final String message)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Text(
            message,
            style: const TextStyle(color: Color(0xFFFFD180), fontSize: 12),
          ),
        ),
      if (controller.loadingPlaylists)
        const LinearProgressIndicator(color: Color(0xFF70E5BC)),
      if (controller.playlistsError case final String message)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            message,
            style: const TextStyle(color: Color(0xFFFFD180), fontSize: 12),
          ),
        ),
      if (!controller.loadingPlaylists &&
          controller.playlistsError == null &&
          controller.visiblePlaylists.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 16),
          child: Text(
            'Keine sichtbaren Playlists. Suche nach einer Playlist oder ändere die Auswahl unter „Playlists verwalten“.',
            style: TextStyle(color: Color(0xFFB3B3B3), fontSize: 12),
          ),
        ),
      if (library)
        for (final playlist in controller.visiblePlaylists)
          _libraryRow(playlist)
      else
        LayoutBuilder(
          builder: (context, constraints) {
            final columns = constraints.maxWidth >= 460 ? 2 : 1;
            final width = (constraints.maxWidth - (columns - 1) * 8) / columns;
            return Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final playlist in controller.visiblePlaylists)
                  SizedBox(width: width, child: _tile(playlist)),
              ],
            );
          },
        ),
      if (controller.nextPlaylistsOffset != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: TextButton(
            key: Key(library ? 'library-more-playlists' : 'more-playlists'),
            onPressed: controller.loadingPlaylists
                ? null
                : () => unawaited(controller.loadPlaylists(more: true)),
            child: const Text('Mehr Playlists laden'),
          ),
        ),
    ],
  );

  Widget _libraryRow(PlaylistSummary playlist) => Material(
    color: controller.selectedPlaylist?.id == playlist.id
        ? const Color(0xFF303030)
        : Colors.transparent,
    borderRadius: BorderRadius.circular(5),
    child: InkWell(
      key: Key('library-playlist-${playlist.id}'),
      borderRadius: BorderRadius.circular(5),
      onTap: () => onSelected(playlist),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            PlaylistCover(playlist: playlist, size: 48),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                      color: controller.selectedPlaylist?.id == playlist.id
                          ? const Color(0xFF70E5BC)
                          : Colors.white,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    'Playlist${playlist.owner.isEmpty ? '' : ' · ${playlist.owner}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFFB3B3B3),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _tile(PlaylistSummary playlist) => Material(
    color: const Color(0xFF292929),
    borderRadius: BorderRadius.circular(5),
    child: InkWell(
      key: Key('playlist-${playlist.id}'),
      borderRadius: BorderRadius.circular(5),
      onTap: () => onSelected(playlist),
      child: Row(
        children: [
          PlaylistCover(playlist: playlist, size: 64),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.only(right: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  if (playlist.owner.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      playlist.owner,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Color(0xFFB3B3B3),
                        fontSize: 11,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class PlaylistCover extends StatelessWidget {
  const PlaylistCover({super.key, required this.playlist, required this.size});
  final PlaylistSummary playlist;
  final double size;
  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(size > 100 ? 8 : 4),
    child: playlist.imageUrl == null
        ? _placeholder()
        : Image.network(
            playlist.imageUrl!,
            width: size,
            height: size,
            fit: BoxFit.contain,
            errorBuilder: (_, error, stack) => _placeholder(),
          ),
  );

  Widget _placeholder() => Container(
    width: size,
    height: size,
    decoration: const BoxDecoration(
      gradient: LinearGradient(
        colors: [Color(0xFF3A4C53), Color(0xFF20272D)],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
    ),
    child: Icon(
      Icons.library_music_outlined,
      color: const Color(0xFFB3C7C4),
      size: size * 0.45,
    ),
  );
}
