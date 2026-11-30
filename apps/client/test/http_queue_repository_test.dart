import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';

const trackJson = {
  'id': 'demo-2',
  'title': 'Golden Hour',
  'artist': 'Demo Ensemble',
  'durationMs': 192000,
};
const track = Track(
  id: 'demo-2',
  title: 'Golden Hour',
  artist: 'Demo Ensemble',
  durationMs: 192000,
);
Map<String, Object> entryJson(String id) => {
  'id': id,
  'track': trackJson,
  'addedAt': '2026-11-15T00:00:00.000Z',
};

http.Response response(Object data, {int status = 200}) => http.Response(
  jsonEncode(data),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

Matcher uncertain(bool expected) => isA<QueueRequestException>().having(
  (error) => error.deliveryUnknown,
  'deliveryUnknown',
  expected,
);

void main() {
  late HttpQueueRepository repository;
  late Future<http.Response> Function(http.Request request) handle;

  setUp(() {
    repository = HttpQueueRepository(
      baseUri: Uri.parse('http://127.0.0.1:8787'),
      client: MockClient((request) => handle(request)),
    );
  });
  tearDown(() => repository.close());

  test('Spotify payload preserves source, artwork and song links', () async {
    handle = (request) async => response(
      request.url.path == '/api/tracks'
          ? {
              'mode': 'spotify',
              'tracks': [
                {
                  ...trackJson,
                  'spotifyUrl':
                      'https://open.spotify.com/track/AAAAAAAAAAAAAAAAAAAAAA',
                  'imageUrl': 'https://i.scdn.co/image/test',
                },
              ],
            }
          : {
              'mode': 'spotify',
              'currentlyPlaying': trackJson,
              'items': [entryJson('live-entry')],
            },
    );
    final results = await repository.search('live');
    expect(
      results.single.spotifyUrl,
      startsWith('https://open.spotify.com/track/'),
    );
    expect(results.single.imageUrl, 'https://i.scdn.co/image/test');
    final queue = await repository.queue();
    expect(queue.mode, 'spotify');
    expect(queue.currentlyPlaying?.id, 'demo-2');
  });
  test('native default uses loopback and web default uses the page origin', () {
    expect(
      defaultApiBaseUri(configured: '', isWeb: false).toString(),
      'http://127.0.0.1:8787',
    );
    expect(
      defaultApiBaseUri(
        configured: '',
        isWeb: true,
        pageUri: Uri.parse('https://event.example:8443/app/?x=1'),
      ).toString(),
      'https://event.example:8443',
    );
  });

  test('explicit API_BASE_URL overrides both native and web defaults', () {
    for (final web in [false, true]) {
      expect(
        defaultApiBaseUri(
          configured: 'https://api.example',
          isWeb: web,
          pageUri: Uri.parse('https://event.example'),
        ).toString(),
        'https://api.example',
      );
    }
  });

  test(
    'constructor rejects credentials, non-HTTP origins and endpoint paths',
    () {
      for (final value in [
        'file:///tmp/app',
        'https://name:secret@example.com',
        'http://example.com/api',
        'http://example.com?x=1',
        'http://example.com#x',
      ]) {
        expect(
          () => HttpQueueRepository(baseUri: Uri.parse(value)),
          throwsArgumentError,
        );
      }
    },
  );

  test('search sends encoded query and formats server duration', () async {
    handle = (request) async {
      expect(request.method, 'GET');
      expect(request.url.path, '/api/tracks');
      expect(request.url.queryParameters['q'], 'Tür & Licht');
      expect(request.followRedirects, false);
      return response({
        'mode': 'demo',
        'tracks': [trackJson],
      });
    };
    final results = await repository.search('Tür & Licht');
    expect(results.single.id, 'demo-2');
    expect(results.single.duration, '3:12');
  });

  test(
    'queue retains server IDs and nullable current song for duplicate tracks',
    () async {
      handle = (request) async => response({
        'mode': 'demo',
        'currentlyPlaying': null,
        'items': [entryJson('entry-a'), entryJson('entry-b')],
      });
      final snapshot = await repository.queue();
      expect(snapshot.currentlyPlaying, isNull);
      expect(snapshot.items.map((item) => item.id), ['entry-a', 'entry-b']);
      expect(snapshot.items.map((item) => item.track.id), ['demo-2', 'demo-2']);
    },
  );

  test('add only posts track ID and supplied stable idempotency key', () async {
    var requests = 0;
    handle = (request) async {
      requests++;
      expect(request.method, 'POST');
      expect(request.url.path, '/api/queue');
      expect(request.headers['Idempotency-Key'], 'logical-request-1');
      expect(request.headers['Content-Type'], startsWith('application/json'));
      expect(jsonDecode(request.body), {'trackId': 'demo-2'});
      expect(request.followRedirects, false);
      return response({
        'mode': 'demo',
        'item': entryJson('server-entry'),
        'replayed': false,
      }, status: 201);
    };
    final result = await repository.add(track, requestId: 'logical-request-1');
    expect(result.id, 'server-entry');
    expect(requests, 1);
  });

  test(
    'a received validation rejection differs from uncertain server errors',
    () async {
      handle = (request) async => response({
        'error': {'code': 'INVALID_TRACK'},
      }, status: 400);
      await expectLater(
        repository.add(track, requestId: 'request-400'),
        throwsA(uncertain(false)),
      );
      var requests = 0;
      handle = (request) async {
        requests++;
        return response({
          'error': {'code': 'INTERNAL_ERROR'},
        }, status: 503);
      };
      await expectLater(
        repository.add(track, requestId: 'request-503'),
        throwsA(uncertain(true)),
      );
      expect(requests, 1);
    },
  );

  test('POST timeout aborts the request without an automatic retry', () async {
    var requests = 0;
    var aborted = false;
    final client = MockClient.streaming((request, body) async {
      requests++;
      expect(request, isA<http.Abortable>());
      await body.drain<void>();
      await (request as http.Abortable).abortTrigger;
      aborted = true;
      throw http.RequestAbortedException(request.url);
    });
    repository.close();
    repository = HttpQueueRepository(
      client: client,
      timeout: const Duration(milliseconds: 50),
    );
    await expectLater(
      repository.add(track, requestId: 'timeout-request'),
      throwsA(uncertain(true)),
    );
    await Future<void>.delayed(Duration.zero);
    expect(aborted, true);
    expect(requests, 1);
  });

  test(
    'successful HTTP response with malformed acknowledgement stays uncertain',
    () async {
      handle = (request) async =>
          response({'mode': 'demo', 'item': {}}, status: 201);
      await expectLater(
        repository.add(track, requestId: 'bad-response'),
        throwsA(uncertain(true)),
      );
    },
  );

  test(
    'network errors and incompatible API never return fixture data',
    () async {
      handle = (request) async => response({
        'mode': 'unsupported',
        'tracks': [trackJson],
      });
      await expectLater(
        repository.search(''),
        throwsA(isA<QueueRequestException>()),
      );
      handle = (request) async =>
          throw http.ClientException('Network unavailable');
      await expectLater(repository.queue(), throwsA(uncertain(false)));
      await expectLater(
        repository.add(track, requestId: 'network-error'),
        throwsA(uncertain(true)),
      );
    },
  );

  test('redirect is not followed or retried after a mutation', () async {
    var requests = 0;
    handle = (request) async {
      requests++;
      expect(request.followRedirects, false);
      return http.Response(
        '',
        307,
        headers: {'location': 'https://elsewhere.example'},
      );
    };
    await expectLater(
      repository.add(track, requestId: 'redirect-request'),
      throwsA(uncertain(true)),
    );
    expect(requests, 1);
  });

  test(
    'response body is bounded even when content length is missing',
    () async {
      var aborted = false;
      repository.close();
      repository = HttpQueueRepository(
        client: MockClient.streaming((request, body) async {
          (request as http.Abortable).abortTrigger!.then((_) => aborted = true);
          return http.StreamedResponse(
            Stream.fromIterable([
              List.filled(1024 * 1024, 32),
              [32],
            ]),
            200,
          );
        }),
      );
      await expectLater(repository.queue(), throwsA(uncertain(false)));
      await Future<void>.delayed(Duration.zero);
      expect(aborted, true);
    },
  );

  test('declared oversized mutation acknowledgement stays uncertain', () async {
    repository.close();
    repository = HttpQueueRepository(
      client: MockClient.streaming(
        (request, body) async => http.StreamedResponse(
          const Stream.empty(),
          201,
          contentLength: 1024 * 1024 + 1,
        ),
      ),
    );
    await expectLater(
      repository.add(track, requestId: 'oversize-request'),
      throwsA(uncertain(true)),
    );
  });

  test('timeout also bounds a stalled response body', () async {
    repository.close();
    final stream = StreamController<List<int>>();
    addTearDown(stream.close);
    repository = HttpQueueRepository(
      timeout: const Duration(milliseconds: 50),
      client: MockClient.streaming((request, body) async {
        (request as http.Abortable).abortTrigger!.then((_) => stream.close());
        return http.StreamedResponse(stream.stream, 201);
      }),
    );
    await expectLater(
      repository.add(track, requestId: 'body-timeout'),
      throwsA(uncertain(true)),
    );
  });

  test('playback reads actual timing only through GET', () async {
    var calls = 0;
    handle = (request) async {
      calls++;
      expect(request.method, 'GET');
      expect(request.url.path, '/api/playback');
      expect(request.body, isEmpty);
      return response({
        'mode': 'spotify',
        'currentlyPlaying': trackJson,
        'isPlaying': true,
        'progressMs': 42000,
        'durationMs': 192000,
        'timestamp': 1,
        'observedAt': 1000,
      });
    };
    final playback = await repository.playback();
    expect(playback.currentlyPlaying?.id, 'demo-2');
    expect(playback.progressMs, 42000);
    expect(playback.durationMs, 192000);
    expect(playback.isPlaying, true);
    expect(calls, 1);
  });

  test(
    'invalid playback is rejected and a rate limit preserves Retry-After',
    () async {
      handle = (request) async => response({
        'mode': 'spotify',
        'currentlyPlaying': trackJson,
        'isPlaying': true,
        'progressMs': -1,
        'durationMs': 192000,
      });
      await expectLater(
        repository.playback(),
        throwsA(isA<QueueRequestException>()),
      );
      handle = (request) async =>
          http.Response('{}', 429, headers: {'retry-after': '30'});
      await expectLater(
        repository.playback(),
        throwsA(
          isA<QueueRequestException>()
              .having(
                (e) => e.retryAfter,
                'retryAfter',
                const Duration(seconds: 30),
              )
              .having((e) => e.deliveryUnknown, 'deliveryUnknown', false),
        ),
      );
    },
  );
}
