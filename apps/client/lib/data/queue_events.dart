import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// A cold, read-only SSE subscription. Only invalidations reach its consumer.
class QueueEvents {
  QueueEvents({
    required this.client,
    required this.uri,
    this.handshakeTimeout = const Duration(seconds: 8),
    this.idleTimeout = const Duration(seconds: 75),
    this.onClosed,
  }) {
    _controller = StreamController<void>(
      onListen: () => unawaited(_connect()),
      onCancel: () => _stop(closeController: false),
    );
  }

  final http.Client client;
  final Uri uri;
  final void Function()? onClosed;
  final Duration handshakeTimeout;
  final Duration idleTimeout;
  late final StreamController<void> _controller;
  StreamSubscription<List<int>>? _body;
  Completer<void>? _abort;
  Timer? _retry;
  Timer? _handshake;
  Timer? _idle;
  Timer? _stable;
  bool _closed = false;
  bool _connecting = false;
  int _generation = 0;
  int _retrySeconds = 1;

  Stream<void> get stream => _controller.stream;

  Future<void> _connect() async {
    if (_closed || _connecting) return;
    _connecting = true;
    final generation = ++_generation;
    final abort = Completer<void>();
    _abort = abort;
    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: abort.future,
    )..followRedirects = false;
    request.headers['Accept'] = 'text/event-stream';
    request.headers['Cache-Control'] = 'no-cache';
    var discarded = false;
    void discard(http.StreamedResponse response) {
      if (discarded) return;
      discarded = true;
      _discard(response);
    }

    try {
      final sending = client.send(request);
      // A client which ignores abort may finish after timeout/cancellation.
      // Dispose that late body instead of leaving another open connection.
      unawaited(
        sending.then<void>((response) {
          if (_closed || generation != _generation) discard(response);
        }, onError: (Object error, StackTrace stack) {}),
      );
      _handshake = Timer(handshakeTimeout, () => _reconnect(generation));
      final response = await Future.any<http.StreamedResponse>([
        sending,
        abort.future.then((_) => throw http.RequestAbortedException(uri)),
      ]);
      _handshake?.cancel();
      if (_closed || generation != _generation) {
        discard(response);
        return;
      }
      if (response.statusCode != 200 ||
          response.headers['content-type']
                  ?.split(';')
                  .first
                  .trim()
                  .toLowerCase() !=
              'text/event-stream') {
        final seconds = int.tryParse(response.headers['retry-after'] ?? '');
        discard(response);
        _reconnect(
          generation,
          retryAfter: seconds != null && seconds > 0
              ? Duration(seconds: seconds)
              : null,
        );
        return;
      }
      final parser = _QueueEventParser(() {
        if (!_closed && generation == _generation) _controller.add(null);
      });
      void resetIdle() {
        _idle?.cancel();
        _idle = Timer(idleTimeout, () => _reconnect(generation));
      }

      resetIdle();
      // Reset only a genuinely stable connection, not a server that repeatedly
      // sends its initial event and closes immediately.
      _stable = Timer(const Duration(seconds: 30), () => _retrySeconds = 1);
      _body = response.stream.listen(
        (bytes) {
          if (_closed || generation != _generation) return;
          resetIdle();
          try {
            parser.add(bytes);
          } on FormatException {
            _reconnect(generation);
          }
        },
        onError: (Object error, StackTrace stack) => _reconnect(generation),
        onDone: () => _reconnect(generation),
        cancelOnError: true,
      );
    } catch (_) {
      _reconnect(generation);
    } finally {
      if (generation == _generation) _connecting = false;
    }
  }

  static void _discard(http.StreamedResponse response) {
    unawaited(response.stream.listen((_) {}, onError: (Object _) {}).cancel());
  }

  void _abortConnection() {
    final abort = _abort;
    _abort = null;
    if (abort != null && !abort.isCompleted) abort.complete();
    final body = _body;
    _body = null;
    if (body != null) unawaited(body.cancel());
    _handshake?.cancel();
    _idle?.cancel();
    _stable?.cancel();
  }

  void _reconnect(int generation, {Duration? retryAfter}) {
    if (_closed || generation != _generation) return;
    _generation++;
    _connecting = false;
    _abortConnection();
    var delay = Duration(seconds: _retrySeconds);
    if (retryAfter != null && retryAfter > delay) delay = retryAfter;
    _retrySeconds = (_retrySeconds * 2).clamp(1, 30);
    _retry?.cancel();
    _retry = Timer(delay, () => unawaited(_connect()));
  }

  void close() => _stop();

  void _stop({bool closeController = true}) {
    if (_closed) return;
    _closed = true;
    _generation++;
    _retry?.cancel();
    _abortConnection();
    onClosed?.call();
    if (closeController) unawaited(_controller.close());
  }
}

/// Bounds buffering before decoding, including a stream with no line endings.
class _QueueEventParser {
  _QueueEventParser(this.changed);
  final void Function() changed;
  final _line = <int>[];
  int _eventBytes = 0;
  bool _skipLf = false;
  bool _firstLine = true;
  String _event = '';
  bool _data = false;
  static const _maxLineBytes = 4096;
  static const _maxEventBytes = 16384;

  void add(List<int> bytes) {
    for (final byte in bytes) {
      if (_skipLf) {
        _skipLf = false;
        if (byte == 10) continue;
      }
      if (++_eventBytes > _maxEventBytes) {
        throw const FormatException('SSE event exceeds limit');
      }
      if (byte == 10 || byte == 13) {
        _finishLine();
        _skipLf = byte == 13;
      } else {
        if (_line.length >= _maxLineBytes) {
          throw const FormatException('SSE line exceeds limit');
        }
        _line.add(byte);
      }
    }
  }

  void _finishLine() {
    var line = utf8.decode(_line);
    _line.clear();
    if (_firstLine) {
      _firstLine = false;
      if (line.startsWith('\uFEFF')) line = line.substring(1);
    }
    if (line.isEmpty) {
      if (_event == 'queue-changed' && _data) changed();
      _event = '';
      _data = false;
      _eventBytes = 0;
      return;
    }
    if (line.startsWith(':')) return;
    final colon = line.indexOf(':');
    final field = colon < 0 ? line : line.substring(0, colon);
    var value = colon < 0 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    if (field == 'event') _event = value;
    if (field == 'data') _data = true;
  }
}
