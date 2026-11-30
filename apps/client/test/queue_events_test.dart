import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fake_async/fake_async.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_events.dart';

final endpoint = Uri.parse('http://127.0.0.1:8787/api/queue/events');
http.StreamedResponse events(Stream<List<int>> stream) => http.StreamedResponse(
  stream,
  200,
  headers: {'content-type': 'text/event-stream; charset=utf-8'},
);

void eventTest(String name, void Function(FakeAsync) run) {
  test(
    name,
    () => fakeAsync((tester) {
      run(tester);
      tester.flushMicrotasks();
      expect(
        tester.nonPeriodicTimerCount,
        0,
        reason: 'No retry/watchdog survives cleanup',
      );
      expect(tester.periodicTimerCount, 0);
    }),
  );
}

void main() {
  eventTest(
    'subscription is cold, parses chunked UTF-8/CRLF and stays on one idle request',
    (tester) {
      final body = StreamController<List<int>>();
      var requests = 0;
      var notifications = 0;
      final client = MockClient.streaming((request, _) async {
        requests++;
        expect(request.method, 'GET');
        expect(request.url, endpoint);
        expect(request.followRedirects, false);
        expect(request.headers['Accept'], 'text/event-stream');
        return events(body.stream);
      });
      final watcher = QueueEvents(client: client, uri: endpoint);
      expect(requests, 0);
      final subscription = watcher.stream.listen((_) => notifications++);
      tester.flushMicrotasks();
      final initial = utf8.encode(
        '\uFEFF: grün\r\nid: epoch:1\r\nevent: queue-changed\r\ndata: {}\r\n\r\n',
      );
      for (final byte in initial) {
        body.add([byte]);
      }
      tester.flushMicrotasks();
      expect(notifications, 1);
      body.add(
        utf8.encode(
          'event: ignored\ndata: {}\n\nevent: queue-changed\n\nevent: queue-changed\ndata: {}\n\n',
        ),
      );
      tester.flushMicrotasks();
      expect(notifications, 2);
      for (var i = 0; i < 5; i++) {
        body.add(utf8.encode(': keepalive\n\n'));
        tester.flushMicrotasks();
        tester.elapse(const Duration(seconds: 20));
        tester.flushMicrotasks();
      }
      expect(requests, 1);
      expect(notifications, 2);
      unawaited(subscription.cancel());
      tester.flushMicrotasks();
      unawaited(body.close());
      tester.flushMicrotasks();
      client.close();
      tester.flushMicrotasks();
      tester.flushMicrotasks();
    },
  );

  eventTest('EOF reconnect uses increasing delays and cancel stops retries', (
    tester,
  ) {
    var requests = 0;
    final client = MockClient.streaming((request, _) async {
      requests++;
      return events(const Stream.empty());
    });
    final watcher = QueueEvents(client: client, uri: endpoint);
    final subscription = watcher.stream.listen((_) {});
    tester.flushMicrotasks();
    expect(requests, 1);
    tester.elapse(const Duration(seconds: 1));
    tester.flushMicrotasks();
    expect(requests, 2);
    tester.elapse(const Duration(seconds: 1));
    tester.flushMicrotasks();
    expect(requests, 2);
    tester.elapse(const Duration(seconds: 1));
    tester.flushMicrotasks();
    expect(requests, 3);
    unawaited(subscription.cancel());
    tester.flushMicrotasks();
    tester.elapse(const Duration(minutes: 1));
    tester.flushMicrotasks();
    expect(requests, 3);
    client.close();
    tester.flushMicrotasks();
  });

  eventTest('rate limit Retry-After is honored before a new GET', (tester) {
    var requests = 0;
    var bodyCancelled = false;
    final body = StreamController<List<int>>(
      onCancel: () => bodyCancelled = true,
    );
    final client = MockClient.streaming((request, _) async {
      requests++;
      return requests == 1
          ? http.StreamedResponse(
              const Stream.empty(),
              429,
              headers: {'retry-after': '30'},
            )
          : events(body.stream);
    });
    final watcher = QueueEvents(client: client, uri: endpoint);
    final subscription = watcher.stream.listen((_) {});
    tester.flushMicrotasks();
    tester.elapse(const Duration(seconds: 29));
    tester.flushMicrotasks();
    expect(requests, 1);
    tester.elapse(const Duration(seconds: 1));
    tester.flushMicrotasks();
    expect(requests, 2);
    unawaited(subscription.cancel());
    tester.flushMicrotasks();
    expect(bodyCancelled, true);
    unawaited(body.close());
    tester.flushMicrotasks();
    client.close();
    tester.flushMicrotasks();
  });

  eventTest(
    'cancel aborts pending handshake, cancels its timer and disposes a late response',
    (tester) {
      final pending = Completer<http.StreamedResponse>();
      var aborted = false;
      var discarded = false;
      var requests = 0;
      final body = StreamController<List<int>>(
        onCancel: () => discarded = true,
      );
      final client = MockClient.streaming((request, _) {
        requests++;
        (request as http.Abortable).abortTrigger!.then((_) => aborted = true);
        return pending.future;
      });
      final watcher = QueueEvents(client: client, uri: endpoint);
      final subscription = watcher.stream.listen((_) {});
      tester.flushMicrotasks();
      unawaited(subscription.cancel());
      tester.flushMicrotasks();
      tester.flushMicrotasks();
      expect(aborted, true);
      tester.elapse(const Duration(minutes: 1));
      tester.flushMicrotasks();
      expect(requests, 1);
      pending.complete(events(body.stream));
      tester.flushMicrotasks();
      expect(discarded, true);
      unawaited(body.close());
      tester.flushMicrotasks();
      client.close();
      tester.flushMicrotasks();
      tester.flushMicrotasks();
    },
  );

  eventTest(
    'handshake and idle watchdogs reconnect stalled connections safely',
    (tester) {
      final pending = Completer<http.StreamedResponse>();
      final bodies = <StreamController<List<int>>>[];
      var requests = 0;
      var handshakeAborted = false;
      final client = MockClient.streaming((request, _) {
        requests++;
        if (requests == 1) {
          (request as http.Abortable).abortTrigger!.then(
            (_) => handshakeAborted = true,
          );
          return pending.future;
        }
        final body = StreamController<List<int>>();
        bodies.add(body);
        return Future.value(events(body.stream));
      });
      final watcher = QueueEvents(
        client: client,
        uri: endpoint,
        handshakeTimeout: const Duration(seconds: 2),
        idleTimeout: const Duration(seconds: 3),
      );
      final subscription = watcher.stream.listen((_) {});
      tester.flushMicrotasks();
      tester.elapse(const Duration(seconds: 2));
      tester.flushMicrotasks();
      expect(handshakeAborted, true);
      expect(requests, 1);
      tester.elapse(const Duration(seconds: 1));
      tester.flushMicrotasks();
      expect(requests, 2);
      tester.elapse(const Duration(seconds: 3));
      tester.flushMicrotasks();
      expect(requests, 2);
      tester.elapse(const Duration(seconds: 2));
      tester.flushMicrotasks();
      expect(requests, 3);
      unawaited(subscription.cancel());
      tester.flushMicrotasks();
      pending.complete(events(const Stream.empty()));
      tester.flushMicrotasks();
      for (final body in bodies) {
        unawaited(body.close());
        tester.flushMicrotasks();
      }
      client.close();
      tester.flushMicrotasks();
      tester.flushMicrotasks();
    },
  );

  eventTest(
    'oversized lines, oversized events and invalid UTF-8 discard the stream',
    (tester) {
      for (final invalid in [
        List.filled(4097, 97),
        utf8.encode(
          List.filled(5, 'data: ${List.filled(4080, 'x').join()}\n').join(),
        ),
        [255, 10],
      ]) {
        var cancelled = false;
        var notifications = 0;
        var requests = 0;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        final client = MockClient.streaming((request, _) async {
          requests++;
          return events(body.stream);
        });
        final watcher = QueueEvents(client: client, uri: endpoint);
        final subscription = watcher.stream.listen((_) => notifications++);
        tester.flushMicrotasks();
        body.add(invalid);
        tester.flushMicrotasks();
        expect(cancelled, true);
        expect(notifications, 0);
        expect(requests, 1);
        unawaited(subscription.cancel());
        tester.flushMicrotasks();
        unawaited(body.close());
        tester.flushMicrotasks();
        client.close();
        tester.flushMicrotasks();
        tester.flushMicrotasks();
      }
    },
  );

  eventTest(
    'repository close aborts all active event subscriptions and never reopens',
    (tester) {
      var requests = 0;
      var aborted = 0;
      var cancelled = 0;
      final bodies = <StreamController<List<int>>>[];
      final client = MockClient.streaming((request, _) async {
        requests++;
        (request as http.Abortable).abortTrigger!.then((_) => aborted++);
        final body = StreamController<List<int>>(onCancel: () => cancelled++);
        bodies.add(body);
        return events(body.stream);
      });
      final repository = HttpQueueRepository(client: client);
      final first = repository.watchQueue().listen((_) {});
      final second = repository.watchQueue().listen((_) {});
      tester.flushMicrotasks();
      expect(requests, 2);
      repository.close();
      tester.flushMicrotasks();
      expect(aborted, 2);
      expect(cancelled, 2);
      unawaited(first.cancel());
      tester.flushMicrotasks();
      unawaited(second.cancel());
      tester.flushMicrotasks();
      var closedEmpty = false;
      repository.watchQueue().isEmpty.then((value) => closedEmpty = value);
      tester.flushMicrotasks();
      expect(closedEmpty, true);
      tester.elapse(const Duration(minutes: 1));
      tester.flushMicrotasks();
      expect(requests, 2);
      for (final body in bodies) {
        unawaited(body.close());
        tester.flushMicrotasks();
      }
    },
  );
}
