import 'track.dart';

class PlaylistSummary {
  const PlaylistSummary({
    required this.id,
    required this.name,
    required this.owner,
    this.trackCount,
    this.imageUrl,
    this.spotifyUrl,
  });

  final String id;
  final String name;
  final String owner;
  final int? trackCount;
  final String? imageUrl;
  final String? spotifyUrl;

  factory PlaylistSummary.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final owner = json['owner'];
    final count = json['trackCount'];
    if (id is! String ||
        id.isEmpty ||
        id.length > 100 ||
        name is! String ||
        owner is! String ||
        (count != null && (count is! int || count < 0))) {
      throw const FormatException('Invalid playlist');
    }
    String? safeUrl(Object? value, Set<String> hosts) {
      if (value == null) return null;
      final uri = value is String ? Uri.tryParse(value) : null;
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          !hosts.contains(uri.host)) {
        throw const FormatException('Invalid playlist URL');
      }
      return uri.toString();
    }

    return PlaylistSummary(
      id: id,
      name: name,
      owner: owner,
      trackCount: count as int?,
      imageUrl: safeUrl(json['imageUrl'], {
        'i.scdn.co',
        'mosaic.scdn.co',
        'image-cdn-ak.spotifycdn.com',
        'image-cdn-fa.spotifycdn.com',
      }),
      spotifyUrl: safeUrl(json['spotifyUrl'], {'open.spotify.com'}),
    );
  }
}

class PlaylistPage {
  PlaylistPage({required List<PlaylistSummary> items, this.nextOffset})
    : items = List.unmodifiable(items);
  final List<PlaylistSummary> items;
  final int? nextOffset;
}

class PlaylistTracksPage {
  PlaylistTracksPage({required List<Track> items, this.nextOffset})
    : items = List.unmodifiable(items);
  final List<Track> items;
  final int? nextOffset;
}
