import 'package:material_ui/material_ui.dart';

String historyClock(DateTime time) {
  final local = time.toLocal();
  return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}';
}

String historyDateTime(DateTime time) {
  final local = time.toLocal();
  return '${local.day.toString().padLeft(2, '0')}.${local.month.toString().padLeft(2, '0')}.${local.year} ${historyClock(local)}';
}

class PlayedHistoryBadge extends StatelessWidget {
  const PlayedHistoryBadge({
    super.key,
    required this.lastPlayedAt,
    required this.trackTitle,
    this.playCount = 1,
    this.countIsMinimum = true,
  }) : assert(playCount >= 1 && playCount <= 1000000);

  final DateTime lastPlayedAt;
  final String trackTitle;
  final int playCount;
  final bool countIsMinimum;

  @override
  Widget build(BuildContext context) {
    final minimum = countIsMinimum ? 'mindestens ' : '';
    final count = '${countIsMinimum ? '≥' : ''}$playCount×';
    final full =
        '$trackTitle: An diesem Abend $minimum$playCount-mal gespielt, zuletzt ${historyDateTime(lastPlayedAt)} (Ortszeit).';
    final tooltip =
        '$full Gezählt werden in Event-Q beobachtete Wiedergaben.${countIsMinimum ? ' Die angezeigte Anzahl ist eine Untergrenze; ältere Wiederholungen oder weitere Wiedergaben können fehlen.' : ''}';
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Tooltip(
        message: tooltip,
        excludeFromSemantics: true,
        child: Semantics(
          label: full,
          excludeSemantics: true,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 1),
                child: Icon(Icons.history, color: Color(0xFF9BD2B6), size: 13),
              ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  'Gespielt · ${historyClock(lastPlayedAt)} · $count',
                  style: const TextStyle(
                    color: Color(0xFF9BD2B6),
                    fontSize: 11,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
