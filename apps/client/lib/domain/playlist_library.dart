import 'playlist.dart';

final _playlistId = RegExp(r'^[A-Za-z0-9]{22}$');

/// Extracts an ID only; no pasted URL is opened or fetched by the client.
String playlistIdFromReference(String reference, {bool allowDemo = false}) {
  final value = reference.trim();
  if (_playlistId.hasMatch(value) ||
      allowDemo && RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(value)) {
    return value;
  }
  final uriMatch = RegExp(r'^spotify:playlist:([A-Za-z0-9]{22})$')
      .firstMatch(value);
  if (uriMatch != null) return uriMatch.group(1)!;
  final uri = Uri.tryParse(value);
  if (uri != null &&
      uri.scheme == 'https' &&
      uri.host == 'open.spotify.com' &&
      uri.userInfo.isEmpty &&
      (!uri.hasPort || uri.port == 443) &&
      !uri.hasFragment) {
    final path = uri.pathSegments;
    final start =
        path.length == 3 &&
            RegExp(r'^intl-[A-Za-z-]{2,10}$').hasMatch(path.first)
        ? 1
        : 0;
    if (path.length == start + 2 &&
        path[start] == 'playlist' &&
        _playlistId.hasMatch(path[start + 1])) {
      return path[start + 1];
    }
  }
  throw const FormatException(
    'Bitte einen vollständigen Spotify-Playlist-Link, eine Playlist-URI oder eine 22-stellige Playlist-ID eingeben.',
  );
}

class PlaylistLibrarySnapshot {
  PlaylistLibrarySnapshot({
    this.mode = 'demo',
    this.revision = '',
    this.canEdit = false,
    Set<String> hiddenIds = const {},
    List<PlaylistSummary> added = const [],
  }) : hiddenIds = Set.unmodifiable(hiddenIds),
       added = List.unmodifiable(added);
  final String mode;
  final String revision;
  final bool canEdit;
  final Set<String> hiddenIds;
  final List<PlaylistSummary> added;

  factory PlaylistLibrarySnapshot.fromJson(Map<String, dynamic> json) {
    final revision = json['revision'];
    final hidden = json['hiddenIds'];
    final added = json['added'];
    if (!['demo', 'spotify'].contains(json['mode']) ||
        revision is! String ||
        revision.isEmpty ||
        revision.length > 512 ||
        json['canEdit'] is! bool ||
        hidden is! List ||
        added is! List ||
        hidden.length > 2000 ||
        added.length > 500) {
      throw const FormatException('Invalid Event-Q library');
    }
    bool validId(String id) => json['mode'] == 'demo'
        ? RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(id)
        : _playlistId.hasMatch(id);
    final hiddenIds = <String>{};
    for (final id in hidden) {
      if (id is! String || !validId(id) || !hiddenIds.add(id)) {
        throw const FormatException('Invalid hidden playlist');
      }
    }
    final entries = <PlaylistSummary>[];
    final ids = <String>{};
    for (final item in added) {
      if (item is! Map<String, dynamic>) {
        throw const FormatException('Invalid added playlist');
      }
      final playlist = PlaylistSummary.fromJson(item);
      if (!validId(playlist.id) || !ids.add(playlist.id)) {
        throw const FormatException('Invalid added playlist ID');
      }
      entries.add(playlist);
    }
    return PlaylistLibrarySnapshot(
      mode: json['mode'] as String,
      revision: revision,
      canEdit: json['canEdit'] as bool,
      hiddenIds: hiddenIds,
      added: entries,
    );
  }
}
