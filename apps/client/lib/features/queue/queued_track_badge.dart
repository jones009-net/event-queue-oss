import 'package:material_ui/material_ui.dart';

import 'queue_controller.dart';

class QueuedTrackBadge extends StatelessWidget {
  const QueuedTrackBadge({
    super.key,
    required this.presence,
    required this.trackTitle,
  });

  final QueuePresence presence;
  final String trackTitle;

  @override
  Widget build(BuildContext context) {
    if (!presence.hasActivity) return const SizedBox.shrink();
    final places = <String>[
      if (presence.queuedCount > 0)
        'in Warteschlange${presence.queuedCount > 1 ? ' (${presence.queuedCount}×)' : ''}',
      if (presence.plannedCount > 0)
        'in Planung${presence.plannedCount > 1 ? ' (${presence.plannedCount}×)' : ''}',
    ];
    final label = presence.hasKnownPresence
        ? '${presence.stale ? 'Zuletzt ' : ''}${places.join(' · ')}'
        : presence.uncertain
        ? 'Einreihung unklar'
        : presence.sendingCount > 0
        ? 'Wird übergeben'
        : 'Anfrage läuft';
    final visible = '${label[0].toUpperCase()}${label.substring(1)}';
    final details = <String>[
      '$trackTitle: $visible.',
      if (presence.stale)
        'Letzter bekannter Stand. Die Liste konnte nicht aktualisiert werden.',
      if (presence.uncertain)
        'Eine weitere Übertragung ist unklar. Nicht ungeprüft erneut senden.',
      if (presence.hasKnownPresence) 'Der Titel steht bereits in einer der Listen. Ein weiterer Klick kann einen zusätzlichen Wunsch erzeugen.',
    ].join(' ');
    final color = presence.hasKnownPresence
        ? const Color(0xFFDCE6F1)
        : const Color(0xFFFFD180);
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Tooltip(
        message: details,
        excludeFromSemantics: true,
        child: Semantics(
          label: details,
          excludeSemantics: true,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  presence.hasKnownPresence
                      ? Icons.playlist_add_check
                      : presence.uncertain
                      ? Icons.help_outline
                      : Icons.hourglass_empty,
                  size: 13,
                  color: color,
                ),
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  visible,
                  style: TextStyle(color: color, fontSize: 11, height: 1.4),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
