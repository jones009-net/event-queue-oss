import '../domain/track.dart';
import '../domain/playlist.dart';
import '../domain/playlist_library.dart';
export '../domain/playlist_library.dart';
import '../domain/radio.dart';
export '../domain/radio.dart';
import '../domain/playback.dart';
import '../domain/planning_queue.dart';
export '../domain/planning_queue.dart';
import '../domain/played_history.dart';
export '../domain/played_history.dart';

/// Guest operations only. This boundary contains no playback commands.
abstract class QueueRepository {
  String get endpoint;
  Future<QueueConnection> connection() async =>
      const QueueConnection(mode: 'demo', configured: false, connected: false);
  Future<PlaybackSnapshot> playback() async =>
      const PlaybackSnapshot.inactive();
  Stream<void> watchQueue() => const Stream.empty();
  Future<PlaylistPage> playlists({int offset = 0}) async =>
      PlaylistPage(items: []);
  Future<PlaylistPage> searchPlaylists(String query, {int offset = 0}) async =>
      PlaylistPage(items: []);
  Future<PlaylistLibrarySnapshot> library() async => PlaylistLibrarySnapshot();
  Future<PlaylistLibrarySnapshot> addLibrary(
    String reference, {
    required String revision,
    required String requestId,
    bool allowDemo = false,
  }) async => throw const QueueRequestException(
    'Bibliothek wird von dieser Anbindung nicht unterstützt.',
  );
  Future<PlaylistLibrarySnapshot> setLibraryVisibility(
    String playlistId, {
    required bool visible,
    required String revision,
    required String requestId,
  }) async => throw const QueueRequestException(
    'Bibliothek wird von dieser Anbindung nicht unterstützt.',
  );
  Future<PlaylistTracksPage> playlistTracks(
    String playlistId, {
    int offset = 0,
  }) async => PlaylistTracksPage(items: []);
  Future<RadioPage> radio(String trackId, {int offset = 0}) async =>
      throw const QueueRequestException(
        'Song-Radio ist mit dieser Anbindung nicht verfügbar.',
      );
  Future<List<Track>> search(String query);
  Future<QueueSnapshot> queue();
  Future<void> moveQueue({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async => throw const QueueRequestException(
    'Diese Warteschlange unterstützt kein Verschieben.',
  );
  Future<void> removeQueue({
    required String entryId,
    required String revision,
    required String requestId,
  }) async => throw const QueueRequestException(
    'Diese Warteschlange unterstützt kein Entfernen.',
  );
  Future<PlayedHistorySnapshot> history() async => PlayedHistorySnapshot();
  Future<PlanSnapshot> plan() async => PlanSnapshot.empty();
  Future<PlanItem> addPlan(Track track, {required String requestId}) async =>
      throw const QueueRequestException('Planung wird nicht unterstützt.');
  Future<PlanSnapshot> movePlan({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async =>
      throw const QueueRequestException('Planung wird nicht unterstützt.');
  Future<PlanSnapshot> removePlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async =>
      throw const QueueRequestException('Planung wird nicht unterstützt.');
  Future<QueueItem> sendPlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async =>
      throw const QueueRequestException('Planung wird nicht unterstützt.');
  Future<QueueItem> add(Track track, {required String requestId});
  void close() {}
}

class QueueItem {
  const QueueItem({
    required this.id,
    required this.track,
    required this.addedAt,
  });
  final String id;
  final Track track;
  final DateTime addedAt;

  factory QueueItem.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final track = json['track'];
    final addedAt = json['addedAt'];
    if (id is! String ||
        id.isEmpty ||
        track is! Map<String, dynamic> ||
        addedAt is! String) {
      throw const FormatException('Invalid queue entry');
    }
    final timestamp = DateTime.tryParse(addedAt);
    if (timestamp == null) {
      throw const FormatException('Invalid queue timestamp');
    }
    return QueueItem(id: id, track: Track.fromJson(track), addedAt: timestamp);
  }
}

class QueueConnection {
  const QueueConnection({
    required this.mode,
    required this.configured,
    required this.connected,
    this.queueSource,
  });
  final String mode;
  final bool configured;
  final bool connected;
  final String? queueSource;
}

class QueueCapabilities {
  const QueueCapabilities({
    this.reorder = false,
    this.remove = false,
    this.source,
  });
  final bool reorder;
  final bool remove;
  final String? source;
  bool get isNativeQueue => source == 'native-queue';
}

class QueueSnapshot {
  QueueSnapshot({
    this.mode = 'demo',
    this.preventConsecutiveDuplicates,
    this.revision,
    this.capabilities = const QueueCapabilities(),
    required this.currentlyPlaying,
    required List<QueueItem> items,
  }) : items = List.unmodifiable(items);
  final String mode;
  final bool? preventConsecutiveDuplicates;
  final String? revision;
  final QueueCapabilities capabilities;
  final Track? currentlyPlaying;
  final List<QueueItem> items;
}

class QueueRequestException implements Exception {
  const QueueRequestException(
    this.message, {
    this.deliveryUnknown = false,
    this.retryAfter,
    this.code,
  });
  final String message;
  final bool deliveryUnknown;
  final Duration? retryAfter;
  final String? code;
  @override
  String toString() => message;
}
