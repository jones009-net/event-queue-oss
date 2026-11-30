import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:event_queue_client/data/http_queue_repository.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';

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

class GuardRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final changes = StreamController<void>.broadcast(sync: true);
  final items = <QueueItem>[];
  final sent = <String>[];
  bool preventDuplicates = true;
  @override
  Stream<void> watchQueue() => changes.stream;
  @override
  Future<List<Track>> search(String query) async => [alpha, beta];
  @override
  Future<QueueSnapshot> queue() async => QueueSnapshot(
    currentlyPlaying: null,
    items: items,
    preventConsecutiveDuplicates: preventDuplicates,
  );
  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    sent.add(track.id);
    // The second response represents the server rejecting an adjacent repeat.
    if (sent.length == 2) {
      throw const QueueRequestException(
        'Dieser Titel wurde gerade angefragt. Füge zuerst einen anderen Song hinzu.',
        code: 'CONSECUTIVE_DUPLICATE',
      );
    }
    final item = QueueItem(
      id: 'entry-${sent.length}',
      track: track,
      addedAt: DateTime.utc(2026),
    );
    items.add(item);
    return item;
  }
}

void main() {
  test('duplicate conflict is known blocked, sanitized and never automatically retried', () async {
    var posts = 0;
    var policy = true;
    final repository = HttpQueueRepository(
      client: MockClient((request) async {
        if (request.method == 'POST') {
          posts++;
          return http.Response(
            jsonEncode({
              'mode': 'spotify',
              'error': {
                'code': 'CONSECUTIVE_DUPLICATE',
                'message': 'Untrusted server text must not appear',
              },
            }),
            409,
          );
        }
        return http.Response(
          jsonEncode({
            'mode': 'spotify',
            'currentlyPlaying': null,
            'items': [],
            'preventConsecutiveDuplicates': policy,
          }),
          200,
        );
      }),
    );
    addTearDown(repository.close);
    expect((await repository.queue()).preventConsecutiveDuplicates, true);
    await expectLater(
      repository.add(alpha, requestId: 'logical-duplicate-1'),
      throwsA(
        isA<QueueRequestException>()
            .having((e) => e.code, 'code', 'CONSECUTIVE_DUPLICATE')
            .having((e) => e.deliveryUnknown, 'deliveryUnknown', false)
            .having(
              (e) => e.message,
              'message',
              'Dieser Titel wurde gerade angefragt. Füge zuerst einen anderen Song hinzu.',
            ),
      ),
    );
    expect(posts, 1);
    policy = false;
    expect((await repository.queue()).preventConsecutiveDuplicates, false);
    expect(posts, 1);
  });

  test('blocked request stays known and does not locally prevent A B A or retry on reads', () async {
    final repository = GuardRepository();
    final controller = QueueController(repository);
    addTearDown(() async {
      controller.dispose();
      await repository.changes.close();
    });
    await controller.initialize();
    await controller.add(alpha);
    expect(controller.snapshot!.preventConsecutiveDuplicates, true);
    await controller.add(alpha);
    expect(controller.deliveries.first.status, DeliveryStatus.blocked);
    expect(controller.snapshot!.items.length, 1);
    await controller.refreshQueue();
    expect(repository.sent, ['alpha', 'alpha']);
    expect(controller.canAdd(alpha), true);
    await controller.add(beta);
    await controller.add(alpha);
    expect(repository.sent, ['alpha', 'alpha', 'beta', 'alpha']);
    expect(controller.snapshot!.items.map((item) => item.track.id), [
      'alpha',
      'beta',
      'alpha',
    ]);
    expect(controller.deliveries.first.status, DeliveryStatus.confirmed);
    expect(controller.snapshot!.preventConsecutiveDuplicates, true);
  });

  testWidgets(
    'duplicate prevention has a clear result and policy hint updates through events',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = GuardRepository();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('duplicate-guard-hint')), findsOneWidget);
      await tester.tap(find.byKey(const Key('add-alpha')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-alpha')));
      await tester.pumpAndSettle();
      expect(find.text('Alpha · Doppelter Wunsch verhindert'), findsOneWidget);
      expect(find.text('Alpha · Abgelehnt'), findsNothing);
      expect(find.text('Alpha · Übertragung unklar'), findsNothing);
      expect(find.text('1 Titel in der Warteschlange'), findsOneWidget);
      expect(repository.sent, ['alpha', 'alpha']);
      repository.preventDuplicates = false;
      repository.changes.add(null);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('duplicate-guard-hint')), findsNothing);
      expect(repository.sent, ['alpha', 'alpha']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await repository.changes.close();
    },
  );
}
