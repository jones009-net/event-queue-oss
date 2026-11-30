import 'dart:convert';

import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

String id(int index) => index.toRadixString(36).padLeft(22, 'A');
Map<String, dynamic> snapshot({
  int hidden = 0,
  int added = 0,
  String name = 'Playlist',
}) => {
  'mode': 'spotify',
  'revision': 'bounded-library',
  'canEdit': true,
  'hiddenIds': List.generate(hidden, id),
  'added': List.generate(
    added,
    (index) => {'id': id(index), 'name': name, 'owner': 'Owner'},
  ),
};
final largeSnapshot = snapshot(added: 500, name: List.filled(1000, '界').join());
final largeBytes = utf8.encode(jsonEncode(largeSnapshot));
const mib = 1024 * 1024;

void main() {
  test('library accepts 1200 and 2000 hidden IDs but rejects 2001', () {
    expect(
      PlaylistLibrarySnapshot.fromJson(snapshot(hidden: 1200)).hiddenIds.length,
      1200,
    );
    expect(
      PlaylistLibrarySnapshot.fromJson(snapshot(hidden: 2000)).hiddenIds.length,
      2000,
    );
    expect(
      () => PlaylistLibrarySnapshot.fromJson(snapshot(hidden: 2001)),
      throwsFormatException,
    );
  });

  test('library allows 500 added playlists and rejects 501', () {
    expect(
      PlaylistLibrarySnapshot.fromJson(snapshot(added: 500)).added.length,
      500,
    );
    expect(
      () => PlaylistLibrarySnapshot.fromJson(snapshot(added: 501)),
      throwsFormatException,
    );
  });

  test('valid UTF-8 library metadata over 1 MiB is accepted for reads and library writes', () async {
    expect(largeBytes.length, greaterThan(mib));
    expect(largeBytes.length, lessThan(2 * mib));
    final repository = HttpQueueRepository(
      client: MockClient(
        (request) async => http.Response.bytes(
          largeBytes,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    addTearDown(repository.close);
    expect((await repository.library()).added.length, 500);
    expect(
      (await repository.addLibrary(
        id(1),
        revision: 'bounded-library',
        requestId: 'large-library-add',
      )).added.length,
      500,
    );
  });

  test('library response over 2 MiB is rejected even without a content-length header', () async {
    final oversized = [
      ...largeBytes,
      ...List.filled(2 * mib + 1 - largeBytes.length, 32),
    ];
    final repository = HttpQueueRepository(
      client: MockClient.streaming((request, body) async {
        await body.drain<void>();
        final chunks = <List<int>>[];
        for (var start = 0; start < oversized.length; start += 65536) {
          chunks.add(
            oversized.sublist(
              start,
              (start + 65536).clamp(0, oversized.length),
            ),
          );
        }
        return http.StreamedResponse(
          Stream.fromIterable(chunks),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    addTearDown(repository.close);
    await expectLater(
      repository.library(),
      throwsA(
        isA<QueueRequestException>().having(
          (error) => error.deliveryUnknown,
          'unknown',
          false,
        ),
      ),
    );
  });

  test('other API responses retain the 1 MiB bound', () async {
    final bytes = utf8.encode(
      jsonEncode({
        'mode': 'spotify',
        'items': largeSnapshot['added'],
        'nextOffset': null,
      }),
    );
    expect(bytes.length, greaterThan(mib));
    expect(bytes.length, lessThan(2 * mib));
    final repository = HttpQueueRepository(
      client: MockClient(
        (request) async => http.Response.bytes(
          bytes,
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );
    addTearDown(repository.close);
    await expectLater(
      repository.playlists(),
      throwsA(isA<QueueRequestException>()),
    );
  });
}
