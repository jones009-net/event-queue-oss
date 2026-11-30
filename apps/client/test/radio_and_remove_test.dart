import 'dart:async';
import 'dart:convert';

import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/playlist.dart';
import 'package:event_queue_client/domain/playback.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/features/queue/queue_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'native_queue_test.dart' as native;

const publicPlaylist = PlaylistSummary(
  id: 'public-list',
  name: 'Spotify curated playlist',
  owner: 'Spotify',
  trackCount: 2,
);

class BrowseRepository extends native.NativeRepository {
  bool removable = true;
  bool reorder = true;
  final removals = <(String, String, String)>[];
  final radioReads = <(String, int)>[];
  final searches = <String>[];
  final playlistReads = <String>[];
  Completer<void>? removeWait;
  QueueRequestException? removeError;
  Completer<RadioPage>? radioWait;
  Completer<void>? addWait;
  int addCalls = 0;

  @override
  QueueSnapshot state() {
    final base = super.state();
    return QueueSnapshot(
      mode: base.mode,
      currentlyPlaying: base.currentlyPlaying,
      items: entries,
      revision: base.revision,
      capabilities: QueueCapabilities(
        reorder: reorder,
        remove: removable,
        source: 'native-queue',
      ),
    );
  }

  @override
  Future<List<Track>> search(String query) async {
    searches.add(query);
    return [native.alpha, native.beta];
  }

  @override
  Future<PlaylistPage> playlists({int offset = 0}) async =>
      PlaylistPage(items: [publicPlaylist]);
  @override
  Future<PlaylistTracksPage> playlistTracks(String id, {int offset = 0}) async {
    playlistReads.add(id);
    return PlaylistTracksPage(items: [native.alpha, native.beta]);
  }

  @override
  Future<PlaybackSnapshot> playback() async => const PlaybackSnapshot(
    currentlyPlaying: native.beta,
    isPlaying: true,
    progressMs: 60000,
    durationMs: 180000,
  );
  @override
  Future<RadioPage> radio(String trackId, {int offset = 0}) async {
    radioReads.add((trackId, offset));
    if (radioWait != null) return radioWait!.future;
    return RadioPage(
      seedTrackId: trackId,
      title: 'Real provider radio title',
      items: offset == 0 ? [native.beta] : [native.alpha],
      nextOffset: offset == 0 ? 20 : null,
    );
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    addCalls++;
    if (addWait != null) await addWait!.future;
    return super.add(track, requestId: requestId);
  }

  @override
  Future<void> removeQueue({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    removals.add((entryId, revision, requestId));
    if (removeWait != null) await removeWait!.future;
    if (removeError != null) throw removeError!;
    entries.removeWhere((item) => item.id == entryId);
    this.revision++;
  }
}

void main() {
  test('remove addresses one native occurrence and preserves the playing recording', () async {
    final repository = BrowseRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final entry = controller.snapshot!.items[1]; // Same recording as currently playing, different upcoming occurrence.
    await controller.removeQueue(entry, expectedRevision: 'revision-1');
    expect(repository.removals.single.$1, 'uid:middle/b=2');
    expect(repository.removals.single.$2, 'revision-1');
    expect(repository.removals.single.$3.length, 32);
    expect(controller.snapshot!.items.map((item) => item.id), [
      'uid:first/a=1',
      'uid:last/a=3',
    ]);
    expect(controller.snapshot!.currentlyPlaying, same(native.beta));
    expect(repository.additions, isEmpty);
    expect(repository.moves, isEmpty);
  });

  test(
    'a stale removal reloads without deleting the UID from a newer snapshot',
    () async {
      final repository = BrowseRepository();
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      final entry = controller.snapshot!.items.first;
      repository.revision++;
      await controller.refreshQueue();
      await controller.removeQueue(entry, expectedRevision: 'revision-1');
      expect(repository.removals, isEmpty);
      expect(controller.snapshot!.items.first.id, entry.id);
      expect(controller.queueMoveNotice, contains('inzwischen geändert'));
    },
  );

  test('unknown removal never retries that same occurrence even after another revision', () async {
    final repository = BrowseRepository()
      ..removeError = const QueueRequestException(
        'Unknown',
        deliveryUnknown: true,
      );
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final entry = controller.snapshot!.items.first;
    await controller.removeQueue(entry);
    repository.revision++;
    await controller.refreshQueue();
    expect(controller.canRemoveQueue(entry), false);
    expect(controller.canRemoveQueue(controller.snapshot!.items[1]), true);
    await controller.removeQueue(entry);
    expect(repository.removals.length, 1);
    expect(
      controller.queueMoveNotice,
      contains('keine automatische Wiederholung'),
    );
    expect(controller.snapshot!.items.first.id, entry.id);
  });

  test('removal stays visible and locked until the fresh authoritative read completes', () async {
    final repository = BrowseRepository()..removeWait = Completer<void>();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final entry = controller.snapshot!.items.first;
    final removing = controller.removeQueue(entry);
    expect(controller.snapshot!.items.first.id, entry.id);
    expect(controller.canRemoveQueue(entry), false);
    repository.readWait = Completer<QueueSnapshot>();
    repository.removeWait!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(controller.snapshot!.items.first.id, entry.id);
    expect(controller.queueMoveBusy, true);
    repository.readWait!.complete(repository.state());
    await removing;
    expect(
      controller.snapshot!.items.any((item) => item.id == entry.id),
      false,
    );
  });

  test(
    'remove capability works independently of reorder and is absent by default',
    () async {
      final repository = BrowseRepository()..removable = false;
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.removeQueue(controller.snapshot!.items.first);
      expect(repository.removals, isEmpty);
      repository.removable = true;
      repository.reorder = false;
      await controller.refreshQueue();
      expect(controller.canDragQueue(0), false);
      expect(controller.canRemoveQueue(controller.snapshot!.items.first), true);
      await controller.removeQueue(controller.snapshot!.items.first);
      expect(repository.removals.length, 1);
    },
  );

  test('radio preserves the selected playlist and search state while paging real results', () async {
    final repository = BrowseRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.search('keep this query');
    final searches = repository.searches.length;
    await controller.openPlaylist(publicPlaylist);
    await controller.openRadio(native.alpha);
    expect(controller.selectedPlaylist, same(publicPlaylist));
    expect(controller.radioPage!.title, 'Real provider radio title');
    await controller.loadRadio(more: true);
    expect(controller.radioTracks.map((track) => track.id), ['b', 'a']);
    controller.closeRadio();
    expect(controller.selectedPlaylist, same(publicPlaylist));
    expect(controller.playlistTracks.map((track) => track.id), ['a', 'b']);
    expect(repository.playlistReads, ['public-list']);
    expect(repository.searches.length, searches);
    expect(controller.snapshot!.currentlyPlaying, same(native.beta));
    expect(repository.additions, isEmpty);
    expect(repository.removals, isEmpty);
  });

  test('a late radio response cannot reopen radio after going back or selecting another playlist', () async {
    final repository = BrowseRepository()..radioWait = Completer<RadioPage>();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final opening = controller.openRadio(native.alpha);
    await controller.openPlaylist(publicPlaylist);
    repository.radioWait!.complete(
      RadioPage(seedTrackId: 'a', title: 'Old radio', items: [native.beta]),
    );
    await opening;
    expect(controller.selectedRadioSeed, isNull);
    expect(controller.radioTracks, isEmpty);
    expect(controller.selectedPlaylist, same(publicPlaylist));
  });

  test('rapid double calls send once while A B A remains possible after confirmation', () async {
    final repository = BrowseRepository()..addWait = Completer<void>();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final first = controller.add(native.alpha);
    await controller.add(native.alpha);
    expect(repository.addCalls, 1);
    expect(controller.deliveries.length, 1);
    repository.addWait!.complete();
    await first;
    repository.addWait = null;
    await controller.add(native.beta);
    await controller.add(native.alpha);
    expect(repository.additions, ['a', 'b', 'a']);
  });

  test('an early add acknowledgement does not reopen clicks before its fresh queue read', () async {
    final repository = BrowseRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    repository.readWait = Completer<QueueSnapshot>();
    final adding = controller.add(native.alpha);
    await Future<void>.delayed(Duration.zero);
    expect(controller.deliveries.first.status, DeliveryStatus.confirmed);
    expect(controller.submitting, true);
    expect(controller.canAdd(native.alpha), false);
    await controller.add(native.alpha);
    expect(repository.addCalls, 1);
    repository.readWait!.complete(repository.state());
    await adding;
    expect(controller.submitting, false);
    expect(controller.canAdd(native.beta), true);
  });

  test('HTTP radio reads the exact seed and offset and accepts only real matching metadata', () async {
    final calls = <http.Request>[];
    var wrongSeed = false;
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        calls.add(request);
        return http.Response(
          jsonEncode({
            'mode': 'spotify',
            'seedTrackId': wrongSeed ? 'other' : 'a',
            'title': 'Spotify radio',
            'items': [
              {
                'id': 'b',
                'title': 'Beta',
                'artist': 'Fixture',
                'durationMs': 180000,
              },
            ],
            'nextOffset': 40,
            'imageUrl': 'https://i.scdn.co/image/radio',
            'spotifyUrl': 'https://open.spotify.com/playlist/radio',
          }),
          200,
        );
      }),
    );
    addTearDown(repository.close);
    final page = await repository.radio('a', offset: 20);
    expect(calls.single.method, 'GET');
    expect(calls.single.url.path, '/api/tracks/a/radio');
    expect(calls.single.url.queryParameters['offset'], '20');
    expect(page.title, 'Spotify radio');
    expect(page.imageUrl, 'https://i.scdn.co/image/radio');
    expect(page.items.single.id, 'b');
    wrongSeed = true;
    await expectLater(
      repository.radio('a'),
      throwsA(isA<QueueRequestException>()),
    );
  });

  test('HTTP removal sends native UID and revision once; malformed acknowledgement stays unknown', () async {
    var calls = 0;
    var confirmed = true;
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        calls++;
        expect(request.url.path, '/api/queue/remove');
        expect(request.headers['Idempotency-Key'], 'remove-native-1');
        expect(jsonDecode(request.body), {
          'entryId': 'uid:one/a=1',
          'revision': 'opaque-1',
        });
        return http.Response(
          jsonEncode({
            'mode': 'spotify',
            'confirmed': confirmed,
            'replayed': false,
          }),
          200,
        );
      }),
    );
    addTearDown(repository.close);
    await repository.removeQueue(
      entryId: 'uid:one/a=1',
      revision: 'opaque-1',
      requestId: 'remove-native-1',
    );
    confirmed = false;
    await expectLater(
      repository.removeQueue(
        entryId: 'uid:one/a=1',
        revision: 'opaque-1',
        requestId: 'remove-native-1',
      ),
      throwsA(
        isA<QueueRequestException>().having(
          (error) => error.deliveryUnknown,
          'unknown',
          true,
        ),
      ),
    );
    expect(calls, 2);
  });

  testWidgets('native remove buttons delete only their actual occurrence', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repository = BrowseRepository();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: QueueScreen(repository: repository),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('queue-remove-uid:last/a=3')));
    await tester.pumpAndSettle();
    expect(repository.removals.single.$1, 'uid:last/a=3');
    expect(find.byKey(const Key('queue-uid:last/a=3')), findsNothing);
    expect(find.byKey(const Key('queue-uid:first/a=1')), findsOneWidget);
    expect(find.byIcon(Icons.skip_next), findsNothing);
    expect(find.byIcon(Icons.pause), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'radio opens within the music panel and back keeps search and passive playback',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = BrowseRepository();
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
      final searches = repository.searches.length;
      await tester.tap(find.byTooltip('Titeldetails').first);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('open-song-radio')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('song-radio-header')), findsOneWidget);
      expect(find.text('Real provider radio title'), findsOneWidget);
      expect(repository.radioReads, [('a', 0)]);
      expect(repository.additions, isEmpty);
      expect(find.text('Wiedergabe läuft'), findsOneWidget);
      await tester.tap(find.byKey(const Key('add-b')));
      await tester.pumpAndSettle();
      expect(repository.additions, ['b']);
      await tester.tap(find.byKey(const Key('close-radio')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('song-radio-header')), findsNothing);
      expect(find.byKey(const Key('add-a')), findsOneWidget);
      expect(repository.searches.length, searches);
      expect(find.text('Wiedergabe läuft'), findsOneWidget);
      expect(external, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
