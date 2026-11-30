import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';

const alpha = Track(
  id: 'alpha',
  title: 'Alpha',
  artist: 'Fixture',
  durationMs: 180000,
);
const beta = Track(
  id: 'beta',
  title: 'Beta',
  artist: 'Fixture',
  durationMs: 180000,
);
final at = DateTime.utc(2026, 11, 15, 20, 42);
QueueItem entry(String id, Track track) =>
    QueueItem(id: id, track: track, addedAt: at);
PlanItem planned(String id, Track track, [String status = 'pending']) =>
    PlanItem(item: entry(id, track), status: status);
QueueSnapshot queue(List<QueueItem> items, {Track? current}) =>
    QueueSnapshot(currentlyPlaying: current, items: items);
PlanSnapshot plan(List<PlanItem> items) =>
    PlanSnapshot(mode: 'demo', revision: 'revision', items: items);

class PresenceRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final events = StreamController<void>.broadcast(sync: true);
  final actual = <QueueItem>[];
  final planning = <PlanItem>[];
  Track? current;
  QueueRequestException? queueFailure;
  QueueRequestException? planFailure;
  QueueRequestException? sendFailure;
  Completer<QueueItem>? addWait;
  Completer<QueueItem>? sendWait;
  int queueReads = 0;
  int planReads = 0;
  int searchReads = 0;
  int historyReads = 0;
  int adds = 0;
  int sends = 0;

  @override
  Stream<void> watchQueue() => events.stream;
  @override
  Future<List<Track>> search(String query) async {
    searchReads++;
    return [alpha, beta];
  }

  @override
  Future<QueueSnapshot> queue() async {
    queueReads++;
    if (queueFailure != null) throw queueFailure!;
    return QueueSnapshot(currentlyPlaying: current, items: actual);
  }

  @override
  Future<PlanSnapshot> plan() async {
    planReads++;
    if (planFailure != null) throw planFailure!;
    return PlanSnapshot(mode: 'demo', revision: 'revision', items: planning);
  }

  @override
  Future<PlayedHistorySnapshot> history() async {
    historyReads++;
    return PlayedHistorySnapshot(items: {alpha.id: at});
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    adds++;
    final added = addWait == null
        ? entry('added-$adds', track)
        : await addWait!.future;
    actual.add(added);
    return added;
  }

  @override
  Future<QueueItem> sendPlan({
    required String entryId,
    required String revision,
    required String requestId,
  }) async {
    sends++;
    if (sendFailure != null) throw sendFailure!;
    final selected = planning.firstWhere((item) => item.id == entryId);
    final added = sendWait == null
        ? entry('sent-$sends', selected.item.track)
        : await sendWait!.future;
    planning.removeWhere((item) => item.id == entryId);
    actual.add(added);
    return added;
  }
}

void main() {
  test('presence counts exact track IDs independently of played history and advisory add permission', () async {
    final repository = PresenceRepository();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    controller.snapshot = queue([entry('one', alpha), entry('two', alpha)]);
    controller.plan = plan([planned('three', alpha), planned('four', beta)]);
    controller.history = PlayedHistorySnapshot(items: {alpha.id: at});
    const renamed = Track(
      id: 'alpha',
      title: 'New metadata',
      artist: 'Other',
      durationMs: 120000,
    );
    const otherVersion = Track(
      id: 'alpha-other',
      title: 'Alpha',
      artist: 'Fixture',
      durationMs: 180000,
    );
    final presence = controller.queuePresence(renamed);
    expect(presence.queuedCount, 2);
    expect(presence.plannedCount, 1);
    expect(presence.hasKnownPresence, true);
    expect(presence.hasActivity, true);
    expect(controller.lastPlayedAt(alpha), at);
    expect(controller.canAdd(alpha), true);
    expect(controller.queuePresence(otherVersion).hasActivity, false);
    expect(
      repository.queueReads +
          repository.planReads +
          repository.historyReads +
          repository.searchReads,
      0,
    );
  });

  test('current playback and old confirmed, failed or blocked receipts do not prove queued membership', () async {
    final repository = PresenceRepository();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    controller.snapshot = queue([], current: alpha);
    for (final status in [
      DeliveryStatus.confirmed,
      DeliveryStatus.failed,
      DeliveryStatus.blocked,
    ]) {
      controller.deliveries.add(
        QueueDelivery(alpha, 'old-$status')..status = status,
      );
    }
    expect(controller.queuePresence(alpha).hasActivity, false);
    controller.snapshot = queue([
      entry('upcoming-copy', alpha),
    ], current: alpha);
    expect(controller.queuePresence(alpha).queuedCount, 1);
    controller.snapshot = queue([], current: alpha);
    expect(controller.queuePresence(alpha).hasKnownPresence, false);
  });

  test('pending, sending and unknown state stay distinct from confirmed upcoming entries', () async {
    final repository = PresenceRepository();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    controller.snapshot = queue([entry('known-native', alpha)]);
    controller.plan = plan([
      planned('pending', alpha),
      planned('sending', alpha, 'sending'),
      planned('unknown', alpha, 'unknown'),
    ]);
    controller.deliveries.add(QueueDelivery(alpha, 'pending-request'));
    final presence = controller.queuePresence(alpha);
    expect(presence.queuedCount, 1);
    expect(presence.plannedCount, 1);
    expect(presence.sendingCount, 1);
    expect(presence.pending, true);
    expect(presence.uncertain, true);
    controller.snapshot = queue([]);
    controller.plan = plan([planned('unknown', alpha, 'unknown')]);
    controller.deliveries.clear();
    final unknownOnly = controller.queuePresence(alpha);
    expect(unknownOnly.hasKnownPresence, false);
    expect(unknownOnly.uncertain, true);
    expect(unknownOnly.hasActivity, true);
    controller.plan = plan([]);
    controller.deliveries.add(
      QueueDelivery(beta, 'unknown-request')..status = DeliveryStatus.unknown,
    );
    expect(controller.queuePresence(beta).uncertain, true);
    expect(controller.queuePresence(alpha).hasActivity, false);
  });

  test('staleness applies only to a matching source and positive last-known membership', () async {
    final repository = PresenceRepository();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    controller.snapshot = queue([entry('native', alpha)]);
    controller.plan = plan([planned('local', beta)]);
    controller.queueError = 'Queue read failed';
    expect(controller.queuePresence(alpha).stale, true);
    expect(controller.queuePresence(beta).stale, false);
    controller.queueError = null;
    controller.planError = 'Plan read failed';
    expect(controller.queuePresence(alpha).stale, false);
    expect(controller.queuePresence(beta).stale, true);
    controller.snapshot = queue([]);
    controller.plan = plan([]);
    expect(controller.queuePresence(alpha).hasActivity, false);
    expect(controller.queuePresence(beta).stale, false);
  });

  testWidgets(
    'local adds are pending until acknowledged; removal clears membership despite a retained receipt',
    (tester) async {
      final repository = PresenceRepository()..addWait = Completer<QueueItem>();
      final controller = QueueController(repository);
      addTearDown(() async {
        controller.dispose();
        await repository.events.close();
      });
      await controller.initialize();
      final adding = controller.add(alpha);
      expect(controller.queuePresence(alpha).pending, true);
      expect(controller.queuePresence(alpha).hasKnownPresence, false);
      repository.addWait!.complete(entry('acknowledged', alpha));
      await adding;
      expect(controller.queuePresence(alpha).queuedCount, 1);
      expect(controller.queuePresence(alpha).pending, false);
      expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
      repository.actual.clear();
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(controller.queuePresence(alpha).hasActivity, false);
      expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
      expect(repository.adds, 1);
    },
  );

  testWidgets(
    'shared events update queue and plan markers in immediate mode without new search or polling',
    (tester) async {
      final repository = PresenceRepository()..current = alpha;
      final controller = QueueController(repository);
      addTearDown(() async {
        controller.dispose();
        await repository.events.close();
      });
      await controller.initialize();
      expect(controller.planningMode, false);
      expect(controller.queuePresence(alpha).hasKnownPresence, false);
      repository.actual.add(entry('external-native', alpha));
      repository.planning.add(planned('external-plan', beta));
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(controller.queuePresence(alpha).queuedCount, 1);
      expect(controller.queuePresence(beta).plannedCount, 1);
      final reads = (
        repository.queueReads,
        repository.planReads,
        repository.historyReads,
      );
      for (var i = 0; i < 1000; i++) {
        controller.queuePresence(alpha);
        controller.queuePresence(beta);
      }
      await tester.pump(const Duration(minutes: 2));
      expect((
        repository.queueReads,
        repository.planReads,
        repository.historyReads,
      ), reads);
      expect(repository.searchReads, 1);
      expect(repository.adds + repository.sends, 0);
      repository.actual.clear();
      repository.planning.clear();
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(controller.queuePresence(alpha).hasActivity, false);
      expect(controller.queuePresence(beta).hasActivity, false);
      expect(controller.lastPlayedAt(alpha), at);
    },
  );

  test('a local handoff is sending until acknowledged and then becomes actually queued', () async {
    final repository = PresenceRepository()
      ..planning.add(planned('head', alpha))
      ..sendWait = Completer<QueueItem>();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    await controller.initialize();
    final sending = controller.sendNextPlan();
    expect(controller.queuePresence(alpha).sendingCount, 1);
    expect(controller.queuePresence(alpha).plannedCount, 0);
    expect(controller.queuePresence(alpha).queuedCount, 0);
    repository.sendWait!.complete(entry('sent', alpha));
    await sending;
    expect(controller.queuePresence(alpha).sendingCount, 0);
    expect(controller.queuePresence(alpha).queuedCount, 1);
    expect(repository.sends, 1);
  });

  test('known handoff failure restores planning, while unknown local delivery never looks confirmed', () async {
    final repository = PresenceRepository()
      ..planning.add(planned('head', alpha))
      ..sendFailure = const QueueRequestException('Rejected');
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.events.close();
    });
    await controller.initialize();
    await controller.sendNextPlan();
    expect(controller.queuePresence(alpha).sendingCount, 0);
    expect(controller.queuePresence(alpha).plannedCount, 1);
    repository.sendFailure = const QueueRequestException(
      'Unknown',
      deliveryUnknown: true,
    );
    await controller.sendNextPlan();
    final uncertain = controller.queuePresence(alpha);
    expect(uncertain.uncertain, true);
    expect(uncertain.sendingCount, 0);
    expect(uncertain.plannedCount, 0);
    expect(uncertain.hasKnownPresence, false);
    expect(controller.canSendPlan, false);
    expect(repository.sends, 2);
    await controller.sendNextPlan();
    expect(repository.sends, 2);
  });
}
