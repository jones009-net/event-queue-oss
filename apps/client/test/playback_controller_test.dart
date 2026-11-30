import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/playback.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/playback_controller.dart';

const first = Track(
  id: 'first',
  title: 'First song',
  artist: 'Test artist',
  durationMs: 120000,
);
const second = Track(
  id: 'second',
  title: 'Second song',
  artist: 'Test artist',
  durationMs: 180000,
);

PlaybackSnapshot sample({
  Track track = first,
  bool playing = true,
  int? progress = 30000,
}) => PlaybackSnapshot(
  currentlyPlaying: track,
  isPlaying: playing,
  progressMs: progress,
  durationMs: track.durationMs,
);

class PlaybackRepository extends QueueRepository {
  late Future<PlaybackSnapshot> Function() read;
  int reads = 0;

  @override
  String get endpoint => 'http://127.0.0.1:8787';

  @override
  Future<PlaybackSnapshot> playback() {
    reads++;
    return read();
  }

  @override
  Future<List<Track>> search(String query) =>
      throw StateError('Unexpected search');
  @override
  Future<QueueSnapshot> queue() => throw StateError('Unexpected queue read');
  @override
  Future<QueueItem> add(Track track, {required String requestId}) =>
      throw StateError('Playback display must never write');
}

Map<String, dynamic> validJson() => {
  'mode': 'spotify',
  'currentlyPlaying': {
    'id': first.id,
    'title': first.title,
    'artist': first.artist,
    'durationMs': first.durationMs,
  },
  'isPlaying': true,
  'progressMs': 30000,
  'durationMs': first.durationMs,
};

void main() {
  test(
    'playing position advances from local receipt time and clamps at duration',
    () async {
      var now = Duration.zero;
      final repository = PlaybackRepository()
        ..read = () async => sample(progress: 115000);
      final controller = PlaybackController(repository, elapsed: () => now);
      addTearDown(controller.dispose);

      await controller.refresh();
      now = const Duration(seconds: 3);
      expect(controller.positionMs, 118000);
      expect(controller.remainingMs, 2000);
      expect(controller.fraction, closeTo(118 / 120, .0001));

      now = const Duration(seconds: 10);
      expect(controller.positionMs, 120000);
      expect(controller.remainingMs, 0);
      expect(controller.fraction, 1);
      expect(repository.reads, 1);
    },
  );

  test('paused sample stays fixed even as the local clock advances', () async {
    var now = Duration.zero;
    final repository = PlaybackRepository()
      ..read = () async => sample(playing: false);
    final controller = PlaybackController(repository, elapsed: () => now);
    addTearDown(controller.dispose);

    await controller.refresh();
    now = const Duration(seconds: 12);
    expect(controller.positionMs, 30000);
    expect(controller.remainingMs, 90000);
    expect(controller.isStale, false);
  });

  test(
    'fresh track change replaces title, duration and position together',
    () async {
      var now = Duration.zero;
      var current = sample();
      final repository = PlaybackRepository()..read = () async => current;
      final controller = PlaybackController(repository, elapsed: () => now);
      addTearDown(controller.dispose);

      await controller.refresh();
      now = const Duration(seconds: 8);
      expect(controller.positionMs, 38000);
      current = sample(track: second, progress: 1000);
      await controller.refresh();
      expect(controller.snapshot!.currentlyPlaying!.id, second.id);
      expect(controller.snapshot!.durationMs, second.durationMs);
      expect(controller.positionMs, 1000);
      expect(controller.remainingMs, 179000);
      now = const Duration(seconds: 9);
      expect(controller.positionMs, 2000);
    },
  );

  test('missing position and inactive playback never invent a time', () async {
    final repository = PlaybackRepository()
      ..read = () async => sample(progress: null);
    final controller = PlaybackController(repository);
    addTearDown(controller.dispose);

    await controller.refresh();
    expect(controller.hasTiming, false);
    expect(controller.positionMs, isNull);
    expect(controller.remainingMs, isNull);
    expect(controller.fraction, isNull);
    repository.read = () async => const PlaybackSnapshot.inactive();
    await controller.refresh();
    expect(controller.snapshot!.currentlyPlaying, isNull);
    expect(controller.hasTiming, false);
    expect(controller.positionMs, isNull);
  });

  test('stale samples stop extrapolating after the freshness window', () async {
    var now = Duration.zero;
    final repository = PlaybackRepository()..read = () async => sample();
    final controller = PlaybackController(repository, elapsed: () => now);
    addTearDown(controller.dispose);

    await controller.refresh();
    now = const Duration(seconds: 16);
    expect(controller.isStale, true);
    expect(controller.positionMs, 45000);
    now = const Duration(minutes: 2);
    expect(controller.positionMs, 45000);
    expect(controller.snapshot!.currentlyPlaying, same(first));
  });

  test('failed read freezes last position and a fresh read recovers', () async {
    var now = Duration.zero;
    final repository = PlaybackRepository()..read = () async => sample();
    final controller = PlaybackController(repository, elapsed: () => now);
    addTearDown(controller.dispose);

    await controller.refresh();
    now = const Duration(seconds: 4);
    repository.read = () async => throw const QueueRequestException('Offline');
    await controller.refresh();
    expect(controller.failed, true);
    expect(controller.isStale, true);
    expect(controller.positionMs, 34000);
    now = const Duration(seconds: 12);
    expect(controller.positionMs, 34000);

    repository.read = () async => sample(playing: false, progress: 50000);
    await controller.refresh();
    expect(controller.failed, false);
    expect(controller.isStale, false);
    expect(controller.positionMs, 50000);
  });

  test('simultaneous refreshes share one in-flight read and dispose ignores its result', () async {
    final pending = Completer<PlaybackSnapshot>();
    final repository = PlaybackRepository()..read = () => pending.future;
    final controller = PlaybackController(repository);
    var notifications = 0;
    controller.addListener(() => notifications++);
    final initialRead = controller.refresh();
    await controller.refresh();
    expect(repository.reads, 1);
    controller.dispose();
    pending.complete(sample());
    await initialRead;
    expect(controller.snapshot, isNull);
    expect(notifications, 0);
    await controller.refresh();
    expect(repository.reads, 1);
  });

  testWidgets('polling honors Retry-After and all timers stop on dispose', (
    tester,
  ) async {
    final repository = PlaybackRepository()
      ..read = () async => throw const QueueRequestException(
        'Rate limited',
        retryAfter: Duration(seconds: 30),
      );
    final controller = PlaybackController(repository);
    var disposed = false;
    try {
      await controller.initialize();
      expect(repository.reads, 1);
      await tester.pump(const Duration(seconds: 29));
      expect(repository.reads, 1);
      repository.read = () async => sample();
      await tester.pump(const Duration(seconds: 1));
      expect(repository.reads, 2);
      expect(controller.failed, false);
      controller.dispose();
      disposed = true;
      await tester.pump(const Duration(minutes: 1));
      expect(repository.reads, 2);
    } finally {
      if (!disposed) controller.dispose();
    }
  });

  test('playback JSON accepts nullable absence but rejects malformed time metadata', () {
    final parsed = PlaybackSnapshot.fromJson(validJson());
    expect(parsed.hasTiming, true);
    expect(parsed.progressMs, 30000);
    expect(parsed.currentlyPlaying!.id, first.id);

    final inactive = PlaybackSnapshot.fromJson({
      'mode': 'spotify',
      'currentlyPlaying': null,
      'isPlaying': false,
      'progressMs': null,
      'durationMs': null,
    });
    expect(inactive.hasTiming, false);

    for (final mutation in <Map<String, dynamic>>[
      {'mode': 'unknown'},
      {'isPlaying': 'true'},
      {'progressMs': -1},
      {'progressMs': 1.5},
      {'durationMs': '120000'},
      {'durationMs': 180000},
      {'currentlyPlaying': 'invalid'},
    ]) {
      expect(
        () => PlaybackSnapshot.fromJson({...validJson(), ...mutation}),
        throwsFormatException,
        reason: mutation.toString(),
      );
    }
    final missingPosition = validJson()..remove('progressMs');
    expect(
      () => PlaybackSnapshot.fromJson(missingPosition),
      throwsFormatException,
    );
  });
}
