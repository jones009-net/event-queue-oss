import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';

import 'data/http_queue_repository.dart';
import 'data/queue_repository.dart';
import 'features/queue/queue_screen.dart';

void main() => runApp(const EventQueueApp());

class EventQueueApp extends StatefulWidget {
  const EventQueueApp({super.key, this.repository});
  final QueueRepository? repository;
  @override
  State<EventQueueApp> createState() => _EventQueueAppState();
}

class _EventQueueAppState extends State<EventQueueApp> {
  SemanticsHandle? _webSemantics;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) _webSemantics = SemanticsBinding.instance.ensureSemantics();
  }

  late final QueueRepository _repository =
      widget.repository ?? HttpQueueRepository();

  @override
  void dispose() {
    _webSemantics?.dispose();
    if (widget.repository == null) _repository.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Event-Q',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: ColorScheme.fromSeed(
        seedColor: const Color(0xFF70E5BC),
        brightness: Brightness.dark,
        surface: const Color(0xFF121212),
      ),
      scaffoldBackgroundColor: Colors.black,
      dividerColor: const Color(0xFF303030),
      fontFamily: 'Segoe UI',
      textTheme: const TextTheme(
        bodyMedium: TextStyle(fontSize: 14, height: 1.4),
        bodyLarge: TextStyle(fontSize: 16),
        bodySmall: TextStyle(fontSize: 12),
      ),
    ),
    home: QueueScreen(repository: _repository),
  );
}
