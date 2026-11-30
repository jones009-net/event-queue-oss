import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:event_queue_client/main.dart';

import 'planning_queue_test.dart' as fixture;

void main() {
  void desktop(WidgetTester tester) {
    tester.view.physicalSize = const Size(1440, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets(
    'drag handle changes real planning order without sending any track',
    (tester) async {
      desktop(tester);
      final repository = fixture.PlanningRepository()
        ..plannedItems.addAll([
          fixture.planned('one', fixture.a),
          fixture.planned('two', fixture.b),
          fixture.planned('three', fixture.c),
        ]);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      final handle = find.byKey(const ValueKey('plan-drag-one'));
      await tester.ensureVisible(handle);
      final start = tester.getCenter(handle);
      final dropArea = tester.getRect(find.byKey(const Key('reorder-plan')));
      final gesture = await tester.startGesture(start);
      await tester.pump();
      await gesture.moveBy(const Offset(0, 20));
      await tester.pump(const Duration(milliseconds: 80));
      await gesture.moveTo(Offset(start.dx, dropArea.bottom - 3));
      await tester.pump(const Duration(milliseconds: 1000));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(repository.moves, isNotEmpty);
      expect(repository.plannedItems.map((entry) => entry.id), [
        'two',
        'one',
        'three',
      ]);
      expect(repository.actualItems, isEmpty);
      expect(repository.direct, isEmpty);
      expect(repository.sends, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await repository.events.close();
    },
  );

  testWidgets(
    'server revision changed during a drag cannot move a different entry',
    (tester) async {
      desktop(tester);
      final repository = fixture.PlanningRepository()
        ..plannedItems.addAll([
          fixture.planned('one', fixture.a),
          fixture.planned('two', fixture.b),
          fixture.planned('three', fixture.c),
        ]);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      final handle = find.byKey(const ValueKey('plan-drag-one'));
      await tester.ensureVisible(handle);
      final start = tester.getCenter(handle);
      final gesture = await tester.startGesture(start);
      await tester.pump();
      await gesture.moveBy(const Offset(0, 25));
      await tester.pump(const Duration(milliseconds: 100));
      repository.revision++;
      repository.events.add(null);
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      await gesture.moveTo(start + const Offset(0, 270));
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(repository.moves, isEmpty);
      expect(repository.plannedItems.map((entry) => entry.id), [
        'one',
        'two',
        'three',
      ]);
      expect(repository.actualItems, isEmpty);
      expect(repository.direct, isEmpty);
      expect(repository.sends, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await repository.events.close();
    },
  );
  testWidgets(
    'modern end and start callbacks map to correct server positions',
    (tester) async {
      desktop(tester);
      final repository = fixture.PlanningRepository()
        ..plannedItems.addAll([
          fixture.planned('one', fixture.a),
          fixture.planned('two', fixture.b),
          fixture.planned('three', fixture.c),
        ]);
      await tester.pumpWidget(EventQueueApp(repository: repository));
      await tester.pumpAndSettle();
      var list = tester.widget<ReorderableListView>(
        find.byKey(const Key('reorder-plan')),
      );
      list.onReorderStart!(0);
      list.onReorderItem!(0, 2);
      await tester.pumpAndSettle();
      expect(repository.plannedItems.map((entry) => entry.id), [
        'two',
        'three',
        'one',
      ]);
      expect(repository.moves.last.$1, 'one');
      expect(repository.moves.last.$2, isNull);
      list = tester.widget<ReorderableListView>(
        find.byKey(const Key('reorder-plan')),
      );
      list.onReorderStart!(2);
      list.onReorderItem!(2, 0);
      await tester.pumpAndSettle();
      expect(repository.plannedItems.map((entry) => entry.id), [
        'one',
        'two',
        'three',
      ]);
      expect(repository.actualItems, isEmpty);
      expect(repository.direct, isEmpty);
      expect(repository.sends, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await repository.events.close();
    },
  );

  testWidgets('dragging at a long plan edge scrolls its bounded viewport', (
    tester,
  ) async {
    desktop(tester);
    final repository = fixture.PlanningRepository();
    for (var index = 0; index < 15; index++) {
      repository.plannedItems.add(fixture.planned('entry-$index', fixture.a));
    }
    await tester.pumpWidget(EventQueueApp(repository: repository));
    await tester.pumpAndSettle();
    final list = find.byKey(const Key('reorder-plan'));
    final scrollable = tester.state<ScrollableState>(
      find.descendant(of: list, matching: find.byType(Scrollable)).first,
    );
    expect(scrollable.position.pixels, 0);
    final handle = find.byKey(const ValueKey('plan-drag-entry-0'));
    final start = tester.getCenter(handle);
    final viewport = tester.getRect(list);
    final gesture = await tester.startGesture(start);
    await tester.pump();
    await gesture.moveBy(const Offset(0, 20));
    await tester.pump(const Duration(milliseconds: 100));
    await gesture.moveTo(Offset(start.dx, viewport.bottom - 2));
    for (var step = 0; step < 20; step++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(scrollable.position.pixels, greaterThan(0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(repository.actualItems, isEmpty);
    expect(repository.direct, isEmpty);
    expect(repository.sends, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await repository.events.close();
  });
}
