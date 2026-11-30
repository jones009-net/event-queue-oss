import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/features/queue/played_history_badge.dart';
import 'package:event_queue_client/features/queue/queued_track_badge.dart';
import 'package:event_queue_client/features/queue/queue_controller.dart';
import 'package:event_queue_client/main.dart';

import 'played_history_test.dart' as fixture;

class PresenceRepository extends fixture.HistoryRepository {
  List<QueueItem> actual = [fixture.entry('actual')];
  List<PlanItem> planned = [];
  int version = 0;

  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(currentlyPlaying: null, items: actual);

  @override
  Future<PlanSnapshot> plan() async =>
      PlanSnapshot(mode: 'demo', revision: 'plan-$version', items: planned);
}

void main() {
  testWidgets(
    'queued rows are brighter by exact ID, update in an open playlist and clear through events',
    (tester) async {
      final repository = PresenceRepository()
        ..current = fixture.historyState(empty: true);
      addTearDown(repository.events.close);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      Material row(String id) =>
          tester.widget<Material>(find.byKey(ValueKey('track-row-$id')));
      expect(row('a').color, const Color(0xFF30363D));
      expect(row('b').color, Colors.transparent);
      expect(find.text('In Warteschlange'), findsNWidgets(2));
      expect(
        tester.widget<IconButton>(find.byKey(const Key('add-a'))).onPressed,
        isNotNull,
      );

      await tester.tap(find.byKey(const Key('playlist-owned')));
      await tester.pumpAndSettle();
      expect(row('a').color, const Color(0xFF30363D));
      final reads = (repository.searchReads, repository.playlistReads);
      repository.actual = [];
      repository.version++;
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(row('a').color, Colors.transparent);
      expect(find.byType(QueuedTrackBadge), findsNothing);
      expect((repository.searchReads, repository.playlistReads), reads);
    },
  );

  testWidgets(
    'played and queued or planned indicators remain together on every loaded surface',
    (tester) async {
      final repository = PresenceRepository()
        ..planned = [PlanItem(item: fixture.entry('planned'))];
      addTearDown(repository.events.close);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<Material>(find.byKey(const ValueKey('track-row-a')))
            .color,
        const Color(0xFF2C4337),
      );
      expect(find.byType(PlayedHistoryBadge), findsNWidgets(3));
      expect(find.text('In Warteschlange · in Planung'), findsNWidgets(3));
      final plan = tester.widget<Container>(
        find.byKey(const ValueKey('plan-planned')),
      );
      final queue = tester.widget<Container>(
        find.byKey(const ValueKey('queue-actual')),
      );
      expect((plan.decoration as BoxDecoration).color, const Color(0xFF2C4337));
      expect(
        (queue.decoration as BoxDecoration).color,
        const Color(0xFF2C4337),
      );
      await tester.tap(find.byKey(const Key('playlist-owned')));
      await tester.pumpAndSettle();
      expect(find.byType(PlayedHistoryBadge), findsNWidgets(3));
      expect(find.text('In Warteschlange · in Planung'), findsNWidgets(3));
    },
  );

  testWidgets(
    'unknown and stale presence have honest labels and bounded text',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 160,
              child: Column(
                children: const [
                  QueuedTrackBadge(
                    presence: QueuePresence(uncertain: true),
                    trackTitle: 'Unklar',
                  ),
                  QueuedTrackBadge(
                    presence: QueuePresence(queuedCount: 1, stale: true),
                    trackTitle: 'Veraltet',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      expect(find.text('Einreihung unklar'), findsOneWidget);
      expect(find.text('Zuletzt in Warteschlange'), findsOneWidget);
      expect(find.text('In Warteschlange'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'queued and played labels fit a 320px window without changing add controls',
    (tester) async {
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final repository = PresenceRepository()
        ..planned = [PlanItem(item: fixture.entry('planned'))];
      addTearDown(repository.events.close);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('add-a')));
      await tester.pumpAndSettle();
      expect(find.byType(PlayedHistoryBadge), findsWidgets);
      expect(find.byType(QueuedTrackBadge), findsWidgets);
      expect(
        tester.widget<IconButton>(find.byKey(const Key('add-a'))).onPressed,
        isNotNull,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
