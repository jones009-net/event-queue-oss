import 'dart:async';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';

const song = Track(
  id: 'song-one',
  title: 'First request',
  artist: 'Test artist',
  durationMs: 180000,
);
const externalSong = Track(
  id: 'song-two',
  title: 'Another window',
  artist: 'Test artist',
  durationMs: 210000,
);

QueueItem item(String id, [Track track = song]) =>
    QueueItem(id: id, track: track, addedAt: DateTime.utc(2026));

class UpdatingRepository extends QueueRepository {
  final events = StreamController<void>.broadcast(sync: true);
  final items = <QueueItem>[];
  final requestIds = <String>[];
  Future<QueueSnapshot> Function()? read;
  Completer<QueueItem>? pendingAdd;
  QueueRequestException? addError;
  int reads = 0;
  int activeReads = 0;
  int maxActiveReads = 0;

  @override
  String get endpoint => 'http://127.0.0.1:8787';

  @override
  Stream<void> watchQueue() => events.stream;

  @override
  Future<List<Track>> search(String query) async => [song, externalSong];

  QueueSnapshot state() => QueueSnapshot(currentlyPlaying: null, items: items);

  @override
  Future<QueueSnapshot> queue() async {
    reads++;
    activeReads++;
    maxActiveReads = max(maxActiveReads, activeReads);
    try {
      return read == null ? state() : await read!();
    } finally {
      activeReads--;
    }
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    requestIds.add(requestId);
    if (addError != null) throw addError!;
    final added = pendingAdd == null
        ? item('own-${requestIds.length}', track)
        : await pendingAdd!.future;
    items.add(added);
    return added;
  }
}

void main() {
  testWidgets(
    'external events update the queue, coalesce bursts, and do not poll while idle',
    (tester) async {
      final repository = UpdatingRepository();
      final controller = QueueController(repository);
      try {
        await controller.initialize();
        expect(repository.events.hasListener, true);
        expect(repository.reads, 1);
        repository.items.add(item('external', externalSong));
        for (var i = 0; i < 20; i++) {
          repository.events.add(null);
        }
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(repository.reads, 2);
        expect(controller.snapshot!.items.single.id, 'external');
        expect(repository.requestIds, isEmpty);
        await tester.pump(const Duration(minutes: 2));
        expect(repository.reads, 2);
      } finally {
        controller.dispose();
        await repository.events.close();
      }
    },
  );

  testWidgets(
    'events during a slow read request one follow-up without overlapping reads',
    (tester) async {
      final repository = UpdatingRepository();
      final controller = QueueController(repository);
      final pending = Completer<QueueSnapshot>();
      try {
        await controller.initialize();
        repository.read = () => pending.future;
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        expect(repository.reads, 2);
        expect(repository.activeReads, 1);
        expect(controller.refreshing, false);
        expect(controller.canAdd(song), true);
        for (var i = 0; i < 20; i++) {
          repository.events.add(null);
        }
        await tester.pump(const Duration(seconds: 1));
        expect(repository.reads, 2);
        repository.items.add(item('latest', externalSong));
        repository.read = null;
        pending.complete(QueueSnapshot(currentlyPlaying: null, items: []));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(repository.reads, 3);
        expect(repository.maxActiveReads, 1);
        expect(controller.snapshot!.items.single.id, 'latest');
      } finally {
        if (!pending.isCompleted) pending.complete(repository.state());
        controller.dispose();
        await repository.events.close();
      }
    },
  );

  testWidgets(
    'events during an own pending addition never resubmit the confirmed write',
    (tester) async {
      final repository = UpdatingRepository()
        ..pendingAdd = Completer<QueueItem>();
      final controller = QueueController(repository);
      try {
        await controller.initialize();
        final adding = controller.add(song);
        repository.events.add(null);
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        expect(repository.reads, 1);
        expect(repository.requestIds.length, 1);
        repository.pendingAdd!.complete(item('confirmed'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await adding;
        expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
        expect(controller.snapshot!.items.single.id, 'confirmed');
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(repository.requestIds.length, 1);
        expect(repository.maxActiveReads, 1);
        expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
      } finally {
        if (!repository.pendingAdd!.isCompleted) {
          repository.pendingAdd!.complete(item('cleanup'));
        }
        controller.dispose();
        await repository.events.close();
      }
    },
  );

  testWidgets('automatic reads never retry an uncertain queue addition', (
    tester,
  ) async {
    final repository = UpdatingRepository()
      ..addError = const QueueRequestException(
        'Acknowledgement lost',
        deliveryUnknown: true,
      );
    final controller = QueueController(repository);
    try {
      await controller.initialize();
      await controller.add(song);
      expect(controller.deliveries.single.status, DeliveryStatus.unknown);
      repository.items.add(item('external', externalSong));
      for (var i = 0; i < 3; i++) {
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
      }
      expect(repository.requestIds.length, 1);
      expect(controller.canAdd(song), false);
      expect(controller.deliveries.single.status, DeliveryStatus.unknown);
      expect(controller.snapshot!.items.single.id, 'external');
    } finally {
      controller.dispose();
      await repository.events.close();
    }
  });

  testWidgets(
    'an event can recover a failed background read without losing confirmed state',
    (tester) async {
      final repository = UpdatingRepository()..items.add(item('existing'));
      final controller = QueueController(repository);
      try {
        await controller.initialize();
        repository.read = () async =>
            throw const QueueRequestException('Offline');
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(controller.queueError, isNotNull);
        expect(controller.snapshot!.items.single.id, 'existing');
        repository.read = null;
        repository.items.add(item('new', externalSong));
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(controller.queueError, isNull);
        expect(controller.snapshot!.items.map((value) => value.id), [
          'existing',
          'new',
        ]);
        expect(repository.requestIds, isEmpty);
      } finally {
        controller.dispose();
        await repository.events.close();
      }
    },
  );

  testWidgets('dispose cancels the event subscription and a pending debounce', (
    tester,
  ) async {
    final repository = UpdatingRepository();
    final controller = QueueController(repository);
    var notifications = 0;
    await controller.initialize();
    controller.addListener(() => notifications++);
    repository.events.add(null);
    final before = notifications;
    controller.dispose();
    expect(repository.events.hasListener, false);
    await tester.pump(const Duration(minutes: 1));
    repository.events.add(null);
    await tester.pump(const Duration(seconds: 1));
    expect(repository.reads, 1);
    expect(notifications, before);
    await repository.events.close();
  });

  testWidgets(
    'a read started before an acknowledgement cannot erase the new wish',
    (tester) async {
      final repository = UpdatingRepository();
      final controller = QueueController(repository);
      final oldRead = Completer<QueueSnapshot>();
      try {
        await controller.initialize();
        repository.read = () => oldRead.future;
        repository.events.add(null);
        await tester.pump(const Duration(milliseconds: 300));
        expect(repository.activeReads, 1);
        final adding = controller.add(song);
        await tester.pump();
        expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
        expect(controller.snapshot!.items.single.id, 'own-1');
        repository.read = null;
        oldRead.complete(QueueSnapshot(currentlyPlaying: null, items: []));
        await tester.pump();
        await adding;
        expect(controller.snapshot!.items.single.id, 'own-1');
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump();
        expect(controller.snapshot!.items.single.id, 'own-1');
        expect(repository.requestIds.length, 1);
        expect(repository.maxActiveReads, 1);
      } finally {
        if (!oldRead.isCompleted) oldRead.complete(repository.state());
        controller.dispose();
        await repository.events.close();
      }
    },
  );
}
