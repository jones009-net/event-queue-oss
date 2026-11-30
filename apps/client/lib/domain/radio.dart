import 'track.dart';

/// A real, read-only Spotify radio selection returned by the local provider.
class RadioPage {
  RadioPage({
    required this.seedTrackId,
    required this.title,
    required List<Track> items,
    this.nextOffset,
    this.imageUrl,
    this.spotifyUrl,
    this.mode = 'spotify',
  }) : items = List.unmodifiable(items);
  final String mode;
  final String seedTrackId;
  final String title;
  final List<Track> items;
  final int? nextOffset;
  final String? imageUrl;
  final String? spotifyUrl;

  factory RadioPage.fromJson(
    Map<String, dynamic> json, {
    required String seedTrackId,
    required int offset,
  }) {
    final title = json['title'];
    final items = json['items'];
    final next = json['nextOffset'];
    if (!['spotify', 'demo'].contains(json['mode']) ||
        json['seedTrackId'] != seedTrackId ||
        title is! String ||
        title.trim().isEmpty ||
        title.length > 1000 ||
        items is! List ||
        !json.containsKey('nextOffset') ||
        next != null && (next is! int || next <= offset)) {
      throw const FormatException('Invalid radio selection');
    }
    String? url(Object? value, Set<String> hosts) {
      if (value == null) return null;
      final uri = value is String ? Uri.tryParse(value) : null;
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          !hosts.contains(uri.host)) {
        throw const FormatException('Invalid radio URL');
      }
      return uri.toString();
    }

    return RadioPage(
      mode: json['mode'] as String,
      seedTrackId: seedTrackId,
      title: title,
      items: items.map((item) {
        if (item is! Map<String, dynamic>) {
          throw const FormatException('Invalid radio track');
        }
        return Track.fromJson(item);
      }).toList(),
      nextOffset: next as int?,
      imageUrl: url(json['imageUrl'], {
        'i.scdn.co',
        'mosaic.scdn.co',
        'image-cdn-ak.spotifycdn.com',
        'image-cdn-fa.spotifycdn.com',
      }),
      spotifyUrl: url(json['spotifyUrl'], {'open.spotify.com'}),
    );
  }
}
