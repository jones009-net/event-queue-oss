import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/domain/playlist.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/features/queue/queue_screen.dart';

const first = Track(
  id: 'first',
  title: 'First playlist song',
  artist: 'Fixture',
  durationMs: 120000,
  spotifyUrl: 'https://open.spotify.com/track/AAAAAAAAAAAAAAAAAAAAAA',
);
const second = Track(
  id: 'second',
  title: 'Second playlist song',
  artist: 'Fixture',
  durationMs: 180000,
);
const playlist = PlaylistSummary(
  id: 'playlist-1',
  name: 'Party playlist',
  owner: 'Fixture host',
  trackCount: 2,
  spotifyUrl: 'https://open.spotify.com/playlist/AAAAAAAAAAAAAAAAAAAAAA',
);
const otherPlaylist = PlaylistSummary(
  id: 'playlist-2',
  name: 'Later playlist',
  owner: 'Fixture host',
);

class PlaylistsRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final added = <QueueItem>[];
  final reads = <String>[];
  Completer<List<Track>>? pendingSearch;
  Completer<PlaylistTracksPage>? pendingTracks;
  QueueRequestException? tracksError;
  final radioReads = <String>[];
  @override
  Future<RadioPage> radio(String trackId, {int offset = 0}) async {
    radioReads.add(trackId);
    return RadioPage(
      seedTrackId: trackId,
      title: 'Spotify Radio selection',
      items: [second],
    );
  }

  @override
  Future<List<Track>> search(String query) async => pendingSearch?.future ?? [];
  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(currentlyPlaying: null, items: added);
  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    final item = QueueItem(
      id: 'request-${added.length}',
      track: track,
      addedAt: DateTime.utc(2026),
    );
    added.add(item);
    return item;
  }

  @override
  Future<PlaylistPage> playlists({int offset = 0}) async {
    reads.add('playlists:$offset');
    return offset == 0
        ? PlaylistPage(items: [playlist], nextOffset: 20)
        : PlaylistPage(items: [otherPlaylist]);
  }

  @override
  Future<PlaylistTracksPage> playlistTracks(String id, {int offset = 0}) async {
    reads.add('$id:$offset');
    if (tracksError != null) throw tracksError!;
    if (pendingTracks != null) return pendingTracks!.future;
    return offset == 0
        ? PlaylistTracksPage(items: [first], nextOffset: 50)
        : PlaylistTracksPage(items: [second]);
  }
}

void main() {
  void screen(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Widget app(
    PlaylistsRepository repository, {
    Future<bool> Function(Uri)? launch,
  }) => MaterialApp(
    theme: ThemeData.dark(),
    home: QueueScreen(repository: repository, externalLauncher: launch),
  );

  testWidgets(
    'playlists browse and paginate; song click queues once without starting playback',
    (tester) async {
      screen(tester, const Size(1280, 1000));
      final repository = PlaylistsRepository();
      await tester.pumpWidget(app(repository));
      await tester.pumpAndSettle();
      expect(find.text('Playlists'), findsOneWidget);
      await tester.tap(find.byKey(const Key('playlist-playlist-1')));
      await tester.pumpAndSettle();
      expect(repository.added, isEmpty);
      expect(repository.reads, contains('playlist-1:0'));
      expect(find.text('First playlist song'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('more-playlist-tracks')));
      await tester.tap(find.byKey(const Key('more-playlist-tracks')));
      await tester.pumpAndSettle();
      expect(repository.reads, contains('playlist-1:50'));
      expect(find.text('Second playlist song'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('add-first')));
      await tester.tap(find.byKey(const Key('add-first')));
      await tester.pumpAndSettle();
      expect(repository.added.length, 1);
      expect(repository.added.single.track.id, first.id);
      expect(find.text('Keine Wiedergabe verbunden'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('close-playlist')));
      await tester.tap(find.byKey(const Key('close-playlist')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('more-playlists')));
      await tester.tap(find.byKey(const Key('more-playlists')));
      await tester.pumpAndSettle();
      expect(repository.reads, contains('playlists:20'));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    '390px playlist and in-window Radio stay usable without opening Spotify',
    (tester) async {
      screen(tester, const Size(390, 844));
      final repository = PlaylistsRepository();
      final opened = <Uri>[];
      await tester.pumpWidget(
        app(
          repository,
          launch: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('playlist-playlist-1')));
      await tester.tap(find.byKey(const Key('playlist-playlist-1')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byTooltip('Titeldetails'));
      await tester.tap(find.byTooltip('Titeldetails'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-song-radio')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('song-radio-header')), findsOneWidget);
      expect(repository.radioReads, [first.id]);
      expect(find.text('Spotify Radio selection'), findsOneWidget);
      expect(opened, isEmpty);
      expect(find.byKey(const Key('open-song-radio-source')), findsNothing);
      await tester.ensureVisible(find.byKey(const Key('add-second')));
      await tester.tap(find.byKey(const Key('add-second')));
      await tester.pumpAndSettle();
      expect(repository.added.single.track.id, second.id);
      expect(opened, isEmpty);
      await tester.ensureVisible(find.byKey(const Key('close-radio')));
      await tester.tap(find.byKey(const Key('close-radio')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('song-radio-header')), findsNothing);
      expect(find.byKey(const Key('add-first')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'restricted playlist stays in-window and retry loads actual contents without an external launch',
    (tester) async {
      screen(tester, const Size(390, 844));
      final repository = PlaylistsRepository()
        ..tracksError = const QueueRequestException(
          'Playlist-Inhalte nicht verfügbar.',
        );
      final opened = <Uri>[];
      await tester.pumpWidget(
        app(
          repository,
          launch: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('playlist-playlist-1')));
      await tester.tap(find.byKey(const Key('playlist-playlist-1')));
      await tester.pumpAndSettle();
      expect(find.text('Party playlist'), findsOneWidget);
      expect(find.text('Playlist in Spotify öffnen'), findsNothing);
      expect(find.text('Playlist-Inhalte nicht verfügbar.'), findsOneWidget);
      expect(repository.added, isEmpty);
      expect(opened, isEmpty);
      repository.tracksError = null;
      await tester.ensureVisible(find.text('Erneut laden'));
      await tester.tap(find.text('Erneut laden'));
      await tester.pumpAndSettle();
      expect(
        repository.reads.where((read) => read == 'playlist-1:0').length,
        2,
      );
      expect(find.text('Playlist-Inhalte nicht verfügbar.'), findsNothing);
      expect(find.text('Party playlist'), findsOneWidget);
      expect(find.byKey(const Key('add-first')), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('add-first')));
      await tester.tap(find.byKey(const Key('add-first')));
      await tester.pumpAndSettle();
      expect(repository.added.single.track.id, first.id);
      expect(opened, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'old search and playlist responses cannot replace current browsing state',
    () async {
      final repository = PlaylistsRepository();
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      repository.pendingSearch = Completer<List<Track>>();
      final searching = controller.search('old');
      await controller.openPlaylist(playlist);
      repository.pendingSearch!.complete([second]);
      await searching;
      expect(controller.selectedPlaylist?.id, playlist.id);
      expect(controller.playlistTracks.single.id, first.id);
      repository.pendingTracks = Completer<PlaylistTracksPage>();
      final opening = controller.openPlaylist(otherPlaylist);
      controller.closePlaylist();
      repository.pendingTracks!.complete(PlaylistTracksPage(items: [second]));
      await opening;
      expect(controller.selectedPlaylist, isNull);
      expect(controller.playlistTracks, isEmpty);
    },
  );

  test('playlist HTTP reads map metadata and explicit page offsets, using GET only', () async {
    final calls = <http.Request>[];
    final repo = HttpQueueRepository(
      client: MockClient((request) async {
        calls.add(request);
        expect(request.method, 'GET');
        expect(
          request.url.queryParameters['offset'],
          request.url.path == '/api/playlists' ? '20' : '50',
        );
        return http.Response(
          jsonEncode(
            request.url.path == '/api/playlists'
                ? {
                    'mode': 'spotify',
                    'items': [
                      {
                        'id': 'playlist-1',
                        'name': 'Party',
                        'owner': 'Host',
                        'trackCount': null,
                        'imageUrl': 'https://i.scdn.co/image/example',
                        'spotifyUrl': playlist.spotifyUrl,
                      },
                    ],
                    'nextOffset': 40,
                  }
                : {
                    'mode': 'spotify',
                    'playlistId': 'playlist-1',
                    'items': [
                      {
                        'id': 'first',
                        'title': 'Song',
                        'artist': 'Artist',
                        'durationMs': 120000,
                      },
                    ],
                    'nextOffset': null,
                  },
          ),
          200,
        );
      }),
    );
    addTearDown(repo.close);
    final page = await repo.playlists(offset: 20);
    expect(page.items.single.name, 'Party');
    expect(page.items.single.trackCount, isNull);
    expect(page.nextOffset, 40);
    final tracks = await repo.playlistTracks('playlist-1', offset: 50);
    expect(tracks.items.single.title, 'Song');
    expect(calls.last.url.path, '/api/playlists/playlist-1/tracks');
    expect(calls.length, 2);
  });

  test('playlist HTTP rejects malformed pagination and gives a friendly restricted-content error', () async {
    var restricted = false;
    final repo = HttpQueueRepository(
      client: MockClient(
        (request) async => restricted
            ? http.Response(
                jsonEncode({
                  'error': {'code': 'PLAYLIST_CONTENTS_RESTRICTED'},
                }),
                403,
              )
            : http.Response(
                jsonEncode({'mode': 'spotify', 'items': [], 'nextOffset': 0}),
                200,
              ),
      ),
    );
    addTearDown(repo.close);
    await expectLater(repo.playlists(), throwsA(isA<QueueRequestException>()));
    restricted = true;
    await expectLater(
      repo.playlistTracks('playlist-1'),
      throwsA(
        isA<QueueRequestException>()
            .having(
              (e) => e.message,
              'message',
              contains('Zugriff und Anmeldung prüfen'),
            )
            .having(
              (e) => e.message,
              'no external Spotify instruction',
              isNot(contains('Spotify öffnen')),
            ),
      ),
    );
  });

  test('playlist metadata rejects untrusted links and invalid counts', () {
    final json = <String, dynamic>{
      'id': 'playlist-1',
      'name': 'Party',
      'owner': 'Host',
      'trackCount': 2,
    };
    expect(PlaylistSummary.fromJson(json).trackCount, 2);
    expect(
      () => PlaylistSummary.fromJson({...json, 'trackCount': -1}),
      throwsFormatException,
    );
    expect(
      () => PlaylistSummary.fromJson({
        ...json,
        'imageUrl': 'https://untrusted.example/image',
      }),
      throwsFormatException,
    );
  });
}
