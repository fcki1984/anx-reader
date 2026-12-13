import 'book_passage.dart';

enum RecallKind { person, concept }

typedef RecallResult = ({
  int count,
  List<BookPassage> passages,
});

/// Aliases come from the reader. Never infer identity from co-occurrence.
class RecallQuery {
  RecallQuery._(this.kind, this.names);

  factory RecallQuery(RecallKind kind, String term, [String aliases = '']) {
    final values = <String, String>{};
    for (final raw in [term, ...aliases.split(RegExp('[,，、;；\n]'))]) {
      final name = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
      if (name.isEmpty) continue;
      values.putIfAbsent(name.toLowerCase(), () => name);
    }
    if (term.trim().isEmpty ||
        values.length > 6 ||
        values.values.any((s) => s.runes.length > 80)) {
      throw const FormatException('Invalid name or aliases');
    }
    return RecallQuery._(kind, List.unmodifiable(values.values));
  }

  final RecallKind kind;
  final List<String> names;
  // Do not match Ann inside Anna. Han text frequently has no word separators.
  static final _letter = RegExp(
      r'[\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}\p{N}_]',
      unicode: true);
  static String _pattern(String s) {
    const word = r'[\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}\p{N}_]';
    final escaped = s.split(' ').map(RegExp.escape).join(r'\s+');
    return '${_letter.hasMatch(s[0]) ? "(?<!$word)" : ""}$escaped${_letter.hasMatch(s[s.length - 1]) ? "(?!$word)" : ""}';
  }

  late final RegExp _terms = RegExp(names.map(_pattern).join('|'),
      caseSensitive: false, unicode: true);
  RegExpMatch? match(String text) => _terms.firstMatch(text);

  // The actual source offsets matter. A quote clipped in the middle of
  // a longer name must not count as evidence for a shorter name.
  bool containsMention(String source, int start, int end) => _terms
      .allMatches(source, start)
      .takeWhile((m) => m.start < end)
      .any((m) => m.end <= end);

  static final _definition = RegExp(
      r'^(?:[”」』"’ ]*)(?:是指|指的是|指的(?:是)?|意即|意味着|意味著|是(?:一种|一種|一个|一個)|的定义|的定義|指[，、：:]|means\b|refers to\b|is defined as\b|is a\b|denotes\b)',
      caseSensitive: false);
  static final _introduces = RegExp(
      r'(?:称为|稱為|叫作|叫做|所谓|所謂|称之为|稱之為|called|known as)\s*[“「『"‘]?\s*$',
      caseSensitive: false);
  bool defines(String text) => _terms.allMatches(text).any((m) =>
      _definition.hasMatch(text.substring(m.end).trimLeft()) ||
      _introduces.hasMatch(text.substring(0, m.start)));

  static final _directory = RegExp(
      r'^(?:(?:table of )?contents|index|目录|目錄|索引|人名索引|术语索引|術語索引)$',
      caseSensitive: false);

  /// Bound memory even for very common words. Retain the first and last
  /// definitions, recent chapters and the most recent six passages.
  RecallResult sample(Iterable<BookPassage> eligible) {
    final recent = <int, BookPassage>{};
    final chapters = <String, (int, BookPassage)>{};
    (int, BookPassage)? first, firstDefinition, lastDefinition;
    int count = 0;
    for (final p in eligible) {
      if (_directory.hasMatch(p.chapter.trim()) || match(p.text) == null)
        continue;
      final item = (count, p);
      first ??= item;
      if (kind == RecallKind.concept && defines(p.text)) {
        firstDefinition ??= item;
        lastDefinition = item;
      }
      final chapter = p.chapterId ?? p.chapter;
      chapters.remove(chapter);
      chapters[chapter] = item;
      if (chapters.length > 6) chapters.remove(chapters.keys.first);
      recent[count++] = p;
      if (recent.length > 6) recent.remove(recent.keys.first);
    }
    if (count <= 6) return (count: count, passages: recent.values.toList());
    final chosen = <int, BookPassage>{
      0: first!.$2,
      count - 1: recent[count - 1]!
    };
    if (kind == RecallKind.person) {
      chosen[count - 2] = recent[count - 2]!;
    } else if (firstDefinition != null) {
      chosen[firstDefinition.$1] = firstDefinition.$2;
      chosen[lastDefinition!.$1] = lastDefinition.$2;
    }
    final seen = chosen.values.map((p) => p.chapterId ?? p.chapter).toSet();
    for (final entry in chapters.entries.toList().reversed) {
      if (chosen.length >= 6) break;
      if (seen.add(entry.key)) chosen[entry.value.$1] = entry.value.$2;
    }
    for (final entry in recent.entries.toList().reversed) {
      if (chosen.length >= 6) break;
      chosen[entry.key] = entry.value;
    }
    final indices = chosen.keys.toList()..sort();
    return (count: count, passages: [for (final i in indices) chosen[i]!]);
  }
}
