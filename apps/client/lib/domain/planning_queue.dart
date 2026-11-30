import '../data/queue_repository.dart' show QueueItem;

class PlanItem {
  const PlanItem({required this.item, this.status = 'pending', this.message});
  final QueueItem item;
  final String status;
  final String? message;
  String get id => item.id;
  bool get pending => status == 'pending';

  factory PlanItem.fromJson(Map<String, dynamic> json) {
    final status = json['status'];
    final message = json['message'];
    if (!['pending', 'sending', 'unknown'].contains(status) ||
        message != null && message is! String) {
      throw const FormatException('Invalid planning state');
    }
    return PlanItem(
      item: QueueItem.fromJson(json),
      status: status as String,
      message: message as String?,
    );
  }
}

class PlanSnapshot {
  PlanSnapshot({
    required this.mode,
    required this.revision,
    required List<PlanItem> items,
    this.preventConsecutiveDuplicates = true,
  }) : items = List.unmodifiable(items);
  factory PlanSnapshot.empty() =>
      PlanSnapshot(mode: 'demo', revision: '', items: []);
  final String mode;
  final String revision;
  final List<PlanItem> items;
  final bool preventConsecutiveDuplicates;

  factory PlanSnapshot.fromJson(Map<String, dynamic> json) {
    final revision = json['revision'];
    final items = json['items'];
    if (!['demo', 'spotify'].contains(json['mode']) ||
        revision is! String ||
        revision.isEmpty ||
        revision.length > 128 ||
        items is! List ||
        items.length > 1000 ||
        json['sessionOnly'] != true ||
        json['preventConsecutiveDuplicates'] is! bool) {
      throw const FormatException('Invalid planning queue');
    }
    final parsed = items.map((item) {
      if (item is! Map<String, dynamic>) throw const FormatException();
      return PlanItem.fromJson(item);
    }).toList();
    if (parsed.map((item) => item.id).toSet().length != parsed.length) {
      throw const FormatException('Duplicate planning entry');
    }
    return PlanSnapshot(
      mode: json['mode'] as String,
      revision: revision,
      items: parsed,
      preventConsecutiveDuplicates:
          json['preventConsecutiveDuplicates'] as bool,
    );
  }
}
