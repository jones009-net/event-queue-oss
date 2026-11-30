import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:event_queue_client/data/queue_repository.dart';
import 'package:event_queue_client/domain/track.dart';
import 'package:event_queue_client/features/queue/queue_screen.dart';

class _SettingsRepository extends QueueRepository {
  _SettingsRepository(this.endpoint);

  @override
  final String endpoint;

  @override
  Future<QueueConnection> connection() async =>
      const QueueConnection(mode: 'spotify', configured: true, connected: true);

  @override
  Future<List<Track>> search(String query) async => [];

  @override
  Future<QueueSnapshot> queue() async =>
      QueueSnapshot(mode: 'spotify', currentlyPlaying: null, items: []);

  @override
  Future<QueueItem> add(Track track, {required String requestId}) async =>
      throw UnsupportedError('This setup test does not enqueue tracks.');
}

void main() {
  Future<void> showScreen(
    WidgetTester tester,
    String endpoint,
    List<Uri> launched, {
    double width = 768,
  }) async {
    tester.view.physicalSize = Size(width, 1024);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: QueueScreen(
          repository: _SettingsRepository(endpoint),
          externalLauncher: (uri) async {
            launched.add(uri);
            return true;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final width in [390.0, 768.0, 800.0]) {
    testWidgets('remote settings stays in Event-Q at ${width.toInt()}px', (
      tester,
    ) async {
      final launched = <Uri>[];
      await showScreen(
        tester,
        'https://192.168.50.10:8788',
        launched,
        width: width,
      );
      await tester.tap(find.byTooltip('Spotify-Einrichtung'));
      await tester.pumpAndSettle();
      expect(find.text('Einrichtung am Wiedergaberechner'), findsOneWidget);
      expect(find.textContaining('Spotify-Anmeldung'), findsOneWidget);
      expect(
        find.textContaining('Passwortschutz und WLAN-Zugang'),
        findsOneWidget,
      );
      expect(launched, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Verstanden'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('track-search')), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(launched, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final endpoint in [
    'http://127.0.0.1:8787',
    'http://localhost:8787',
    'http://[::1]:8787',
  ]) {
    testWidgets('local settings still opens organizer for $endpoint', (
      tester,
    ) async {
      final launched = <Uri>[];
      await showScreen(tester, endpoint, launched);
      await tester.tap(find.byTooltip('Spotify-Einrichtung'));
      await tester.pumpAndSettle();
      expect(launched, [Uri.parse(endpoint).resolve('/organizer')]);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Spotify about text describes native queue editing on tablet', (
    tester,
  ) async {
    await showScreen(tester, 'https://192.168.50.10:8788', []);
    await tester.tap(find.byTooltip('Über diese Demo'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Titelklicks reihen nur ein'), findsOneWidget);
    expect(find.textContaining('Verschieben und Entfernen'), findsOneWidget);
    expect(
      find.textContaining('ausschließlich Hinzufügeanfragen'),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
