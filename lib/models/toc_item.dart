class TocItem {
  final String id;
  final String href;
  final String label;
  final int level;
  final int startPage;
  final double startPercentage;
  final List<TocItem> subitems;

  TocItem(
      {required this.id,
      required this.href,
      required this.label,
      required this.subitems,
      required this.level,
      required this.startPage,
      required this.startPercentage});

  get percentage => '${(startPercentage * 100).toStringAsFixed(2)}%';

  factory TocItem.fromJson(Map<String, dynamic> json) {
    return TocItem(
      id: json['id'].toString(),
      href: json['href'] ?? '',
      label: json['label'],
      startPage: json['startPage'] ?? 0,
      startPercentage: (json['startPercentage'] ?? 0.0).toDouble(),
      level: json['level'] ?? 0,
      subitems: json['subitems'] == null
          ? []
          : (json['subitems'] as List).map((i) => TocItem.fromJson(i)).toList(),
    );
  }
}

/// The next sibling (or an ancestor's next sibling) bounds this chapter.
/// A volume includes its children. Duplicate links do not end a chapter.
String? nextChapterHref(List<TocItem> items, String target) {
  bool found = false;
  String? visit(List<TocItem> siblings) {
    for (final item in siblings) {
      if (item.href == target) {
        found = true;
        continue;
      }
      if (found && item.href.isNotEmpty) return item.href;
      final next = visit(item.subitems);
      if (next != null) return next;
    }
    return null;
  }

  return visit(items);
}
