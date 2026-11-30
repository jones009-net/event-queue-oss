import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../domain/track.dart';
import '../domain/playlist.dart';
import '../domain/playback.dart';
import 'queue_repository.dart';
import 'queue_events.dart';

/// The served web app shares its API origin; native Windows uses loopback.
/// API_BASE_URL can override either default, for example in integration tests.
Uri defaultApiBaseUri({
  String configured = const String.fromEnvironment('API_BASE_URL'),
  bool isWeb = kIsWeb,
  Uri? pageUri,
}) {
  if (configured.trim().isNotEmpty) return Uri.parse(configured.trim());
  return isWeb
      ? Uri.parse((pageUri ?? Uri.base).origin)
      : Uri.parse('http://127.0.0.1:8787');
}

/// Uses the real API on Windows and web; never falls back to fixture data.
class HttpQueueRepository extends QueueRepository {
  HttpQueueRepository({
    Uri? baseUri,
    http.Client? client,
    this.timeout = const Duration(seconds: 8),
  }) : baseUri = baseUri ?? defaultApiBaseUri(),
       _client = client ?? http.Client() {
    if (!['http', 'https'].contains(this.baseUri.scheme) ||
        this.baseUri.host.isEmpty ||
        this.baseUri.userInfo.isNotEmpty ||
        this.baseUri.hasQuery ||
        this.baseUri.hasFragment ||
        !['', '/'].contains(this.baseUri.path)) {
      throw ArgumentError('API_BASE_URL must be an HTTP(S) origin.');
    }
  }

  final Uri baseUri;
  final http.Client _client;
  final Duration timeout;
  static const _maxResponseBytes = 1024 * 1024;
  final _eventStreams = <QueueEvents>{};
  bool _closed = false;

  @override
  String get endpoint => baseUri.toString();

  @override
  Stream<void> watchQueue() {
    if (_closed) return const Stream.empty();
    late final QueueEvents events;
    events = QueueEvents(
      client: _client,
      uri: baseUri.replace(path: '/api/queue/events'),
      handshakeTimeout: timeout,
      onClosed: () => _eventStreams.remove(events),
    );
    _eventStreams.add(events);
    return events.stream;
  }

  @override
  Future<QueueConnection> connection() async {
    final result = await _request('GET', '/api/connection');
    _requireMode(result);
    if (result['configured'] is! bool || result['connected'] is! bool) {
      throw const QueueRequestException('Ungültiger Verbindungsstatus.');
    }
    if (result['queueSource'] != null && result['queueSource'] is! String) {
      throw const QueueRequestException('Ungültige Warteschlangenquelle.');
    }
    return QueueConnection(
      mode: result['mode'] as String,
      configured: result['configured'] as bool,
      connected: result['connected'] as bool,
      queueSource: result['queueSource'] as String?,
    );
  }

  @override
  Future<PlaybackSnapshot> playback() async {
    final result = await _request('GET', '/api/playback');
    try {
      return PlaybackSnapshot.fromJson(result);
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat ungültige Zeitangaben geliefert.',
      );
    }
  }

  @override
  Future<PlayedHistorySnapshot> history() async {
    final result = await _request('GET', '/api/history');
    try {
      return PlayedHistorySnapshot.fromJson(result);
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat einen ungültigen Abendverlauf geliefert.',
      );
    }
  }

  @override
  Future<PlaylistPage> playlists({int offset = 0}) async {
    if (offset < 0) {
      throw const QueueRequestException('Ungültige Playlist-Seite.');
    }
    final result = await _request(
      'GET',
      '/api/playlists',
      query: {'offset': '$offset'},
    );
    try {
      _requireMode(result);
      final items = result['items'];
      if (items is! List) throw const FormatException();
      return PlaylistPage(
        items: items
            .map((item) => PlaylistSummary.fromJson(_object(item)))
            .toList(),
        nextOffset: _nextOffset(result, offset),
      );
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat ungültige Playlists geliefert.',
      );
    }
  }

  @override
  Future<PlaylistPage> searchPlaylists(String query, {int offset = 0}) async {
    if (query.trim().isEmpty ||
        query.length > 100 ||
        offset < 0 ||
        offset > 1000) {
      throw const QueueRequestException(
        'Bitte einen Playlist-Suchbegriff mit höchstens 100 Zeichen eingeben.',
      );
    }
    final result = await _request(
      'GET',
      '/api/playlists/search',
      query: {'q': query.trim(), 'offset': '$offset'},
    );
    try {
      _requireMode(result);
      final items = result['items'];
      if (items is! List) throw const FormatException();
      final next = _nextOffset(result, offset);
      if (next != null && next > 1000) throw const FormatException();
      return PlaylistPage(
        items: items
            .map((item) => PlaylistSummary.fromJson(_object(item)))
            .toList(),
        nextOffset: next,
      );
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat ungültige Playlist-Suchergebnisse geliefert.',
      );
    }
  }

  static PlaylistLibrarySnapshot _parseLibrary(Map<String, dynamic> result) {
    try {
      return PlaylistLibrarySnapshot.fromJson(result);
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat eine ungültige Event-Q-Bibliothek geliefert.',
      );
    }
  }

  @override
  Future<PlaylistLibrarySnapshot> library() async =>
      _parseLibrary(await _request('GET', '/api/library'));
  @override
  Future<PlaylistLibrarySnapshot> addLibrary(
    String reference, {
    required String revision,
    required String requestId,
    bool allowDemo = false,
  }) async {
    try {
      playlistIdFromReference(reference, allowDemo: allowDemo);
    } on FormatException {
      throw const QueueRequestException(
        'Bitte einen gültigen Spotify-Playlist-Link, eine Playlist-URI oder eine 22-stellige ID eingeben.',
      );
    }
    return _parseLibrary(
      await _request(
        'POST',
        '/api/library/add',
        body: {'reference': reference.trim(), 'revision': revision},
        requestId: requestId,
        libraryMutation: true,
      ),
    );
  }

  @override
  Future<PlaylistLibrarySnapshot> setLibraryVisibility(
    String playlistId, {
    required bool visible,
    required String revision,
    required String requestId,
  }) async => _parseLibrary(
    await _request(
      'POST',
      '/api/library/visibility',
      body: {
        'playlistId': playlistId,
        'visible': visible,
        'revision': revision,
      },
      requestId: requestId,
      libraryMutation: true,
    ),
  );

  @override
  Future<PlaylistTracksPage> playlistTracks(
    String playlistId, {
    int offset = 0,
  }) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(playlistId) || offset < 0) {
      throw const QueueRequestException('Ungültige Playlist.');
    }
    final result = await _request(
      'GET',
      '/api/playlists/${Uri.encodeComponent(playlistId)}/tracks',
      query: {'offset': '$offset'},
    );
    try {
      _requireMode(result);
      final items = result['items'];
      if (items is! List || result['playlistId'] != playlistId) {
        throw const FormatException();
      }
      return PlaylistTracksPage(
        items: items.map((item) => Track.fromJson(_object(item))).toList(),
        nextOffset: _nextOffset(result, offset),
      );
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat ungültige Playlist-Titel geliefert.',
      );
    }
  }

  static int? _nextOffset(Map<String, dynamic> result, int offset) {
    final next = result['nextOffset'];
    if (!result.containsKey('nextOffset') ||
        (next != null && (next is! int || next <= offset))) {
      throw const FormatException('Invalid pagination');
    }
    return next as int?;
  }

  @override
  Future<RadioPage> radio(String trackId, {int offset = 0}) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(trackId) || offset < 0) {
      throw const QueueRequestException('Ungültiger Radio-Ausgangstitel.');
    }
    final result = await _request(
      'GET',
      '/api/tracks/${Uri.encodeComponent(trackId)}/radio',
      query: {'offset': '$offset'},
    );
    try {
      return RadioPage.fromJson(result, seedTrackId: trackId, offset: offset);
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat eine ungültige Song-Radio-Auswahl geliefert.',
      );
    }
  }

  @override
  Future<List<Track>> search(String query) async {
    final result = await _request('GET', '/api/tracks', query: {'q': query});
    try {
      _requireMode(result);
      final tracks = result['tracks'];
      if (tracks is! List) throw const FormatException();
      return tracks.map((value) => Track.fromJson(_object(value))).toList();
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat ungültige Titeldaten geliefert.',
      );
    }
  }

  @override
  Future<QueueSnapshot> queue() async {
    final result = await _request('GET', '/api/queue');
    try {
      _requireMode(result);
      final items = result['items'];
      if (items is! List) throw const FormatException();
      final current = result['currentlyPlaying'];
      final preventDuplicates = result['preventConsecutiveDuplicates'];
      if (preventDuplicates != null && preventDuplicates is! bool) {
        throw const FormatException();
      }
      if (!result.containsKey('currentlyPlaying')) {
        throw const FormatException();
      }
      final capabilityJson = result['capabilities'];
      var capabilities = const QueueCapabilities();
      if (capabilityJson != null) {
        final values = _object(capabilityJson);
        if (values['reorder'] is! bool ||
            values['remove'] != null && values['remove'] is! bool ||
            values['source'] is! String ||
            (values['source'] as String).isEmpty) {
          throw const FormatException();
        }
        capabilities = QueueCapabilities(
          reorder: values['reorder'] as bool,
          remove: values['remove'] == true,
          source: values['source'] as String,
        );
      }
      final revision = result['revision'];
      if (revision != null && !_validRevision(revision)) {
        throw const FormatException();
      }
      final entries = items
          .map((item) => QueueItem.fromJson(_object(item)))
          .toList();
      if ((capabilities.reorder || capabilities.remove) &&
          (result['mode'] != 'spotify' ||
              !capabilities.isNativeQueue ||
              !_validRevision(revision) ||
              entries.any((entry) => !_validQueueEntryId(entry.id)) ||
              entries.map((entry) => entry.id).toSet().length !=
                  entries.length)) {
        throw const FormatException();
      }
      return QueueSnapshot(
        mode: result['mode'] as String,
        revision: revision as String?,
        capabilities: capabilities,
        preventConsecutiveDuplicates: preventDuplicates as bool?,
        currentlyPlaying: current == null
            ? null
            : Track.fromJson(_object(current)),
        items: entries,
      );
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat eine ungültige Warteschlange geliefert.',
      );
    }
  }

  static bool _validQueueEntryId(Object? value) =>
      value is String &&
      value.isNotEmpty &&
      value.length <= 256 &&
      value.codeUnits.every((unit) => unit >= 32 && unit <= 126);

  static bool _validRevision(Object? value) =>
      value is String && value.isNotEmpty && value.length <= 512;

  @override
  Future<void> moveQueue({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async {
    if (!_validQueueEntryId(entryId) ||
        beforeId != null && !_validQueueEntryId(beforeId) ||
        entryId == beforeId ||
        !_validRevision(revision) ||
        !RegExp(r'^[A-Za-z0-9_-]{8,128}$').hasMatch(requestId)) {
      throw const QueueRequestException('Ungültige Verschiebeanfrage.');
    }
    final result = await _request(
      'POST',
      '/api/queue/move',
      body: {'entryId': entryId, 'beforeId': beforeId, 'revision': revision},
      requestId: requestId,
    );
    if (result['mode'] != 'spotify' ||
        result['confirmed'] != true ||
        result['replayed'] is! bool) {
      throw const QueueRequestException(
        'Verschieben nicht sicher bestätigt. Spotify prüfen; keine automatische Wiederholung.',
        deliveryUnknown: true,
      );
    }
  }

  @override
  Future<void> removeQueue({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    if (!_validQueueEntryId(entryId) ||
        !_validRevision(revision) ||
        !RegExp(r'^[A-Za-z0-9_-]{8,128}$').hasMatch(requestId)) {
      throw const QueueRequestException('Ungültige Entfernungsanfrage.');
    }
    final result = await _request(
      'POST',
      '/api/queue/remove',
      body: {'entryId': entryId, 'revision': revision},
      requestId: requestId,
    );
    if (result['mode'] != 'spotify' ||
        result['confirmed'] != true ||
        result['replayed'] is! bool) {
      throw const QueueRequestException(
        'Entfernen nicht sicher bestätigt. Spotify prüfen; keine automatische Wiederholung.',
        deliveryUnknown: true,
      );
    }
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{8,128}$').hasMatch(requestId)) {
      throw const QueueRequestException('Die Anfragekennung ist ungültig.');
    }
    final result = await _request(
      'POST',
      '/api/queue',
      body: {'trackId': track.id},
      requestId: requestId,
    );
    try {
      _requireMode(result);
      final item = QueueItem.fromJson(_object(result['item']));
      if (item.track.id != track.id || result['replayed'] is! bool) {
        throw const FormatException();
      }
      return item;
    } on FormatException {
      throw const QueueRequestException(
        'Die Bestätigung der API ist ungültig. Übertragung unklar.',
        deliveryUnknown: true,
      );
    }
  }

  @override
  Future<PlanSnapshot> plan() async =>
      _parsePlan(await _request('GET', '/api/plan'));

  static PlanSnapshot _parsePlan(Map<String, dynamic> result) {
    try {
      return PlanSnapshot.fromJson(result);
    } on FormatException {
      throw const QueueRequestException(
        'Die API hat eine ungültige Planungsliste geliefert.',
      );
    }
  }

  @override
  Future<PlanItem> addPlan(Track track, {required String requestId}) async {
    final result = await _request(
      'POST',
      '/api/plan',
      body: {'trackId': track.id},
      requestId: requestId,
    );
    try {
      _requireMode(result);
      final item = PlanItem.fromJson(_object(result['item']));
      if (item.item.track.id != track.id || result['replayed'] is! bool) {
        throw const FormatException();
      }
      return item;
    } on FormatException {
      throw const QueueRequestException(
        'Die Planung wurde nicht sicher bestätigt. Bitte die Liste prüfen.',
        deliveryUnknown: true,
      );
    }
  }

  @override
  Future<PlanSnapshot> movePlan({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async => _parsePlan(
    await _request(
      'POST',
      '/api/plan/move',
      body: {'entryId': entryId, 'beforeId': beforeId, 'revision': revision},
      requestId: requestId,
    ),
  );

  @override
  Future<PlanSnapshot> removePlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async => _parsePlan(
    await _request(
      'POST',
      '/api/plan/remove',
      body: {'entryId': entryId, 'revision': revision},
      requestId: requestId,
    ),
  );

  @override
  Future<QueueItem> sendPlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    final result = await _request(
      'POST',
      '/api/plan/send',
      body: {'entryId': entryId, 'revision': revision},
      requestId: requestId,
    );
    try {
      _requireMode(result);
      if (result['replayed'] is! bool) throw const FormatException();
      return QueueItem.fromJson(_object(result['item']));
    } on FormatException {
      throw const QueueRequestException(
        'Die Übergabe an Spotify wurde nicht sicher bestätigt.',
        deliveryUnknown: true,
      );
    }
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Map<String, Object?>? body,
    String? requestId,
    bool libraryMutation = false,
  }) async {
    final mutation = method == 'POST';
    final maxResponseBytes =
        path == '/api/library' || path.startsWith('/api/library/')
        ? 2 * _maxResponseBytes
        : _maxResponseBytes;
    final abort = Completer<void>();
    void abortRequest() {
      if (!abort.isCompleted) abort.complete();
    }

    final request = http.AbortableRequest(
      method,
      baseUri.replace(path: path, queryParameters: query),
      abortTrigger: abort.future,
    )..followRedirects = false;
    request.headers['Accept'] = 'application/json';
    if (libraryMutation) {
      request.headers['Origin'] = baseUri.origin;
      request.headers['X-Event-Q-Library'] = '1';
    }
    if (body != null) {
      request.headers['Content-Type'] = 'application/json; charset=utf-8';
      request.headers['Idempotency-Key'] = requestId!;
      request.body = jsonEncode(body);
    }

    try {
      // One deadline includes receiving headers and the complete bounded body.
      // BrowserClient and IOClient support aborting; no RetryClient is used.
      return await (() async {
        final response = await _client.send(request);
        if (response.contentLength != null &&
            response.contentLength! > maxResponseBytes) {
          throw const FormatException('API response exceeds limit');
        }
        final bytes = await response.stream.fold<List<int>>([], (
          buffer,
          chunk,
        ) {
          if (buffer.length + chunk.length > maxResponseBytes) {
            throw const FormatException('API response exceeds limit');
          }
          buffer.addAll(chunk);
          return buffer;
        });
        if (response.statusCode != 200 && response.statusCode != 201) {
          if (response.statusCode == 409) {
            try {
              final payload = _object(jsonDecode(utf8.decode(bytes)));
              final error = payload['error'];
              if (error is Map && error['deliveryUnknown'] == true) {
                throw QueueRequestException(
                  'Übertragung unklar. Spotify prüfen; keine erneute Übergabe.',
                  deliveryUnknown: true,
                  code: error['code'] is String
                      ? error['code'] as String
                      : null,
                );
              }
              if (path.startsWith('/api/library/')) {
                throw const QueueRequestException(
                  'Die Event-Q-Bibliothek wurde inzwischen geändert. Der aktuelle Stand wird geladen.',
                  code: 'LIBRARY_CONFLICT',
                );
              }
              if (error is Map &&
                  ['/api/queue/move', '/api/queue/remove'].contains(path) &&
                  [
                    'QUEUE_CONFLICT',
                    'QUEUE_NOT_FOUND',
                    'QUEUE_ENTRY_NOT_FOUND',
                    'QUEUE_UNAVAILABLE',
                    'CONNECTION_CHANGED',
                  ].contains(error['code'])) {
                throw QueueRequestException(
                  'Die Spotify-Warteschlange wurde inzwischen geändert. Der aktuelle Stand wird geladen.',
                  code: error['code'] as String,
                );
              }
              if (error is Map &&
                  [
                    'PLAN_CONFLICT',
                    'PLAN_HEAD_CHANGED',
                    'PLAN_NOT_FIRST',
                    'PLAN_NOT_FOUND',
                    'PLAN_UNKNOWN',
                    'PLAN_BLOCKED_UNKNOWN',
                    'PLAN_ENTRY_LOCKED',
                    'CONNECTION_CHANGED',
                  ].contains(error['code'])) {
                throw QueueRequestException(
                  error['code'] == 'PLAN_UNKNOWN' ||
                          error['code'] == 'PLAN_BLOCKED_UNKNOWN'
                      ? 'Übertragung unklar. Spotify prüfen; keine erneute Übergabe.'
                      : 'Die Planung wurde inzwischen geändert. Der aktuelle Stand wird geladen.',
                  code: error['code'] as String,
                );
              }
              if (error is Map && error['code'] == 'CONSECUTIVE_DUPLICATE') {
                throw QueueRequestException(
                  path.startsWith('/api/plan')
                      ? 'Gleiche Titel dürfen in der Planung nicht direkt hintereinander stehen.'
                      : 'Dieser Titel wurde gerade angefragt. Füge zuerst einen anderen Song hinzu.',
                  code: 'CONSECUTIVE_DUPLICATE',
                );
              }
            } on FormatException {
              // Other conflicts retain the normal status message below.
            }
          }
          if (response.statusCode == 404 && path == '/api/library/add') {
            throw const QueueRequestException(
              'Die Playlist konnte nicht geladen werden. Prüfe den Playlist-Link und versuche es erneut.',
              code: 'LIBRARY_PLAYLIST_UNAVAILABLE',
            );
          }
          if (path.endsWith('/radio') &&
              [403, 404, 409, 501, 503].contains(response.statusCode)) {
            throw const QueueRequestException(
              'Spotify stellt für diesen Titel derzeit kein Song-Radio in Event-Q bereit. Verbindung prüfen oder einen anderen Titel wählen.',
              code: 'RADIO_UNAVAILABLE',
            );
          }
          if (response.statusCode == 403) {
            try {
              final payload = _object(jsonDecode(utf8.decode(bytes)));
              final error = payload['error'];
              if (error is Map &&
                  error['code'] == 'PLAYLIST_CONTENTS_RESTRICTED') {
                throw const QueueRequestException(
                  'Diese Playlist-Inhalte sind für die aktuelle Spotify-Anbindung nicht verfügbar. Zugriff und Anmeldung prüfen.',
                  code: 'PLAYLIST_CONTENTS_RESTRICTED',
                );
              }
            } on FormatException {
              // The normal status message below covers malformed error bodies.
            }
          }
          final unknown =
              mutation &&
              (response.statusCode < 400 || response.statusCode >= 500);
          final retrySeconds = int.tryParse(
            response.headers['retry-after'] ?? '',
          );
          throw QueueRequestException(
            switch (response.statusCode) {
              400 => 'Die Anfrage wurde abgelehnt. Eingabe prüfen.',
              401 || 403 => 'Spotify-Verbindung oder App-Freigabe prüfen.',
              404 => 'Titel oder API-Endpunkt wurde nicht gefunden.',
              409 => 'Die Anfragekennung wurde bereits für einen anderen Titel verwendet.',
              429 => 'Das Anfragekontingent ist erreicht. Bitte warten.',
              _ =>
                unknown
                    ? 'Die API hat die Übertragung nicht sicher bestätigt.'
                    : 'Die API hat die Anfrage abgelehnt (${response.statusCode}).',
            },
            deliveryUnknown: unknown,
            retryAfter: retrySeconds != null && retrySeconds > 0
                ? Duration(seconds: retrySeconds)
                : null,
          );
        }
        return _object(jsonDecode(utf8.decode(bytes)));
      })().timeout(timeout);
    } on QueueRequestException {
      rethrow;
    } on TimeoutException {
      abortRequest();
      throw QueueRequestException(
        mutation
            ? 'Zeitüberschreitung. Übertragung unklar.'
            : 'Die API antwortet nicht rechtzeitig.',
        deliveryUnknown: mutation,
      );
    } on http.ClientException {
      abortRequest();
      throw QueueRequestException(
        mutation
            ? 'Verbindung unterbrochen. Übertragung unklar.'
            : 'Die API ist nicht erreichbar. Event-Q-Server starten.',
        deliveryUnknown: mutation,
      );
    } on FormatException {
      abortRequest();
      throw QueueRequestException(
        'Die API hat eine ungültige Antwort geliefert.',
        deliveryUnknown: mutation,
      );
    }
  }

  static Map<String, dynamic> _object(Object? value) {
    if (value is! Map<String, dynamic>) throw const FormatException();
    return value;
  }

  static void _requireMode(Map<String, dynamic> result) {
    if (!['demo', 'spotify'].contains(result['mode'])) {
      throw const FormatException('Unsupported API mode');
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final events in _eventStreams.toList()) {
      events.close();
    }
    _client.close();
  }
}
