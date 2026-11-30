import 'dart:async';
import 'dart:convert';

import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const alpha = Track(
  id: 'a',
  title: 'Alpha',
  artist: 'Fixture',
  durationMs: 180000,
);
const beta = Track(
  id: 'b',
  title: 'Beta',
  artist: 'Fixture',
  durationMs: 180000,
);
const nativeCapabilities = QueueCapabilities(
  reorder: true,
  source: 'native-queue',
);
QueueItem entry(String id, Track track) =>
    QueueItem(id: id, track: track, addedAt: DateTime.utc(2026));

class NativeRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final entries = [
    entry('uid:first/a=1', alpha),
    entry('uid:middle/b=2', beta),
    entry('uid:last/a=3', alpha),
  ];
  final moves = <(String, String?, String, String)>[];
  final additions = <String>[];
  int revision = 1;
  int planReads = 0;
  int queueReads = 0;
  bool offline = false;
  bool reorderSupported = true;
  bool conflict = false;
  QueueRequestException? moveError;
  Completer<void>? moveWait;
  Completer<QueueSnapshot>? readWait;

  QueueSnapshot state() => QueueSnapshot(
    mode: 'spotify',
    currentlyPlaying: beta,
    items: entries,
    revision: 'revision-$revision',
    capabilities: QueueCapabilities(
      reorder: reorderSupported,
      source: nativeCapabilities.source,
    ),
  );
  @override
  Future<QueueConnection> connection() async => const QueueConnection(
    mode: 'spotify',
    configured: true,
    connected: true,
    queueSource: 'native-queue',
  );
  @override
  Future<List<Track>> search(String query) async => [alpha, beta];
  @override
  Future<QueueSnapshot> queue() async {
    queueReads++;
    if (offline) {
      throw const QueueRequestException('Spotify-Bridge nicht erreichbar.');
    }
    if (readWait != null) return readWait!.future;
    return state();
  }

  @override
  Future<PlanSnapshot> plan() async {
    planReads++;
    return PlanSnapshot.empty();
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    additions.add(track.id);
    final item = entry('new-$revision', track);
    entries.add(item);
    revision++;
    return item;
  }

  @override
  Future<void> moveQueue({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async {
    moves.add((entryId, beforeId, revision, requestId));
    if (moveWait != null) await moveWait!.future;
    if (moveError != null) throw moveError!;
    if (conflict) {
      entries.setAll(0, entries.reversed.toList());
      this.revision++;
      throw const QueueRequestException(
        'Spotify-Warteschlange inzwischen geändert.',
        code: 'QUEUE_CONFLICT',
      );
    }
    final selected = entries.firstWhere((item) => item.id == entryId);
    entries.remove(selected);
    entries.insert(
      beforeId == null
          ? entries.length
          : entries.indexWhere((item) => item.id == beforeId),
      selected,
    );
    this.revision++;
  }
}

void main() {
  test(
    'real queue moves address native occurrence UIDs even for duplicate songs',
    () async {
      final repository = NativeRepository();
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      controller.setPlanningMode(true);
      expect(controller.planningMode, false);
      expect(repository.planReads, 0);
      await controller.reorderQueue(
        2,
        1,
        expectedEntryId: 'uid:last/a=3',
        expectedRevision: 'revision-1',
      );
      expect(repository.moves.single.$1, 'uid:last/a=3');
      expect(repository.moves.single.$2, 'uid:middle/b=2');
      expect(repository.moves.single.$3, 'revision-1');
      expect(repository.moves.single.$4.length, 32);
      expect(controller.snapshot!.items.map((item) => item.id), [
        'uid:first/a=1',
        'uid:last/a=3',
        'uid:middle/b=2',
      ]);
      expect(controller.snapshot!.currentlyPlaying, same(beta));
      expect(controller.queuePresence(alpha).queuedCount, 2);
      expect(repository.additions, isEmpty);
    },
  );

  test(
    'drag captured before an external change sends no stale mutation',
    () async {
      final repository = NativeRepository();
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      repository.revision++;
      repository.entries.setAll(0, repository.entries.reversed.toList());
      await controller.refreshQueue();
      await controller.reorderQueue(
        0,
        3,
        expectedEntryId: 'uid:first/a=1',
        expectedRevision: 'revision-1',
      );
      expect(repository.moves, isEmpty);
      expect(controller.snapshot!.items.first.id, 'uid:last/a=3');
      expect(controller.queueMoveNotice, contains('während des Ziehens'));
    },
  );

  test(
    'server conflict reloads actual order without optimistic sorting',
    () async {
      final repository = NativeRepository()..conflict = true;
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.reorderQueue(0, 3);
      expect(repository.moves.length, 1);
      expect(controller.snapshot!.items.map((item) => item.id), [
        'uid:last/a=3',
        'uid:middle/b=2',
        'uid:first/a=1',
      ]);
      expect(controller.queueMoveNotice, contains('inzwischen geändert'));
      expect(controller.canEditQueue, true);
    },
  );

  test('write acknowledgement never substitutes for a fresh authoritative snapshot', () async {
    final repository = NativeRepository()..moveWait = Completer<void>();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final moving = controller.reorderQueue(0, 3);
    expect(controller.snapshot!.items.first.id, 'uid:first/a=1');
    expect(controller.canEditQueue, false);
    expect(controller.canAdd(alpha), false);
    repository.readWait = Completer<QueueSnapshot>();
    repository.moveWait!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(controller.snapshot!.items.first.id, 'uid:first/a=1');
    expect(controller.queueMoveBusy, true);
    repository.readWait!.complete(repository.state());
    await moving;
    expect(controller.snapshot!.items.last.id, 'uid:first/a=1');
    expect(controller.canEditQueue, true);
  });

  test('unknown move is not retried and unchanged revision keeps further moves locked', () async {
    final repository = NativeRepository()
      ..moveError = const QueueRequestException(
        'Timeout',
        deliveryUnknown: true,
      );
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.reorderQueue(0, 3);
    await controller.refreshQueue();
    await controller.reorderQueue(0, 3);
    expect(repository.moves.length, 1);
    expect(controller.canEditQueue, false);
    expect(
      controller.queueMoveNotice,
      contains('keine automatische Wiederholung'),
    );
    expect(controller.snapshot!.items.first.id, 'uid:first/a=1');
    repository.revision++;
    await controller.refreshQueue();
    expect(controller.canEditQueue, true);
  });

  test('unsupported capability cannot send native moves', () async {
    final repository = NativeRepository()..reorderSupported = false;
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.reorderQueue(0, 3);
    expect(repository.moves, isEmpty);
    expect(controller.planningAvailable, false);
  });

  test('HTTP accepts native ASCII UIDs and requires an explicit move acknowledgement', () async {
    var calls = 0;
    var confirmed = true;
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        calls++;
        expect(request.url.path, '/api/queue/move');
        expect(request.method, 'POST');
        expect(request.headers['Idempotency-Key'], 'native-move-1');
        expect(jsonDecode(request.body), {
          'entryId': 'uid:one/a=1',
          'beforeId': 'uid:two/a=2',
          'revision': 'opaque revision:1',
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
    Future<void> move() => repository.moveQueue(
      entryId: 'uid:one/a=1',
      beforeId: 'uid:two/a=2',
      revision: 'opaque revision:1',
      requestId: 'native-move-1',
    );
    await move();
    confirmed = false;
    await expectLater(
      move(),
      throwsA(
        isA<QueueRequestException>().having(
          (e) => e.deliveryUnknown,
          'unknown',
          true,
        ),
      ),
    );
    expect(calls, 2);
    await expectLater(
      repository.moveQueue(
        entryId: 'bad\nuid',
        beforeId: null,
        revision: 'r',
        requestId: 'native-move-1',
      ),
      throwsA(isA<QueueRequestException>()),
    );
    expect(calls, 2);
  });

  test(
    'HTTP queue capability needs a revision and unique native occurrence IDs',
    () async {
      var duplicateUid = false;
      String? revision = 'native-1';
      final repository = HttpQueueRepository(
        client: MockClient(
          (request) async => http.Response(
            jsonEncode({
              'mode': 'spotify',
              'currentlyPlaying': null,
              if (revision != null) 'revision': revision,
              'capabilities': {
                'reorder': true,
                'source': 'native-queue',
              },
              'items': [
                for (final id in [
                  'uid/a=1',
                  duplicateUid ? 'uid/a=1' : 'uid/a=2',
                ])
                  {
                    'id': id,
                    'addedAt': '2026-01-01T00:00:00Z',
                    'track': {
                      'id': 'a',
                      'title': 'Alpha',
                      'artist': 'Fixture',
                      'durationMs': 180000,
                    },
                  },
              ],
            }),
            200,
          ),
        ),
      );
      addTearDown(repository.close);
      final snapshot = await repository.queue();
      expect(snapshot.capabilities.reorder, true);
      expect(snapshot.items.map((item) => item.id), ['uid/a=1', 'uid/a=2']);
      revision = null;
      await expectLater(
        repository.queue(),
        throwsA(isA<QueueRequestException>()),
      );
      revision = 'native-2';
      duplicateUid = true;
      await expectLater(
        repository.queue(),
        throwsA(isA<QueueRequestException>()),
      );
    },
  );

  testWidgets(
    'desktop bridge renders only actual queue and track clicks enqueue directly',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = NativeRepository();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('native-queue-label')), findsOneWidget);
      expect(find.byKey(const Key('reorder-spotify-queue')), findsOneWidget);
      expect(find.byKey(const Key('queue-drag-uid:first/a=1')), findsOneWidget);
      expect(find.byKey(const Key('planning-panel')), findsNothing);
      expect(find.byKey(const Key('planning-mode')), findsNothing);
      await tester.tap(find.byKey(const Key('add-a')));
      await tester.pumpAndSettle();
      expect(repository.additions, ['a']);
      expect(repository.planReads, 0);
      expect(find.byIcon(Icons.skip_next), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byIcon(Icons.pause), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('native drag gesture moves one actual Spotify occurrence', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repository = NativeRepository();
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    final handle = find.byKey(const Key('queue-drag-uid:first/a=1'));
    final lastRow = find.byKey(const Key('queue-uid:last/a=3'));
    final gesture = await tester.startGesture(tester.getCenter(handle));
    await tester.pump();
    await gesture.moveTo(tester.getBottomLeft(lastRow) + const Offset(20, 20));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(repository.moves.single.$1, 'uid:first/a=1');
    expect(repository.moves.single.$2, 'uid:last/a=3');
    expect(repository.entries[1].id, 'uid:first/a=1');
    expect(find.byKey(const Key('planning-panel')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('native post-removal callbacks address the end and start slots', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repository = NativeRepository();
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    var list = tester.widget<ReorderableListView>(
      find.byKey(const Key('reorder-spotify-queue')),
    );
    list.onReorderStart!(0);
    list.onReorderItem!(0, 2);
    await tester.pumpAndSettle();
    expect(repository.moves.last.$1, 'uid:first/a=1');
    expect(repository.moves.last.$2, isNull);
    expect(repository.entries.last.id, 'uid:first/a=1');
    list = tester.widget<ReorderableListView>(
      find.byKey(const Key('reorder-spotify-queue')),
    );
    list.onReorderStart!(2);
    list.onReorderItem!(2, 0);
    await tester.pumpAndSettle();
    expect(repository.moves.last.$1, 'uid:first/a=1');
    expect(repository.moves.last.$2, 'uid:middle/b=2');
    expect(repository.entries.first.id, 'uid:first/a=1');
    expect(repository.additions, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'native queue drag auto-scrolls long queues without adding tracks',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = NativeRepository();
      repository.entries.clear();
      for (var index = 0; index < 20; index++) {
        repository.entries.add(
          entry('uid:$index', index.isEven ? alpha : beta),
        );
      }
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      final list = find.byKey(const Key('reorder-spotify-queue'));
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: list, matching: find.byType(Scrollable)).first,
      );
      final start = tester.getCenter(find.byKey(const Key('queue-drag-uid:0')));
      final viewport = tester.getRect(list);
      final gesture = await tester.startGesture(start);
      await tester.pump();
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.moveTo(Offset(start.dx, viewport.bottom - 2));
      for (var step = 0; step < 20; step++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(scrollable.position.pixels, greaterThan(0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(repository.moves.single.$1, 'uid:0');
      expect(repository.additions, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'offline native bridge never falls back to a separate planning list',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = NativeRepository()..offline = true;
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('native-queue-label')), findsOneWidget);
      expect(find.byKey(const Key('planning-panel')), findsNothing);
      expect(find.byKey(const Key('reorder-spotify-queue')), findsNothing);
      expect(repository.planReads, 0);
      expect(repository.moves, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
