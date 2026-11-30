class PlayedHistorySnapshot {
  PlayedHistorySnapshot({
    this.mode = 'demo',
    this.eventId = '',
    this.startedAt,
    this.revision = '',
    Map<String, DateTime> items = const {},
    Map<String, int> counts = const {},
    Set<String> minimumCounts = const {},
    this.persistent = false,
  }) : items = Map.unmodifiable(items),
       counts = Map.unmodifiable({
         for (final id in items.keys) id: counts[id] ?? 1,
       }),
       minimumCounts = Set.unmodifiable({
         for (final id in items.keys)
           if (!counts.containsKey(id) || minimumCounts.contains(id)) id,
       });

  final String mode;
  final String eventId;
  final DateTime? startedAt;
  final String revision;
  final Map<String, DateTime> items;
  final Map<String, int> counts;
  final Set<String> minimumCounts;
  final bool persistent;
  bool get available => eventId.isNotEmpty && startedAt != null;

  factory PlayedHistorySnapshot.fromJson(Map<String, dynamic> json) {
    final eventId = json['eventId'];
    final revision = json['revision'];
    final rawItems = json['items'];
    final uuid = RegExp(
      r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
    );
    if (!['demo', 'spotify'].contains(json['mode']) ||
        eventId is! String ||
        !uuid.hasMatch(eventId) ||
        revision is! String ||
        !uuid.hasMatch(revision) ||
        json['persistent'] is! bool ||
        rawItems is! List ||
        rawItems.length > 2000) {
      throw const FormatException('Invalid evening history');
    }
    final startedAt = _timestamp(json['startedAt']);
    final items = <String, DateTime>{};
    final counts = <String, int>{};
    final minimumCounts = <String>{};
    for (final item in rawItems) {
      if (item is! Map<String, dynamic>) throw const FormatException();
      final id = item['trackId'];
      if (id is! String ||
          !RegExp(r'^[A-Za-z0-9_-]{1,100}$').hasMatch(id) ||
          items.containsKey(id)) {
        throw const FormatException('Invalid history track');
      }
      final playedAt = _timestamp(item['lastPlayedAt']);
      if (playedAt.isBefore(startedAt)) {
        throw const FormatException('History precedes this evening');
      }
      final hasCount = item.containsKey('playCount');
      final hasMinimum = item.containsKey('countIsMinimum');
      if (hasCount != hasMinimum) {
        throw const FormatException('Incomplete history count');
      }
      final count = hasCount ? item['playCount'] : 1;
      final minimum = hasMinimum ? item['countIsMinimum'] : true;
      if (count is! int || count < 1 || count > 1000000 || minimum is! bool) {
        throw const FormatException('Invalid history count');
      }
      items[id] = playedAt;
      counts[id] = count;
      if (minimum) minimumCounts.add(id);
    }
    return PlayedHistorySnapshot(
      mode: json['mode'] as String,
      eventId: eventId,
      startedAt: startedAt,
      revision: revision,
      items: items,
      counts: counts,
      minimumCounts: minimumCounts,
      persistent: json['persistent'] as bool,
    );
  }

  static DateTime _timestamp(Object? value) {
    if (value is! String ||
        !RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?Z$')
            .hasMatch(value)) {
      throw const FormatException('Invalid history timestamp');
    }
    final parsed = DateTime.tryParse(value);
    if (parsed == null ||
        !parsed.isUtc ||
        parsed.toIso8601String().substring(0, 19) != value.substring(0, 19)) {
      throw const FormatException('Invalid history timestamp');
    }
    return parsed;
  }
}
