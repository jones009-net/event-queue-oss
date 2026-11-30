import 'dart:convert';
import 'dart:io';

import 'package:event_queue_client/main.dart' as app;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Future<Map<String, dynamic>> readQueue(Uri baseUri) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(baseUri.resolve('/api/queue'));
    final response = await request.close();
    expect(response.statusCode, 200);
    return jsonDecode(await utf8.decoder.bind(response).join())
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<void> waitFor(WidgetTester tester, bool Function() ready) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Die Windows-App hat den erwarteten API-Zustand nicht erreicht.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await tester.pump();
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Windows search and double click use the real Node API', (
    tester,
  ) async {
    final baseUri = Uri.parse(
      const String.fromEnvironment(
        'API_BASE_URL',
        defaultValue: 'http://127.0.0.1:8787',
      ),
    );
    final before = await readQueue(baseUri);
    expect(before['mode'], 'demo');
    final initialCount = (before['items'] as List).length;

    app.main();
    await tester.pump();
    await waitFor(
      tester,
      () => find.byKey(const Key('add-demo-2')).evaluate().isNotEmpty,
    );
    await waitFor(
      tester,
      () => find.byKey(const Key('queue-count')).evaluate().isNotEmpty,
    );
    expect(find.text('Keine Wiedergabe verbunden'), findsOneWidget);
    expect(find.text('Ohne Spotify'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('track-search')), 'Golden');
    await waitFor(
      tester,
      () => find.byKey(const Key('add-demo-3')).evaluate().isEmpty,
    );
    expect(find.byKey(const Key('add-demo-2')), findsOneWidget);
    final addButton = find.byKey(const Key('add-demo-2'));
    await tester.ensureVisible(addButton);
    await tester.tap(addButton);
    await tester.tap(addButton);
    await waitFor(
      tester,
      () => find
          .text('${initialCount + 1} Titel in der Warteschlange')
          .evaluate()
          .isNotEmpty,
    );

    final after = await readQueue(baseUri);
    final entries = after['items'] as List;
    expect(entries.length, initialCount + 1);
    expect((entries.last as Map)['track']['id'], 'demo-2');
    expect(after['currentlyPlaying'], before['currentlyPlaying']);
    final id = (entries.last as Map)['id'] as String;
    expect(find.byKey(ValueKey('queue-$id')), findsOneWidget);
    expect(find.text('Keine Wiedergabe verbunden'), findsOneWidget);

    // Recreate the client: confirmed data must come back from the same server.
    await tester.pumpWidget(const SizedBox.shrink());
    app.main();
    await tester.pump();
    await waitFor(
      tester,
      () => find
          .text('${initialCount + 1} Titel in der Warteschlange')
          .evaluate()
          .isNotEmpty,
    );
    expect(find.byKey(ValueKey('queue-$id')), findsOneWidget);
    expect(find.byIcon(Icons.skip_next), findsNothing);
    expect(find.byIcon(Icons.play_arrow), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
