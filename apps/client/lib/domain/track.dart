class Track {
  const Track({
    required this.id,
    required this.title,
    required this.artist,
    required this.durationMs,
    this.spotifyUrl,
    this.imageUrl,
    this.album,
  });
  final String id;
  final String title;
  final String artist;
  final int durationMs;
  final String? spotifyUrl;
  final String? imageUrl;
  final String? album;
  String get duration {
    final seconds = durationMs ~/ 1000;
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  factory Track.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final title = json['title'];
    final artist = json['artist'];
    final duration = json['durationMs'];
    if (id is! String ||
        id.isEmpty ||
        title is! String ||
        artist is! String ||
        duration is! int ||
        duration < 0) {
      throw const FormatException('Invalid track');
    }
    final album = json['album'];
    if (album != null &&
        (album is! String || album.trim().isEmpty || album.length > 1000)) {
      throw const FormatException('Invalid album');
    }
    String? validUrl(Object? value, Set<String> hosts) {
      if (value == null) return null;
      final uri = value is String ? Uri.tryParse(value) : null;
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.userInfo.isNotEmpty ||
          !hosts.contains(uri.host)) {
        throw const FormatException('Invalid Spotify URL');
      }
      return uri.toString();
    }

    return Track(
      id: id,
      title: title,
      artist: artist,
      durationMs: duration,
      album: album as String?,
      spotifyUrl: validUrl(json['spotifyUrl'], {'open.spotify.com'}),
      imageUrl: validUrl(json['imageUrl'], {
        'i.scdn.co',
        'mosaic.scdn.co',
        'image-cdn-ak.spotifycdn.com',
        'image-cdn-fa.spotifycdn.com',
      }),
    );
  }
}
