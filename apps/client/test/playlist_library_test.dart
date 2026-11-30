import 'dart:async';
import 'dart:convert';

import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/playlist.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/playlist_browser.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/features/queue/queue_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const aId = 'AAAAAAAAAAAAAAAAAAAAAA';
const bId = 'BBBBBBBBBBBBBBBBBBBBBB';
const cId = 'CCCCCCCCCCCCCCCCCCCCCC';
const followed = PlaylistSummary(
  id: aId,
  name: 'Followed playlist',
  owner: 'Host',
);
const addedPlaylist = PlaylistSummary(
  id: bId,
  name: 'Found playlist',
  owner: 'Spotify',
);
const nextPlaylist = PlaylistSummary(
  id: cId,
  name: 'Another playlist',
  owner: 'Someone else',
);
const song = Track(
  id: 'song',
  title: 'One real returned song',
  artist: 'Fixture',
  durationMs: 180000,
);

class LibraryRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  String mode = 'spotify';
  int revision = 1;
  bool writable = true;
  final hidden = <String>{};
  final custom = <PlaylistSummary>[];
  final changes = StreamController<void>.broadcast(sync: true);
  final searchCalls = <(String, int)>[];
  final additions = <String>[];
  final visibility = <(String, bool, String)>[];
  final trackReads = <String>[];
  int libraryReads = 0;
  int followedReads = 0;
  int queueAdds = 0;
  Completer<void>? mutationWait;
  Completer<PlaylistPage>? oldSearch;
  bool conflict = false;
  final queued = <QueueItem>[];
  PlaylistLibrarySnapshot state() => PlaylistLibrarySnapshot(
    mode: mode,
    revision: 'library-$revision',
    canEdit: writable,
    hiddenIds: hidden,
    added: custom,
  );
  @override
  Stream<void> watchQueue() => changes.stream;
  @override
  Future<QueueConnection> connection() async =>
      QueueConnection(mode: mode, configured: true, connected: true);
  @override
  Future<List<Track>> search(String query) async => [];
  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(mode: mode, currentlyPlaying: null, items: queued);
  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    queueAdds++;
    final item = QueueItem(
      id: 'request-$queueAdds',
      track: track,
      addedAt: DateTime.utc(2026),
    );
    queued.add(item);
    return item;
  }

  @override
  Future<PlaylistPage> playlists({int offset = 0}) async {
    followedReads++;
    return PlaylistPage(
      items: offset == 0 ? [followed] : [nextPlaylist],
      nextOffset: offset == 0 ? 20 : null,
    );
  }

  @override
  Future<PlaylistTracksPage> playlistTracks(String id, {int offset = 0}) async {
    trackReads.add(id);
    return PlaylistTracksPage(items: [song]);
  }

  @override
  Future<PlaylistPage> searchPlaylists(String query, {int offset = 0}) async {
    searchCalls.add((query, offset));
    if (query == 'old' && oldSearch != null) return oldSearch!.future;
    return PlaylistPage(
      items: offset == 0 ? [addedPlaylist] : [nextPlaylist],
      nextOffset: offset == 0 ? 10 : null,
    );
  }

  @override
  Future<PlaylistLibrarySnapshot> library() async {
    libraryReads++;
    return state();
  }

  @override
  Future<PlaylistLibrarySnapshot> addLibrary(
    String reference, {
    required String revision,
    required String requestId,
    bool allowDemo = false,
  }) async {
    additions.add(reference);
    if (mutationWait != null) await mutationWait!.future;
    custom.add(
      reference == bId
          ? addedPlaylist
          : PlaylistSummary(
              id: reference,
              name: 'Demo collection',
              owner: 'Demo',
            ),
    );
    this.revision++;
    changes.add(null);
    return state();
  }

  @override
  Future<PlaylistLibrarySnapshot> setLibraryVisibility(
    String id, {
    required bool visible,
    required String revision,
    required String requestId,
  }) async {
    visibility.add((id, visible, revision));
    if (mutationWait != null) await mutationWait!.future;
    if (conflict) {
      hidden.add(bId);
      this.revision++;
      throw const QueueRequestException(
        'Die Bibliothek wurde inzwischen geändert.',
        code: 'LIBRARY_CONFLICT',
      );
    }
    if (visible) {
      hidden.remove(id);
    } else {
      hidden.add(id);
    }
    this.revision++;
    changes.add(null);
    return state();
  }
}

class NavigationLibraryRepository extends LibraryRepository {
  final songSearches = <String>[];
  @override
  Future<List<Track>> search(String query) async {
    songSearches.add(query);
    return [];
  }

  @override
  Future<PlaylistTracksPage> playlistTracks(
    String id, {
    int offset = 0,
  }) async => PlaylistTracksPage(
    items: List.generate(
      70,
      (index) => Track(
        id: 'long-$index',
        title: 'Long playlist song $index',
        artist: 'Fixture',
        durationMs: 180000,
      ),
    ),
  );
}

Map<String, dynamic> summaryJson(PlaylistSummary playlist) => {
  'id': playlist.id,
  'name': playlist.name,
  'owner': playlist.owner,
};
Map<String, dynamic> libraryJson({
  String mode = 'spotify',
  List<String> hidden = const [],
  List<PlaylistSummary> added = const [],
}) => {
  'mode': mode,
  'revision': 'library-1',
  'canEdit': true,
  'hiddenIds': hidden,
  'added': added.map(summaryJson).toList(),
};

void main() {
  void clean(QueueController controller, LibraryRepository repository) {
    addTearDown(() async {
      controller.dispose();
      await repository.changes.close();
    });
  }

  void screen(WidgetTester tester, Size size) {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  test('Spotify references extract only a strict playlist ID without opening links', () {
    for (final input in [
      aId,
      'spotify:playlist:$aId',
      'https://open.spotify.com/playlist/$aId?si=abc',
      'https://open.spotify.com/intl-de/playlist/$aId',
    ]) {
      expect(playlistIdFromReference(input), aId);
    }
    for (final input in [
      'https://evil.example/playlist/$aId',
      'https://open.spotify.com.evil.example/playlist/$aId',
      'https://user@open.spotify.com/playlist/$aId',
      'http://open.spotify.com/playlist/$aId',
      'https://open.spotify.com/track/$aId',
      'spotify:track:$aId',
      'javascript:alert(1)',
      'short',
      'https://open.spotify.com:9443/playlist/$aId',
    ]) {
      expect(() => playlistIdFromReference(input), throwsFormatException);
    }
    expect(
      () => playlistIdFromReference('demo-playlist-night'),
      throwsFormatException,
    );
    expect(
      playlistIdFromReference('demo-playlist-night', allowDemo: true),
      'demo-playlist-night',
    );
  });

  test('library snapshot preserves server metadata and rejects invalid or duplicate IDs', () {
    final state = PlaylistLibrarySnapshot.fromJson(
      libraryJson(hidden: [aId], added: [addedPlaylist]),
    );
    expect(state.hiddenIds, {aId});
    expect(state.added.single.name, 'Found playlist');
    expect(() => state.hiddenIds.clear(), throwsUnsupportedError);
    expect(() => state.added.clear(), throwsUnsupportedError);
    expect(
      () => PlaylistLibrarySnapshot.fromJson(libraryJson(hidden: [aId, aId])),
      throwsFormatException,
    );
    expect(
      () => PlaylistLibrarySnapshot.fromJson(
        libraryJson(hidden: ['demo-playlist-night']),
      ),
      throwsFormatException,
    );
    expect(
      PlaylistLibrarySnapshot.fromJson(
        libraryJson(mode: 'demo', hidden: ['demo-playlist-night']),
      ).hiddenIds,
      {'demo-playlist-night'},
    );
  });

  test('followed plus added playlists deduplicate and hidden IDs affect both library views', () async {
    final repository = LibraryRepository()
      ..hidden.add(aId)
      ..custom.addAll([followed, addedPlaylist]);
    final controller = QueueController(repository);
    clean(controller, repository);
    await controller.initialize();
    expect(controller.allPlaylists.map((item) => item.id), [aId, bId]);
    expect(controller.visiblePlaylists.map((item) => item.id), [bId]);
    controller.showLibraryManager();
    await controller.refreshLibrary();
    expect(controller.allPlaylists.map((item) => item.id), [aId, bId]);
    expect(repository.queueAdds, 0);
  });

  test(
    'visibility waits for server confirmation and preserves current queue',
    () async {
      final repository = LibraryRepository()..mutationWait = Completer<void>();
      final controller = QueueController(repository);
      clean(controller, repository);
      await controller.initialize();
      final hiding = controller.setPlaylistVisibility(aId, false);
      expect(controller.visiblePlaylists.single.id, aId);
      expect(controller.canEditLibrary, false);
      repository.mutationWait!.complete();
      await hiding;
      expect(controller.visiblePlaylists, isEmpty);
      expect(controller.allPlaylists.single.id, aId);
      expect(repository.visibility.single, (aId, false, 'library-1'));
      expect(repository.queueAdds, 0);
    },
  );

  test('a revision conflict reloads server display settings without replaying the write', () async {
    final repository = LibraryRepository()
      ..custom.add(addedPlaylist)
      ..conflict = true;
    final controller = QueueController(repository);
    clean(controller, repository);
    await controller.initialize();
    expect(await controller.setPlaylistVisibility(aId, false), false);
    expect(repository.visibility.length, 1);
    expect(controller.library!.revision, 'library-2');
    expect(controller.visiblePlaylists.map((item) => item.id), [aId]);
    expect(controller.libraryNotice, contains('inzwischen geändert'));
  });

  test('link addition is canonical and duplicate or hidden results reuse existing records', () async {
    final repository = LibraryRepository();
    final controller = QueueController(repository);
    clean(controller, repository);
    await controller.initialize();
    expect(
      await controller.addPlaylistReference(
        'https://open.spotify.com/playlist/$bId?si=abc',
      ),
      true,
    );
    expect(repository.additions, [bId]);
    expect(controller.visiblePlaylists.map((item) => item.id), [aId, bId]);
    await controller.setPlaylistVisibility(bId, false);
    await controller.addPlaylistReference('spotify:playlist:$bId');
    expect(repository.additions, [bId]);
    expect(repository.visibility.last.$2, true);
    expect(controller.allPlaylists.map((item) => item.id), [aId, bId]);
    expect(
      await controller.addPlaylistReference(
        'https://example.com/playlist/$cId',
      ),
      false,
    );
    expect(repository.additions, [bId]);
    expect(repository.queueAdds, 0);
  });

  test(
    'Demo search results can be added without loosening Spotify references',
    () async {
      final repository = LibraryRepository()..mode = 'demo';
      final controller = QueueController(repository);
      clean(controller, repository);
      await controller.initialize();
      expect(
        await controller.addPlaylistReference('demo-playlist-night'),
        true,
      );
      expect(repository.additions.single, 'demo-playlist-night');
      expect(controller.library!.added.single.id, 'demo-playlist-night');
    },
  );

  test('late playlist searches cannot overwrite newer queries and more uses explicit offsets', () async {
    final repository = LibraryRepository()
      ..oldSearch = Completer<PlaylistPage>();
    final controller = QueueController(repository);
    clean(controller, repository);
    await controller.initialize();
    final old = controller.searchPlaylists('old');
    await controller.searchPlaylists('new');
    repository.oldSearch!.complete(PlaylistPage(items: [nextPlaylist]));
    await old;
    expect(controller.playlistSearchQuery, 'new');
    expect(controller.playlistSearchResults.single.id, bId);
    await controller.searchPlaylists('new', more: true);
    expect(repository.searchCalls.last, ('new', 10));
    expect(controller.playlistSearchResults.map((item) => item.id), [bId, cId]);
  });

  testWidgets(
    'existing events synchronize library across windows without idle polls or Spotify page refreshes',
    (tester) async {
      final repository = LibraryRepository();
      final first = QueueController(repository);
      final second = QueueController(repository);
      addTearDown(() async {
        first.dispose();
        second.dispose();
        await repository.changes.close();
      });
      await first.initialize();
      await second.initialize();
      final reads = repository.libraryReads;
      final playlistReads = repository.followedReads;
      await tester.pump(const Duration(minutes: 1));
      expect(repository.libraryReads, reads);
      await first.setPlaylistVisibility(aId, false);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(second.visiblePlaylists, isEmpty);
      expect(repository.followedReads, playlistReads);
      expect(repository.queueAdds, 0);
    },
  );

  test('library-add 404 explains playlist availability without an API-endpoint or external-app instruction', () async {
    var requests = 0;
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        requests++;
        expect(request.url.path, '/api/library/add');
        return http.Response(
          jsonEncode({
            'error': {
              'code': 'SPOTIFY_NOT_FOUND',
              'message': 'untrusted internal endpoint detail',
            },
          }),
          404,
        );
      }),
    );
    addTearDown(repository.close);
    await expectLater(
      repository.addLibrary(
        bId,
        revision: 'library-1',
        requestId: 'playlist-404-request',
      ),
      throwsA(
        isA<QueueRequestException>()
            .having(
              (error) => error.code,
              'code',
              'LIBRARY_PLAYLIST_UNAVAILABLE',
            )
            .having((error) => error.deliveryUnknown, 'unknown', false)
            .having(
              (error) => error.message,
              'playlist context',
              contains('Playlist-Link'),
            )
            .having(
              (error) => error.message,
              'no endpoint instructions',
              isNot(contains('API-Endpunkt')),
            )
            .having(
              (error) => error.message,
              'no external Spotify instruction',
              isNot(contains('Spotify öffnen')),
            )
            .having(
              (error) => error.message,
              'no raw service error',
              isNot(contains('internal endpoint')),
            ),
      ),
    );
    expect(requests, 1);
  });

  test('HTTP search and library mutations use bounded pages and the local display marker', () async {
    final calls = <http.Request>[];
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        calls.add(request);
        if (request.url.path == '/api/playlists/search') {
          return http.Response(
            jsonEncode({
              'mode': 'spotify',
              'items': [summaryJson(addedPlaylist)],
              'nextOffset': null,
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode(
            libraryJson(
              added: request.url.path.endsWith('/add') ? [addedPlaylist] : [],
            ),
          ),
          200,
        );
      }),
    );
    addTearDown(repository.close);
    expect(
      (await repository.searchPlaylists('music', offset: 10)).items.single.id,
      bId,
    );
    await repository.library();
    await repository.addLibrary(
      bId,
      revision: 'library-1',
      requestId: 'library-add-1',
    );
    await repository.setLibraryVisibility(
      aId,
      visible: false,
      revision: 'library-1',
      requestId: 'library-hide-1',
    );
    expect(calls[0].url.queryParameters, {'q': 'music', 'offset': '10'});
    expect(jsonDecode(calls[2].body), {
      'reference': bId,
      'revision': 'library-1',
    });
    expect(jsonDecode(calls[3].body), {
      'playlistId': aId,
      'visible': false,
      'revision': 'library-1',
    });
    for (final request in calls.where((request) => request.method == 'POST')) {
      expect(request.headers['Origin'], 'http://127.0.0.1:8787');
      expect(request.headers['X-Event-Q-Library'], '1');
    }
    await expectLater(
      repository.searchPlaylists('music', offset: 1001),
      throwsA(isA<QueueRequestException>()),
    );
    expect(calls.length, 4);
  });

  testWidgets(
    'sidebar and home grid use the same filtered playlist collection',
    (tester) async {
      final repository = LibraryRepository()..custom.add(addedPlaylist);
      final controller = QueueController(repository);
      clean(controller, repository);
      await controller.initialize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ListenableBuilder(
                listenable: controller,
                builder: (context, _) => Column(
                  children: [
                    PlaylistBrowser(
                      controller: controller,
                      onSelected: (_) {},
                      library: true,
                    ),
                    PlaylistBrowser(controller: controller, onSelected: (_) {}),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.byKey(const Key('library-playlist-$aId')), findsOneWidget);
      expect(find.byKey(const Key('playlist-$aId')), findsOneWidget);
      await controller.setPlaylistVisibility(aId, false);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('library-playlist-$aId')), findsNothing);
      expect(find.byKey(const Key('playlist-$aId')), findsNothing);
      expect(find.byKey(const Key('library-playlist-$bId')), findsOneWidget);
      expect(find.byKey(const Key('playlist-$bId')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'opening playlist search resets a long view and cancels pending song search',
    (tester) async {
      screen(tester, const Size(1440, 1000));
      final repository = NavigationLibraryRepository();
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: QueueScreen(repository: repository),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('library-playlist-$aId')));
      await tester.pumpAndSettle();
      final farSong = find.byKey(const Key('add-long-40'));
      await tester.ensureVisible(farSong);
      final mainScroll = tester.state<ScrollableState>(
        find.ancestor(of: farSong, matching: find.byType(Scrollable)).first,
      );
      expect(mainScroll.position.pixels, greaterThan(0));
      await tester.enterText(
        find.byKey(const Key('track-search')),
        'pending-song-query',
      );
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(find.byKey(const Key('sidebar-playlist-search')));
      await tester.pumpAndSettle();
      expect(mainScroll.position.pixels, 0);
      expect(find.byKey(const Key('playlist-search-panel')), findsOneWidget);
      expect(
        find.byKey(const Key('playlist-search-input')).hitTestable(),
        findsOneWidget,
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(repository.songSearches, isNot(contains('pending-song-query')));
      expect(find.byKey(const Key('playlist-search-panel')), findsOneWidget);
      expect(
        find.byKey(const Key('playlist-search-input')).hitTestable(),
        findsOneWidget,
      );
      expect(repository.queueAdds, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await repository.changes.close();
    },
  );

  testWidgets(
    '390px management, debounced search and link addition stay inside Event-Q',
    (tester) async {
      screen(tester, const Size(390, 844));
      final repository = LibraryRepository();
      final external = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: QueueScreen(
            repository: repository,
            externalLauncher: (uri) async {
              external.add(uri);
              return true;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('home-library-manager')));
      await tester.tap(find.byKey(const Key('home-library-manager')));
      await tester.pumpAndSettle();
      final toggle = find.byKey(const Key('library-visibility-$aId'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(repository.visibility.single.$2, false);
      await tester.ensureVisible(find.byKey(const Key('close-library-view')));
      await tester.tap(find.byKey(const Key('close-library-view')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('playlist-$aId')), findsNothing);
      await tester.ensureVisible(find.byKey(const Key('home-playlist-search')));
      await tester.tap(find.byKey(const Key('home-playlist-search')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('playlist-search-input')),
      );
      await tester.enterText(
        find.byKey(const Key('playlist-search-input')),
        'party',
      );
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      final add = find.byKey(const Key('add-playlist-result-$bId'));
      await tester.ensureVisible(add);
      await tester.tap(add);
      await tester.pumpAndSettle();
      expect(repository.additions, [bId]);
      expect(repository.searchCalls, [('party', 0)]);
      await tester.ensureVisible(
        find.byKey(const Key('open-playlist-result-$bId')),
      );
      await tester.tap(find.byKey(const Key('open-playlist-result-$bId')));
      await tester.pumpAndSettle();
      expect(repository.trackReads, [bId]);
      await tester.ensureVisible(find.byKey(const Key('add-song')));
      await tester.tap(find.byKey(const Key('add-song')));
      await tester.pumpAndSettle();
      expect(repository.queueAdds, 1);
      expect(external, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await repository.changes.close();
    },
  );
}
