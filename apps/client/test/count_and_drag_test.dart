import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/played_history_badge.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';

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
const gamma = Track(
  id: 'c',
  title: 'Gamma',
  artist: 'Fixture',
  durationMs: 180000,
);
final playedAt = DateTime.utc(2026, 11, 15, 20, 42);
final eveningStart = DateTime.utc(2026, 11, 15, 18);
QueueItem item(String id, Track track) =>
    QueueItem(id: id, track: track, addedAt: eveningStart);
PlanItem planned(String id, Track track, [String status = 'pending']) =>
    PlanItem(item: item(id, track), status: status);

class ReorderRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final entries = [
    planned('one', alpha),
    planned('two', beta),
    planned('three', gamma),
  ];
  final actual = [item('native', beta)];
  final moves = <(String, String?, String)>[];
  int revision = 1;
  int sends = 0;
  bool rejectMove = false;
  bool uncertainSend = false;
  Completer<PlanSnapshot>? moveWait;
  PlayedHistorySnapshot historyState = PlayedHistorySnapshot();
  PlanSnapshot state() => PlanSnapshot(
    mode: 'demo',
    revision: 'revision-$revision',
    items: entries,
  );
  @override
  Future<List<Track>> search(String query) async => [alpha, beta, gamma];
  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(currentlyPlaying: null, items: actual);
  @override
  Future<PlanSnapshot> plan() async => state();
  @override
  Future<PlayedHistorySnapshot> history() async => historyState;
  @override
  Future<QueueItem> add(Track track, {required String requestId}) async =>
      throw UnimplementedError();
  @override
  Future<PlanSnapshot> movePlan({
    required String entryId,
    required String? beforeId,
    required String revision,
    required String requestId,
  }) async {
    moves.add((entryId, beforeId, revision));
    if (moveWait != null) return moveWait!.future;
    if (rejectMove) {
      entries.setAll(0, entries.reversed.toList());
      this.revision++;
      throw const QueueRequestException(
        'Die Planung wurde inzwischen geändert.',
        code: 'PLAN_CONFLICT',
      );
    }
    final selected = entries.firstWhere((entry) => entry.id == entryId);
    entries.remove(selected);
    final destination = beforeId == null
        ? entries.length
        : entries.indexWhere((entry) => entry.id == beforeId);
    entries.insert(destination, selected);
    this.revision++;
    return state();
  }

  @override
  Future<QueueItem> sendPlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    sends++;
    if (uncertainSend) {
      throw const QueueRequestException(
        'Übertragung unklar.',
        deliveryUnknown: true,
      );
    }
    throw UnimplementedError();
  }
}

Map<String, dynamic> historyJson(List<Map<String, dynamic>> entries) => {
  'mode': 'spotify',
  'eventId': '11111111-1111-4111-8111-111111111111',
  'revision': '22222222-2222-4222-8222-222222222222',
  'startedAt': eveningStart.toIso8601String(),
  'persistent': true,
  'items': entries,
};
Map<String, dynamic> historyEntry({
  Object? count = 2,
  Object? minimum = false,
}) => {
  'trackId': 'a',
  'lastPlayedAt': playedAt.toIso8601String(),
  'playCount': count,
  'countIsMinimum': minimum,
};

void main() {
  test('drag indices address stable entries before their actual destination without touching native queue', () async {
    final repository = ReorderRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.reorderPlan(
      0,
      3,
      expectedEntryId: 'one',
      expectedRevision: 'revision-1',
    );
    expect(repository.moves.last, ('one', null, 'revision-1'));
    expect(controller.plan!.items.map((entry) => entry.id), [
      'two',
      'three',
      'one',
    ]);
    await controller.reorderPlan(2, 0);
    expect(repository.moves.last, ('one', 'two', 'revision-2'));
    expect(controller.plan!.items.map((entry) => entry.id), [
      'one',
      'two',
      'three',
    ]);
    await controller.reorderPlan(0, 2);
    expect(repository.moves.last, ('one', 'three', 'revision-3'));
    expect(controller.plan!.items.map((entry) => entry.id), [
      'two',
      'one',
      'three',
    ]);
    expect(controller.snapshot!.items.map((entry) => entry.id), ['native']);
    expect(repository.actual.map((entry) => entry.id), ['native']);
    expect(repository.sends, 0);
  });

  test('invalid and unchanged drop positions never issue a move', () async {
    final repository = ReorderRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    for (final indices in [
      (0, 0),
      (0, 1),
      (2, 3),
      (-1, 0),
      (3, 0),
      (0, -1),
      (0, 4),
    ]) {
      await controller.reorderPlan(indices.$1, indices.$2);
    }
    expect(repository.moves, isEmpty);
    expect(controller.planBusy, false);
  });

  test(
    'a pending drag cannot move or bypass a sending or unknown entry',
    () async {
      for (final status in ['sending', 'unknown']) {
        final repository = ReorderRepository();
        repository.entries[0] = planned('one', alpha, status);
        final controller = QueueController(repository);
        await controller.initialize();
        expect(controller.canDragPlan(0), false);
        await controller.reorderPlan(0, 3);
        await controller.reorderPlan(2, 0);
        expect(repository.moves, isEmpty);
        await controller.reorderPlan(2, 1);
        expect(repository.moves.single, ('three', 'two', 'revision-1'));
        expect(controller.plan!.items.first.id, 'one');
        controller.dispose();
      }
    },
  );

  test(
    'an uncertain local send also freezes drag despite an old pending read',
    () async {
      final repository = ReorderRepository()..uncertainSend = true;
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      await controller.sendNextPlan();
      expect(repository.sends, 1);
      expect(controller.plan!.items.first.pending, true);
      expect(controller.canDragPlan(0), false);
      expect(controller.canSendPlan, false);
      await controller.reorderPlan(2, 0);
      expect(repository.moves, isEmpty);
    },
  );

  test('the UI waits for authoritative order and blocks further drags during a move', () async {
    final repository = ReorderRepository()
      ..moveWait = Completer<PlanSnapshot>();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    final moving = controller.reorderPlan(0, 3);
    expect(controller.planBusy, true);
    expect(controller.plan!.items.map((entry) => entry.id), [
      'one',
      'two',
      'three',
    ]);
    expect(controller.canDragPlan(1), false);
    await controller.reorderPlan(1, 0);
    expect(repository.moves.length, 1);
    final selected = repository.entries.removeAt(0);
    repository.entries.add(selected);
    repository.revision++;
    repository.moveWait!.complete(repository.state());
    await moving;
    expect(controller.plan!.items.map((entry) => entry.id), [
      'two',
      'three',
      'one',
    ]);
    expect(controller.planBusy, false);
    expect(controller.snapshot!.items.single.id, 'native');
  });

  test('a drag captured before another window changed the plan does not move a different entry', () async {
    final repository = ReorderRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    repository.entries.setAll(0, repository.entries.reversed.toList());
    repository.revision++;
    await controller.refreshPlan();
    await controller.reorderPlan(
      0,
      3,
      expectedEntryId: 'one',
      expectedRevision: 'revision-1',
    );
    expect(repository.moves, isEmpty);
    expect(controller.planNotice, contains('während des Ziehens geändert'));
    expect(controller.plan!.items.map((entry) => entry.id), [
      'three',
      'two',
      'one',
    ]);
  });

  test('a server revision conflict reloads its order without pretending a successful reorder', () async {
    final repository = ReorderRepository()..rejectMove = true;
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    await controller.reorderPlan(0, 3);
    expect(repository.moves.single, ('one', null, 'revision-1'));
    expect(controller.plan!.items.map((entry) => entry.id), [
      'three',
      'two',
      'one',
    ]);
    expect(controller.planNotice, contains('inzwischen geändert'));
    expect(controller.snapshot!.items.single.id, 'native');
  });

  test('history keeps exact observed counts, legacy lower bounds and immutable compatibility maps', () {
    final exact = PlayedHistorySnapshot.fromJson(
      historyJson([historyEntry(count: 3)]),
    );
    expect(exact.counts['a'], 3);
    expect(exact.minimumCounts, isEmpty);
    final legacy = PlayedHistorySnapshot.fromJson(
      historyJson([
        {'trackId': 'a', 'lastPlayedAt': playedAt.toIso8601String()},
      ]),
    );
    expect(legacy.counts['a'], 1);
    expect(legacy.minimumCounts, {'a'});
    final compatible = PlayedHistorySnapshot(items: {'a': playedAt});
    expect(compatible.counts['a'], 1);
    expect(compatible.minimumCounts, {'a'});
    expect(() => exact.counts['a'] = 4, throwsUnsupportedError);
    expect(() => exact.minimumCounts.add('a'), throwsUnsupportedError);
    final capped = PlayedHistorySnapshot.fromJson(
      historyJson([historyEntry(count: 1000000, minimum: true)]),
    );
    expect(capped.counts['a'], 1000000);
    expect(capped.minimumCounts, {'a'});
  });

  test(
    'invalid or partial count fields cannot become precise-looking numbers',
    () {
      for (final bad in [
        historyEntry(count: 0),
        historyEntry(count: -1),
        historyEntry(count: 1000001),
        historyEntry(count: 1.0),
        historyEntry(count: '2'),
        historyEntry(count: null),
        historyEntry(minimum: 1),
        historyEntry(minimum: 'false'),
        historyEntry(minimum: null),
        {
          'trackId': 'a',
          'lastPlayedAt': playedAt.toIso8601String(),
          'playCount': 2,
        },
        {
          'trackId': 'a',
          'lastPlayedAt': playedAt.toIso8601String(),
          'countIsMinimum': false,
        },
      ]) {
        expect(
          () => PlayedHistorySnapshot.fromJson(historyJson([bad])),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'controller exposes counts only for the exact played track ID',
    () async {
      final repository = ReorderRepository()
        ..historyState = PlayedHistorySnapshot.fromJson(
          historyJson([historyEntry(count: 4, minimum: true)]),
        );
      final controller = QueueController(repository);
      addTearDown(controller.dispose);
      await controller.initialize();
      expect(controller.lastPlayedAt(alpha), playedAt);
      expect(controller.playCount(alpha), 4);
      expect(controller.countIsMinimum(alpha), true);
      expect(controller.playCount(beta), isNull);
      expect(controller.countIsMinimum(beta), false);
    },
  );

  testWidgets(
    'compact badges show count and preserve full date and lower-bound semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();
      for (final minimum in [false, true]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 150,
                child: PlayedHistoryBadge(
                  lastPlayedAt: playedAt,
                  trackTitle: 'Alpha',
                  playCount: 2,
                  countIsMinimum: minimum,
                ),
              ),
            ),
          ),
        );
        final count = '${minimum ? '≥' : ''}2×';
        expect(
          find.text('Gespielt · ${historyClock(playedAt)} · $count'),
          findsOneWidget,
        );
        final full =
            'Alpha: An diesem Abend ${minimum ? 'mindestens ' : ''}2-mal gespielt, zuletzt ${historyDateTime(playedAt)} (Ortszeit).';
        expect(find.bySemanticsLabel(full), findsOneWidget);
        final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
        expect(tooltip.message, startsWith(full));
        expect(tooltip.message, contains('beobachtete Wiedergaben'));
        if (minimum) expect(tooltip.message, contains('Untergrenze'));
        expect(tester.takeException(), isNull);
      }
      semantics.dispose();
      await tester.pumpWidget(const SizedBox());
    },
  );
}
