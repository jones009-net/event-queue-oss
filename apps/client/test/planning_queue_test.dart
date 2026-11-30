import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';

const a = Track(id: 'a', title: 'Alpha', artist: 'Fixture', durationMs: 180000);
const b = Track(id: 'b', title: 'Beta', artist: 'Fixture', durationMs: 180000);
const c = Track(id: 'c', title: 'Gamma', artist: 'Fixture', durationMs: 180000);
QueueItem entry(String id, Track track) =>
    QueueItem(id: id, track: track, addedAt: DateTime.utc(2026));
PlanItem planned(String id, Track track) => PlanItem(item: entry(id, track));

class PlanningRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final events = StreamController<void>.broadcast(sync: true);
  final plannedItems = <PlanItem>[];
  final actualItems = <QueueItem>[];
  final direct = <String>[];
  final moves = <(String, String?, String)>[];
  final sends = <(String, String, String)>[];
  int revision = 1;
  int planReads = 0;
  bool conflictOnMove = false;
  QueueRequestException? sendError;
  Completer<void>? sendWait;

  @override
  Stream<void> watchQueue() => events.stream;
  @override
  Future<List<Track>> search(String query) async => [a, b, c];
  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(currentlyPlaying: null, items: actualItems);
  PlanSnapshot state() => PlanSnapshot(
    mode: 'demo',
    revision: 'revision-$revision',
    items: plannedItems,
  );
  @override
  Future<PlanSnapshot> plan() async {
    planReads++;
    return state();
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    direct.add(track.id);
    final item = entry('actual-${actualItems.length}', track);
    actualItems.add(item);
    return item;
  }

  @override
  Future<PlanItem> addPlan(Track track, {required String requestId}) async {
    final item = planned('planned-$revision', track);
    plannedItems.add(item);
    revision++;
    return item;
  }

  @override
  Future<PlanSnapshot> movePlan({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async {
    moves.add((entryId, beforeId, revision));
    if (conflictOnMove) {
      plannedItems.setAll(0, plannedItems.reversed.toList());
      this.revision++;
      throw const QueueRequestException(
        'Die Planung wurde inzwischen geändert.',
        code: 'PLAN_CONFLICT',
      );
    }
    final item = plannedItems.firstWhere((item) => item.id == entryId);
    plannedItems.remove(item);
    final index = beforeId == null
        ? plannedItems.length
        : plannedItems.indexWhere((item) => item.id == beforeId);
    plannedItems.insert(index, item);
    this.revision++;
    return state();
  }

  @override
  Future<PlanSnapshot> removePlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    plannedItems.removeWhere((item) => item.id == entryId);
    this.revision++;
    return state();
  }

  @override
  Future<QueueItem> sendPlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    sends.add((entryId, revision, requestId));
    if (sendWait != null) await sendWait!.future;
    if (sendError != null) throw sendError!;
    final item = plannedItems.removeAt(0).item;
    actualItems.add(item);
    this.revision++;
    return item;
  }
}

void main() {
  test(
    'immediate remains default; planning adds locally and moves stable entries',
    () async {
      final repository = PlanningRepository();
      final controller = QueueController(repository);
      addTearDown(() async {
        controller.dispose();
        await repository.events.close();
      });
      await controller.initialize();
      expect(controller.planningMode, false);
      await controller.add(a);
      expect(repository.direct, ['a']);
      controller.setPlanningMode(true);
      await controller.add(a);
      await controller.add(b);
      await controller.add(c);
      expect(repository.direct, ['a']);
      expect(controller.plan!.items.map((item) => item.item.track.id), [
        'a',
        'b',
        'c',
      ]);
      expect(controller.deliveries.first.planned, true);
      await controller.movePlan(0, 1);
      expect(repository.moves.single, ('planned-1', 'planned-3', 'revision-4'));
      expect(controller.plan!.items.map((item) => item.item.track.id), [
        'b',
        'a',
        'c',
      ]);
      await controller.movePlan(2, -1);
      expect(repository.moves.last.$1, 'planned-3');
      expect(controller.plan!.items.map((item) => item.item.track.id), [
        'b',
        'c',
        'a',
      ]);
      await controller.removePlan(controller.plan!.items[1]);
      expect(controller.plan!.items.map((item) => item.item.track.id), [
        'b',
        'a',
      ]);
    },
  );

  test('stale move loads authoritative order instead of showing a false local reorder', () async {
    final repository = PlanningRepository()
      ..plannedItems.addAll([
        planned('one', a),
        planned('two', b),
        planned('three', c),
      ])
      ..conflictOnMove = true;
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    await controller.initialize();
    await controller.movePlan(1, -1);
    expect(controller.plan!.items.map((item) => item.id), [
      'three',
      'two',
      'one',
    ]);
    expect(controller.plan!.revision, 'revision-2');
    expect(controller.planNotice, contains('inzwischen geändert'));
    expect(repository.sends, isEmpty);
    expect(repository.direct, isEmpty);
  });

  test('single-head send captures entry and revision and unknown result is never retried', () async {
    final repository = PlanningRepository()
      ..plannedItems.addAll([planned('one', a), planned('two', b)])
      ..sendWait = Completer<void>()
      ..sendError = const QueueRequestException(
        'Timeout',
        deliveryUnknown: true,
      );
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    await controller.initialize();
    final sending = controller.sendNextPlan();
    expect(controller.canSendPlan, false);
    await controller.sendNextPlan();
    repository.sendWait!.complete();
    await sending;
    expect(repository.sends.length, 1);
    expect(repository.sends.single.$1, 'one');
    expect(repository.sends.single.$2, 'revision-1');
    expect(repository.sends.single.$3.length, 32);
    expect(controller.canSendPlan, false);
    expect(controller.canRemovePlan(controller.plan!.items.first), false);
    await controller.refreshPlan();
    await controller.sendNextPlan();
    expect(repository.sends.length, 1);
    expect(controller.planNotice, contains('keine erneute Übergabe'));
  });

  testWidgets('plan updates use existing events and make no idle plan polls', (
    tester,
  ) async {
    final repository = PlanningRepository();
    final controller = QueueController(repository);
    await controller.initialize();
    expect(repository.planReads, 1);
    repository.plannedItems.add(planned('external', a));
    repository.events.add(null);
    repository.events.add(null);
    await tester.pump(const Duration(milliseconds: 250));
    expect(controller.plan!.items.single.id, 'external');
    expect(repository.planReads, 2);
    await tester.pump(const Duration(seconds: 60));
    expect(repository.planReads, 2);
    controller.dispose();
    await repository.events.close();
  });

  test(
    'HTTP planning contract preserves nullable beforeId and expected head',
    () async {
      final requests = <http.Request>[];
      Map<String, Object?> itemJson(String id) => {
        'id': id,
        'track': {
          'id': 'a',
          'title': 'Alpha',
          'artist': 'Fixture',
          'durationMs': 180000,
        },
        'addedAt': '2026-01-01T00:00:00Z',
        'status': 'pending',
      };
      final repository = HttpQueueRepository(
        client: MockClient((request) async {
          requests.add(request);
          if (request.url.path == '/api/plan/send') {
            return http.Response(
              jsonEncode({
                'mode': 'demo',
                'item': itemJson('receipt'),
                'replayed': false,
              }),
              201,
            );
          }
          if (request.url.path == '/api/plan' && request.method == 'POST') {
            return http.Response(
              jsonEncode({
                'mode': 'demo',
                'item': itemJson('one'),
                'replayed': false,
              }),
              201,
            );
          }
          return http.Response(
            jsonEncode({
              'mode': 'demo',
              'revision': 'rev-1',
              'items': [itemJson('one')],
              'sessionOnly': true,
              'preventConsecutiveDuplicates': true,
            }),
            200,
          );
        }),
      );
      addTearDown(repository.close);
      expect((await repository.plan()).items.single.id, 'one');
      await repository.addPlan(a, requestId: 'add-local-1');
      await repository.movePlan(
        entryId: 'one',
        beforeId: null,
        revision: 'rev-1',
        requestId: 'move-local-1',
      );
      await repository.removePlan(
        entryId: 'one',
        revision: 'rev-1',
        requestId: 'remove-local-1',
      );
      await repository.sendPlan(
        entryId: 'one',
        revision: 'rev-1',
        requestId: 'send-local-1',
      );
      expect(requests.map((request) => request.url.path), [
        '/api/plan',
        '/api/plan',
        '/api/plan/move',
        '/api/plan/remove',
        '/api/plan/send',
      ]);
      expect(jsonDecode(requests[2].body), {
        'entryId': 'one',
        'beforeId': null,
        'revision': 'rev-1',
      });
      expect(jsonDecode(requests[4].body), {
        'entryId': 'one',
        'revision': 'rev-1',
      });
      expect(requests[4].headers['Idempotency-Key'], 'send-local-1');
    },
  );

  test('conflicts preserve uncertain Spotify writes and give planning-specific duplicate guidance', () async {
    var unknown = true;
    final repository = HttpQueueRepository(
      client: MockClient(
        (request) async => http.Response(
          jsonEncode({
            'mode': 'spotify',
            'error': unknown
                ? {
                    'code': 'CONNECTION_CHANGED',
                    'deliveryUnknown': true,
                    'message': 'unsafe server text',
                  }
                : {
                    'code': 'CONSECUTIVE_DUPLICATE',
                    'message': 'unsafe server text',
                  },
          }),
          409,
        ),
      ),
    );
    addTearDown(repository.close);
    await expectLater(
      repository.sendPlan(
        entryId: 'one',
        revision: 'rev',
        requestId: 'send-key-1',
      ),
      throwsA(
        isA<QueueRequestException>()
            .having((error) => error.deliveryUnknown, 'deliveryUnknown', true)
            .having((error) => error.code, 'code', 'CONNECTION_CHANGED'),
      ),
    );
    unknown = false;
    await expectLater(
      repository.movePlan(
        entryId: 'one',
        beforeId: null,
        revision: 'rev',
        requestId: 'move-key-1',
      ),
      throwsA(
        isA<QueueRequestException>()
            .having((error) => error.deliveryUnknown, 'deliveryUnknown', false)
            .having(
              (error) => error.message,
              'message',
              'Gleiche Titel dürfen in der Planung nicht direkt hintereinander stehen.',
            ),
      ),
    );
  });

  testWidgets(
    'planning controls work at narrow width without altering actual queue order',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = PlanningRepository()
        ..plannedItems.addAll([planned('one', a), planned('two', b)]);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      final mode = find.byKey(const Key('planning-mode'));
      await tester.ensureVisible(mode);
      await tester.tap(mode);
      await tester.pumpAndSettle();
      expect(
        find.text('Titelklicks landen zum Umsortieren hier.'),
        findsOneWidget,
      );
      final up = find.byKey(const Key('plan-up-two'));
      await tester.ensureVisible(up);
      await tester.tap(up);
      await tester.pumpAndSettle();
      expect(repository.plannedItems.map((item) => item.id), ['two', 'one']);
      expect(repository.actualItems, isEmpty);
      final send = find.byKey(const Key('send-next-plan'));
      await tester.ensureVisible(send);
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(repository.actualItems.single.track.id, 'b');
      expect(repository.plannedItems.single.id, 'one');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await repository.events.close();
    },
  );
}
