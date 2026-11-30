import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../data/queue_repository.dart';
import '../../domain/playback.dart';

/// Polls only the read endpoint; interpolates against a local monotonic clock.
class PlaybackController extends ChangeNotifier {
  PlaybackController(
    this.repository, {
    Duration Function()? elapsed,
    this.pollInterval = const Duration(seconds: 5),
    this.staleAfter = const Duration(seconds: 15),
  }) {
    _elapsed = elapsed ?? () => _clock.elapsed;
  }

  final QueueRepository repository;
  final Duration pollInterval;
  final Duration staleAfter;
  final _clock = Stopwatch()..start();
  late final Duration Function() _elapsed;
  PlaybackSnapshot? snapshot;
  bool failed = false;
  Duration? _receivedAt;
  int? _frozenPosition;
  Timer? _pollTimer;
  Timer? _tickTimer;
  bool _started = false;
  bool _inFlight = false;
  bool _disposed = false;

  bool get hasTiming => snapshot?.hasTiming ?? false;
  bool get isStale =>
      failed || _receivedAt == null || _elapsed() - _receivedAt! > staleAfter;

  int? get positionMs {
    final sample = snapshot;
    if (sample == null || !sample.hasTiming) return null;
    if (failed && _frozenPosition != null) return _frozenPosition;
    final elapsed = _receivedAt == null
        ? 0
        : (_elapsed() - _receivedAt!).inMilliseconds.clamp(
            0,
            staleAfter.inMilliseconds,
          );
    return (sample.progressMs! + (sample.isPlaying ? elapsed : 0)).clamp(
      0,
      sample.durationMs!,
    );
  }

  int? get remainingMs =>
      hasTiming ? snapshot!.durationMs! - positionMs! : null;
  double? get fraction =>
      hasTiming ? positionMs! / snapshot!.durationMs! : null;

  Future<void> initialize() async {
    if (_started || _disposed) return;
    _started = true;
    await refresh();
    if (_disposed || snapshot?.mode == 'demo') return;
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_disposed) notifyListeners();
    });
  }

  Future<void> refresh() async {
    if (_disposed || _inFlight) return;
    _pollTimer?.cancel();
    _inFlight = true;
    var nextPoll = pollInterval;
    try {
      final sample = await repository.playback();
      if (_disposed) return;
      snapshot = sample;
      _receivedAt = _elapsed();
      _frozenPosition = null;
      failed = false;
    } catch (error) {
      if (_disposed) return;
      _frozenPosition = positionMs;
      failed = true;
      if (error is QueueRequestException &&
          error.retryAfter != null &&
          error.retryAfter! > nextPoll) {
        nextPoll = error.retryAfter!;
      }
    } finally {
      _inFlight = false;
      if (!_disposed) {
        notifyListeners();
        if (_started && snapshot?.mode != 'demo') {
          _pollTimer = Timer(nextPoll, () => unawaited(refresh()));
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    _tickTimer?.cancel();
    _clock.stop();
    super.dispose();
  }
}
