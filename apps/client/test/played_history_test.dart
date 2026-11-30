import 'dart:async';
import 'dart:convert';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/playlist.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/played_history_badge.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';

const firstEvent = '11111111-1111-4111-8111-111111111111';
const secondEvent = '22222222-2222-4222-8222-222222222222';
const revision = '33333333-3333-4333-8333-333333333333';
const a = Track(id: 'a', title: 'Alpha', artist: 'Fixture', durationMs: 180000);
const b = Track(
  id: 'b',
  title: 'Alpha',
  artist: 'Other version',
  durationMs: 180000,
);
const playlist = PlaylistSummary(
  id: 'owned',
  name: 'Testliste',
  owner: 'Fixture',
  trackCount: 2,
);
final playedAt = DateTime.utc(2026, 11, 14, 23, 42);
final startedAt = DateTime.utc(2026, 11, 14, 19);
QueueItem entry(String id) => QueueItem(id: id, track: a, addedAt: startedAt);
PlayedHistorySnapshot historyState({
  bool empty = false,
  String eventId = firstEvent,
}) => PlayedHistorySnapshot(
  mode: 'demo',
  eventId: eventId,
  startedAt: startedAt,
  revision: revision,
  items: empty ? {} : {'a': playedAt},
  persistent: true,
);

Map<String, Object?> validJson() => {
  'mode': 'spotify',
  'eventId': firstEvent,
  'startedAt': startedAt.toIso8601String(),
  'revision': revision,
  'items': [
    {'trackId': 'a', 'lastPlayedAt': playedAt.toIso8601String()},
  ],
  'persistent': true,
};

class HistoryRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final events = StreamController<void>.broadcast(sync: true);
  PlayedHistorySnapshot current = historyState();
  QueueRequestException? historyFailure;
  Completer<PlayedHistorySnapshot>? nextHistory;
  int historyReads = 0;
  int searchReads = 0;
  int playlistReads = 0;
  final added = <String>[];
  @override
  Stream<void> watchQueue() => events.stream;
  @override
  Future<PlayedHistorySnapshot> history() async {
    historyReads++;
    final pending = nextHistory;
    nextHistory = null;
    if (pending != null) return pending.future;
    if (historyFailure case final failure?) throw failure;
    return current;
  }

  @override
  Future<List<Track>> search(String query) async {
    searchReads++;
    return [a, b];
  }

  @override
  Future<PlaylistPage> playlists({int offset = 0}) async =>
      PlaylistPage(items: [playlist]);
  @override
  Future<PlaylistTracksPage> playlistTracks(String id, {int offset = 0}) async {
    playlistReads++;
    return PlaylistTracksPage(items: [a, b]);
  }

  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(currentlyPlaying: null, items: [entry('actual')]);
  @override
  Future<PlanSnapshot> plan() async => PlanSnapshot(
    mode: 'demo',
    revision: 'plan-revision',
    items: [PlanItem(item: entry('planned'))],
  );
  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    added.add(track.id);
    return QueueItem(
      id: 'new-${added.length}',
      track: track,
      addedAt: DateTime.utc(2026),
    );
  }
}

void main() {
  test('HTTP history uses a read-only local endpoint and parses exact IDs and UTC times', () async {
    final requests = <http.Request>[];
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(jsonEncode(validJson()), 200);
      }),
    );
    addTearDown(repository.close);
    final result = await repository.history();
    expect(result.mode, 'spotify');
    expect(result.persistent, isTrue);
    expect(result.items['a'], playedAt);
    expect(result.items['b'], isNull);
    expect(result.items['a']!.isUtc, isTrue);
    expect(requests.single.method, 'GET');
    expect(requests.single.url.path, '/api/history');
    expect(requests.single.body, isEmpty);
  });

  test(
    'invalid or oversized history cannot become plausible played markers',
    () async {
      final bad = <Map<String, Object?>>[
        {...validJson(), 'eventId': 'invalid-event'},
        {...validJson(), 'persistent': 'true'},
        {
          ...validJson(),
          'items': [
            {'trackId': 'a', 'lastPlayedAt': '2026-11-13T21:42:00Z'},
          ],
        },
        {
          ...validJson(),
          'items': [
            {'trackId': 'a', 'lastPlayedAt': '2026-02-31T21:42:00Z'},
          ],
        },
        {
          ...validJson(),
          'items': [
            {'trackId': 'a', 'lastPlayedAt': '2026-11-14T23:42:00'},
          ],
        },
        {
          ...validJson(),
          'items': [
            {'trackId': '', 'lastPlayedAt': playedAt.toIso8601String()},
          ],
        },
        {
          ...validJson(),
          'items': [
            for (var i = 0; i < 2; i++)
              {'trackId': 'a', 'lastPlayedAt': playedAt.toIso8601String()},
          ],
        },
        {
          ...validJson(),
          'items': [
            for (var i = 0; i < 2001; i++)
              {
                'trackId': 'track-$i',
                'lastPlayedAt': playedAt.toIso8601String(),
              },
          ],
        },
      ];
      var index = 0;
      final repository = HttpQueueRepository(
        client: MockClient(
          (request) async => http.Response(jsonEncode(bad[index++]), 200),
        ),
      );
      addTearDown(repository.close);
      for (final _ in bad) {
        await expectLater(
          repository.history(),
          throwsA(isA<QueueRequestException>()),
        );
      }
    },
  );

  test('played warning is advisory and guest additions never create played records', () async {
    final repository = HistoryRepository()..current = historyState(empty: true);
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    addTearDown(repository.events.close);
    await controller.initialize();
    expect(controller.lastPlayedAt(a), isNull);
    await controller.add(a);
    expect(repository.added, ['a']);
    expect(controller.lastPlayedAt(a), isNull);
    repository.current = historyState();
    await controller.refreshHistory();
    expect(controller.lastPlayedAt(a), playedAt);
    expect(controller.lastPlayedAt(b), isNull);
    expect(controller.canAdd(a), isTrue);
    await controller.add(a);
    expect(repository.added, ['a', 'a']);
    expect(controller.history!.items, {'a': playedAt});
  });

  test('events update the loaded playlist and reset markers without search reload or idle polling', () {
    fakeAsync((clock) {
      final repository = HistoryRepository()
        ..current = historyState(empty: true);
      final controller = QueueController(repository);
      unawaited(controller.initialize());
      clock.flushMicrotasks();
      unawaited(controller.openPlaylist(playlist));
      clock.flushMicrotasks();
      expect(controller.history!.items, isEmpty);
      repository.current = historyState();
      repository.events.add(null);
      clock.elapse(const Duration(milliseconds: 300));
      clock.flushMicrotasks();
      expect(controller.lastPlayedAt(a), playedAt);
      expect(controller.playlistTracks, [a, b]);
      expect(repository.searchReads, 1);
      expect(repository.playlistReads, 1);
      // A repeated observed play updates count in an already loaded playlist.
      repository.current = PlayedHistorySnapshot(
        mode: 'demo',
        eventId: firstEvent,
        startedAt: startedAt,
        revision: revision,
        items: {'a': playedAt.add(const Duration(minutes: 5))},
        counts: const {'a': 2},
        persistent: true,
      );
      repository.events.add(null);
      clock.elapse(const Duration(milliseconds: 300));
      clock.flushMicrotasks();
      expect(controller.playCount(a), 2);
      expect(controller.countIsMinimum(a), false);
      expect(controller.playlistTracks, [a, b]);
      expect(repository.searchReads, 1);
      expect(repository.playlistReads, 1);
      final reads = repository.historyReads;
      clock.elapse(const Duration(minutes: 2));
      clock.flushMicrotasks();
      expect(repository.historyReads, reads);
      repository.current = historyState(empty: true, eventId: secondEvent);
      repository.events.add(null);
      clock.elapse(const Duration(milliseconds: 300));
      clock.flushMicrotasks();
      expect(controller.history!.eventId, secondEvent);
      expect(controller.lastPlayedAt(a), isNull);
      controller.dispose();
      unawaited(repository.events.close());
      clock.flushMicrotasks();
    });
  });

  test('a pre-reset history response cannot restore the old evening after an event', () {
    fakeAsync((clock) {
      final repository = HistoryRepository();
      final controller = QueueController(repository);
      unawaited(controller.initialize());
      clock.flushMicrotasks();
      final old = Completer<PlayedHistorySnapshot>();
      repository.nextHistory = old;
      unawaited(controller.refreshHistory(background: true));
      clock.flushMicrotasks();
      repository.current = historyState(empty: true, eventId: secondEvent);
      repository.events.add(null);
      clock.elapse(const Duration(milliseconds: 300));
      clock.flushMicrotasks();
      old.complete(historyState());
      clock.flushMicrotasks();
      expect(controller.history!.eventId, secondEvent);
      expect(controller.lastPlayedAt(a), isNull);
      controller.dispose();
      unawaited(repository.events.close());
      clock.flushMicrotasks();
    });
  });

  test(
    'history read errors retain known played marks and recover on a later read',
    () async {
      final repository = HistoryRepository();
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      addTearDown(repository.events.close);
      await controller.initialize();
      repository.historyFailure = const QueueRequestException(
        'Verlauf nicht verfügbar.',
      );
      await controller.refreshHistory();
      expect(controller.historyError, 'Verlauf nicht verfügbar.');
      expect(controller.lastPlayedAt(a), playedAt);
      repository.historyFailure = null;
      repository.current = historyState(empty: true, eventId: secondEvent);
      await controller.refreshHistory();
      expect(controller.historyError, isNull);
      expect(controller.lastPlayedAt(a), isNull);
    },
  );

  testWidgets(
    'search, playlist, planning and native queue share badges with full local-time semantics',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = HistoryRepository();
      addTearDown(repository.events.close);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.byType(PlayedHistoryBadge), findsNWidgets(3));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('plan-planned')),
          matching: find.byType(PlayedHistoryBadge),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('queue-actual')),
          matching: find.byType(PlayedHistoryBadge),
        ),
        findsOneWidget,
      );
      final local = playedAt.toLocal();
      final hhmm =
          '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
      expect(find.text('Gespielt · $hhmm · ≥1×'), findsNWidgets(3));
      final fullLabel =
          'Alpha: An diesem Abend mindestens 1-mal gespielt, zuletzt ${historyDateTime(playedAt)} (Ortszeit).';
      expect(
        find.bySemanticsLabel(RegExp(RegExp.escape(fullLabel))),
        findsNWidgets(3),
      );
      final tooltips = tester
          .widgetList<Tooltip>(find.byType(Tooltip))
          .where((tip) => tip.message?.startsWith(fullLabel) == true);
      expect(tooltips.length, 3);
      await tester.tap(find.byKey(Key('playlist-${playlist.id}')));
      await tester.pumpAndSettle();
      expect(repository.playlistReads, 1);
      expect(find.byType(PlayedHistoryBadge), findsNWidgets(3));
      repository.current = historyState(empty: true, eventId: secondEvent);
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(find.byType(PlayedHistoryBadge), findsNothing);
      semantics.dispose();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'small screens wrap the played marker and failures clearly warn about incomplete history',
    (tester) async {
      tester.view.physicalSize = const Size(320, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = HistoryRepository()
        ..historyFailure = const QueueRequestException('Lesen fehlgeschlagen.');
      addTearDown(repository.events.close);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('evening-history')));
      await tester.pumpAndSettle();
      expect(
        find.text('Abendverlauf unvollständig: Lesen fehlgeschlagen.'),
        findsOneWidget,
      );
      expect(
        find.text(
          'Fehlende Markierungen bedeuten nicht sicher, dass ein Titel ungespielt ist.',
        ),
        findsOneWidget,
      );
      repository.historyFailure = null;
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(find.byType(PlayedHistoryBadge), findsNWidgets(3));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
