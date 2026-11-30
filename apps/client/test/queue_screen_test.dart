import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/domain/playback.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';

const track = Track(
  id: 'demo-2',
  title: 'Golden Hour',
  artist: 'Demo Ensemble',
  durationMs: 192000,
);
const other = Track(
  id: 'demo-3',
  title: 'Afterglow',
  artist: 'Studio Friends',
  durationMs: 238000,
);

class TestRepository extends QueueRepository {
  @override
  String get endpoint => 'http://127.0.0.1:8787';
  final items = <QueueItem>[];
  final requestIds = <String>[];
  Track? current;
  Completer<QueueItem>? pendingAdd;
  QueueRequestException? addError;
  QueueRequestException? readError;

  @override
  Future<List<Track>> search(String query) async {
    if (readError != null) throw readError!;
    return [track, other]
        .where((item) => item.title.toLowerCase().contains(query.toLowerCase()))
        .toList();
  }

  @override
  Future<QueueSnapshot> queue() async {
    if (readError != null) throw readError!;
    return QueueSnapshot(currentlyPlaying: current, items: items);
  }

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async {
    requestIds.add(requestId);
    if (addError != null) throw addError!;
    final item = pendingAdd != null
        ? await pendingAdd!.future
        : QueueItem(
            id: 'server-${items.length}',
            track: track,
            addedAt: DateTime.utc(2026),
          );
    items.add(item);
    return item;
  }
}

class LiveDisconnectedRepository extends TestRepository {
  @override
  Future<QueueConnection> connection() async => const QueueConnection(
    mode: 'spotify',
    configured: true,
    connected: false,
  );
}

class TimedRepository extends TestRepository {
  PlaybackSnapshot sample = const PlaybackSnapshot(
    currentlyPlaying: track,
    isPlaying: false,
    progressMs: 60000,
    durationMs: 192000,
  );
  bool playbackError = false;
  int playbackReads = 0;

  @override
  Future<QueueConnection> connection() async =>
      const QueueConnection(mode: 'spotify', configured: true, connected: true);

  @override
  Future<PlaybackSnapshot> playback() async {
    playbackReads++;
    if (playbackError) throw const QueueRequestException('Unavailable');
    return sample;
  }
}

void main() {
  void largeScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets(
    'confirmed API request preserves current song and server entry ID',
    (tester) async {
      largeScreen(tester);
      final repository = TestRepository()..current = other;
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-demo-2')));
      await tester.pumpAndSettle();
      expect(repository.current, same(other));
      expect(repository.requestIds.length, 1);
      expect(find.byKey(const Key('queue-server-0')), findsOneWidget);
      expect(find.text('1 Titel in der Warteschlange'), findsOneWidget);
      expect(find.text('Golden Hour · Hinzugefügt'), findsOneWidget);
      expect(find.byIcon(Icons.skip_next), findsNothing);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byIcon(Icons.pause), findsNothing);
    },
  );

  testWidgets('no current song is invented and API search filters results', (
    tester,
  ) async {
    largeScreen(tester);
    final repository = TestRepository();
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    expect(find.text('Keine Wiedergabe verbunden'), findsOneWidget);
    await tester.enterText(find.byKey(const Key('track-search')), 'afterglow');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('add-demo-3')), findsOneWidget);
    expect(find.byKey(const Key('add-demo-2')), findsNothing);
    expect(repository.items, isEmpty);
  });

  testWidgets(
    'pending request disables additional clicks until acknowledgement',
    (tester) async {
      largeScreen(tester);
      final repository = TestRepository()..pendingAdd = Completer<QueueItem>();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-demo-2')));
      await tester.pump();
      expect(find.text('Golden Hour · Wird übertragen'), findsOneWidget);
      final button = tester.widget<IconButton>(
        find.byKey(const Key('add-demo-2')),
      );
      expect(button.onPressed, isNull);
      expect(repository.requestIds.length, 1);
      expect(find.text('0 Titel in der Warteschlange'), findsOneWidget);
      repository.pendingAdd!.complete(
        QueueItem(id: 'confirmed', track: track, addedAt: DateTime.utc(2026)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('queue-confirmed')), findsOneWidget);
    },
  );

  testWidgets(
    'uncertain delivery is not shown as success or retried after refresh',
    (tester) async {
      largeScreen(tester);
      final repository = TestRepository()
        ..addError = const QueueRequestException(
          'Zeitüberschreitung.',
          deliveryUnknown: true,
        );
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('add-demo-2')));
      await tester.pumpAndSettle();
      expect(find.text('Golden Hour · Übertragung unklar'), findsOneWidget);
      expect(find.textContaining('Nicht erneut senden'), findsOneWidget);
      await tester.tap(find.byKey(const Key('refresh-queue')));
      await tester.pumpAndSettle();
      expect(repository.requestIds.length, 1);
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('add-demo-2')))
            .onPressed,
        isNull,
      );
      expect(find.text('0 Titel in der Warteschlange'), findsOneWidget);
    },
  );

  testWidgets('unavailable API shows error and allows a safe read retry', (
    tester,
  ) async {
    largeScreen(tester);
    final repository = TestRepository()
      ..readError = const QueueRequestException('Demo-API starten.');
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    expect(find.text('API nicht verbunden'), findsOneWidget);
    expect(find.text('Demo-API starten.'), findsNWidgets(2));
    expect(find.byKey(const Key('add-demo-2')), findsNothing);
    repository.readError = null;
    await tester.tap(find.text('Erneut laden').first);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('add-demo-2')), findsOneWidget);
  });

  testWidgets('small Windows window has no rendering exceptions', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(EventQueueApp(repository: TestRepository()));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('iPhone sized screen can search, enqueue and reach the queue', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repository = TestRepository();
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('track-search')), 'Golden');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('add-demo-3')), findsNothing);
    await tester.ensureVisible(find.byKey(const Key('add-demo-2')));
    await tester.tap(find.byKey(const Key('add-demo-2')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('queue-count')));
    await tester.pumpAndSettle();
    expect(find.text('1 Titel in der Warteschlange'), findsOneWidget);
    expect(repository.requestIds.length, 1);
    expect(find.text('Keine Wiedergabe verbunden'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'latest request announces pending, confirmation and uncertainty',
    (tester) async {
      largeScreen(tester);
      final semantics = tester.ensureSemantics();
      try {
        final repository = TestRepository()
          ..pendingAdd = Completer<QueueItem>();
        await tester.pumpWidget(EventQueueApp(repository: repository));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('add-demo-2')));
        await tester.pump();
        final firstStatus = find.byKey(
          ValueKey('delivery-status-${repository.requestIds.single}'),
        );
        expect(
          tester.getSemantics(firstStatus),
          matchesSemantics(
            isLiveRegion: true,
            label: 'Golden Hour · Wird übertragen. Die API verarbeitet deinen Wunsch.',
          ),
        );
        repository.pendingAdd!.complete(
          QueueItem(id: 'announced', track: track, addedAt: DateTime.utc(2026)),
        );
        await tester.pumpAndSettle();
        const confirmedLabel =
            'Golden Hour · Hinzugefügt. Von der API bestätigt.';
        expect(
          tester.getSemantics(firstStatus),
          matchesSemantics(isLiveRegion: true, label: confirmedLabel),
        );
        expect(find.bySemanticsLabel(confirmedLabel), findsOneWidget);

        repository.pendingAdd = null;
        repository.addError = const QueueRequestException(
          'Zeitüberschreitung.',
          deliveryUnknown: true,
        );
        await tester.tap(find.byKey(const Key('add-demo-3')));
        await tester.pumpAndSettle();
        final latestStatus = find.byKey(
          ValueKey('delivery-status-${repository.requestIds.last}'),
        );
        expect(
          tester.getSemantics(latestStatus),
          matchesSemantics(
            isLiveRegion: true,
            label:
                'Afterglow · Übertragung unklar. Zeitüberschreitung. '
                'Nicht erneut senden; zuerst die Warteschlange prüfen. '
                'Dieser Titel bleibt in dieser App-Sitzung gesperrt.',
          ),
        );
        expect(
          tester.getSemantics(firstStatus),
          matchesSemantics(isLiveRegion: false, label: confirmedLabel),
        );
        expect(repository.requestIds.length, 2);
      } finally {
        semantics.dispose();
      }
    },
  );
  testWidgets(
    'Spotify source never falls back to demo labels when disconnected',
    (tester) async {
      largeScreen(tester);
      final repository = LiveDisconnectedRepository()
        ..readError = const QueueRequestException('Spotify verbinden.');
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.text('Spotify'), findsOneWidget);
      expect(find.text('Ohne Spotify'), findsNothing);
      expect(find.text('Lokale Demo'), findsNothing);
      expect(find.text('Spotify verbinden.'), findsNWidgets(2));
    },
  );

  testWidgets('connection details stay in the info dialog', (tester) async {
    largeScreen(tester);
    final repository = TestRepository();
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    expect(find.text(repository.endpoint), findsNothing);
    await tester.tap(find.byTooltip('Über diese Demo'));
    await tester.pumpAndSettle();
    expect(find.text(repository.endpoint), findsOneWidget);
    await tester.tap(find.text('Schließen'));
    await tester.pumpAndSettle();
    expect(find.text(repository.endpoint), findsNothing);
  });
  test('confirmed write stays confirmed when follow-up read fails', () async {
    final repository = TestRepository();
    final controller = QueueController(repository);
    addTearDown(controller.dispose);
    await controller.initialize();
    repository.pendingAdd = Completer<QueueItem>();
    final adding = controller.add(track);
    repository.readError = const QueueRequestException('API nicht erreichbar.');
    repository.pendingAdd!.complete(
      QueueItem(id: 'acknowledged', track: track, addedAt: DateTime.utc(2026)),
    );
    await adding;
    expect(controller.deliveries.single.status, DeliveryStatus.confirmed);
    expect(controller.snapshot!.items.single.id, 'acknowledged');
    expect(controller.queueError, isNotNull);
    expect(repository.requestIds.length, 1);
  });

  testWidgets(
    'timing bar is read only and uses playback title with its duration',
    (tester) async {
      largeScreen(tester);
      final repository = TimedRepository()..current = other;
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const Key('current-track'))).data,
        'Golden Hour',
      );
      expect(find.text('1:00 / 3:12'), findsOneWidget);
      expect(find.text('Noch 2:12'), findsOneWidget);
      expect(find.text('Pausiert'), findsOneWidget);
      expect(find.byType(Slider), findsNothing);
      final bar = find.byKey(const Key('playback-progress'));
      expect(
        tester.widget<LinearProgressIndicator>(bar).value,
        closeTo(60 / 192, 0.001),
      );
      await tester.tap(bar);
      await tester.drag(bar, const Offset(150, 0));
      await tester.pump();
      expect(repository.requestIds, isEmpty);
      expect(repository.playbackReads, 1);
      expect(repository.sample.progressMs, 60000);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'small screen shows timing, new track and unavailable state without overflow',
    (tester) async {
      tester.view.physicalSize = const Size(320, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = TimedRepository();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(find.text('Noch 2:12'), findsOneWidget);
      repository.sample = const PlaybackSnapshot(
        currentlyPlaying: other,
        isPlaying: false,
        progressMs: 1000,
        durationMs: 238000,
      );
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(
        tester.widget<Text>(find.byKey(const Key('current-track'))).data,
        'Afterglow',
      );
      expect(find.text('0:01 / 3:58'), findsOneWidget);
      repository.playbackError = true;
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(find.text('Zeitangabe veraltet'), findsOneWidget);
      expect(find.text('--:-- / --:--'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'timing semantics expose a passive value without a live announcement',
    (tester) async {
      largeScreen(tester);
      final semantics = tester.ensureSemantics();
      final repository = TimedRepository();
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(
        tester.getSemantics(find.byKey(const Key('playback-timeline'))),
        matchesSemantics(
          label: 'Songfortschritt',
          value: '1:00 von 3:12, noch 2:12. Pausiert',
        ),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      semantics.dispose();
    },
  );
}
