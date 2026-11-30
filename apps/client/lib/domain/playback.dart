import 'track.dart';

/// A read-only player sample. It never carries a playback command.
class PlaybackSnapshot {
  const PlaybackSnapshot({
    this.mode = 'spotify',
    required this.currentlyPlaying,
    required this.isPlaying,
    required this.progressMs,
    required this.durationMs,
  });

  const PlaybackSnapshot.inactive()
    : mode = 'demo',
      currentlyPlaying = null,
      isPlaying = false,
      progressMs = null,
      durationMs = null;

  final String mode;
  final Track? currentlyPlaying;
  final bool isPlaying;
  final int? progressMs;
  final int? durationMs;

  bool get hasTiming =>
      currentlyPlaying != null &&
      progressMs != null &&
      durationMs != null &&
      durationMs! > 0;

  factory PlaybackSnapshot.fromJson(Map<String, dynamic> json) {
    final mode = json['mode'];
    final current = json['currentlyPlaying'];
    final playing = json['isPlaying'];
    final progress = json['progressMs'];
    final duration = json['durationMs'];
    if (!['demo', 'spotify'].contains(mode) ||
        !json.containsKey('currentlyPlaying') ||
        (current != null && current is! Map<String, dynamic>) ||
        playing is! bool ||
        !json.containsKey('progressMs') ||
        (progress != null && (progress is! int || progress < 0)) ||
        !json.containsKey('durationMs') ||
        (duration != null && (duration is! int || duration < 0))) {
      throw const FormatException('Invalid playback sample');
    }
    final track = current == null
        ? null
        : Track.fromJson(current as Map<String, dynamic>);
    if (track != null && duration != null && track.durationMs != duration) {
      throw const FormatException('Playback duration does not match track');
    }
    return PlaybackSnapshot(
      mode: mode as String,
      currentlyPlaying: track,
      isPlaying: playing,
      progressMs: progress as int?,
      durationMs: duration as int?,
    );
  }
}
