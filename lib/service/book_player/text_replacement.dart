import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:crypto/crypto.dart';

/// Local display preferences. The book file, index and cached translations
/// remain unmodified. An explicit null book applies to all EPUBs on this device.
class TextReplacement {
  const TextReplacement(this.find, this.replacement,
      {required this.book,
      this.id,
      this.regex = false,
      this.translation = false,
      this.enabled = true});

  final String find, replacement;
  final String? book, id;
  final bool regex, translation, enabled;

  bool appliesTo(String key) => book == null || book == key;

  TextReplacement toggle() => TextReplacement(find, replacement,
      id: id,
      book: book,
      regex: regex,
      translation: translation,
      enabled: !enabled);

  Map<String, dynamic> toJson() => {
        'find': find,
        'replacement': replacement,
        'book': book,
        'regex': regex,
        'translation': translation,
        'enabled': enabled,
      };

  static const _key = 'epub_display_replacements_v1';
  static List<TextReplacement> load({bool strict = false}) {
    final counts = <String, int>{};
    final rules = <TextReplacement>[];
    for (final item in Prefs().prefs.getStringList(_key) ?? const <String>[]) {
      try {
        final v = jsonDecode(item) as Map;
        if (!v.containsKey('book') || (v['find'] as String).isEmpty) {
          throw const FormatException();
        }
        // Pre-2.0.6 copies of the same rule get the same identity even after
        // sorting. Preserve intentional duplicates and ignore local toggles.
        String legacyId() {
          final key = sha256
              .convert(utf8.encode(jsonEncode([
                v['book'],
                v['find'],
                v['replacement'],
                v['regex'],
                v['translation']
              ])))
              .toString();
          final n = counts.update(key, (n) => n + 1, ifAbsent: () => 0);
          return '${key}_$n';
        }

        rules.add(TextReplacement(v['find'], v['replacement'],
            id: v['id'] as String? ?? legacyId(),
            book: v['book'],
            regex: v['regex'],
            translation: v['translation'],
            enabled: v['enabled']));
      } catch (_) {
        if (strict) rethrow;
        // A broken preference must not block opening the book.
      }
    }
    return rules;
  }

  static Future<bool> save(List<TextReplacement> rules) async {
    final saved = await Prefs().prefs.setStringList(_key, [
      for (final rule in rules)
        jsonEncode({...rule.toJson(), if (rule.id != null) 'id': rule.id})
    ]);
    if (saved) SyncDirtyTracker.instance.scheduleSettingsCheck();
    return saved;
  }
}

/// Sparse updates keyed by text node index. Each pass records the UTF-16
/// boundaries [beforeStart,beforeEnd,afterStart,afterEnd] for CFI conversion.
typedef DisplayEdit = ({String text, List<List<int>> passes, int count});

Map<int, DisplayEdit> _replace(
    List<String> input, List<TextReplacement> rules) {
  final compiled = [
    for (final r in rules)
      (
        r,
        r.regex
            ? RegExp(r.find, unicode: true, multiLine: true)
            : r.find as Pattern
      )
  ];
  final changed = <int, DisplayEdit>{};
  final groups = RegExp(r'\$(\d+|\$)');
  var remaining = 100000;
  var growth = 2000000;
  for (final (i, original) in input.indexed) {
    var text = original;
    var count = 0;
    final passes = <List<int>>[];
    for (final (rule, pattern) in compiled) {
      final edits = <int>[];
      var delta = 0;
      text = text.replaceAllMapped(pattern, (match) {
        if (--remaining < 0) throw const FormatException();
        final value = !rule.regex
            ? rule.replacement
            : rule.replacement.replaceAllMapped(groups, (token) {
                final group = token[1]!;
                if (group == r'$') return r'$';
                final index = int.parse(group);
                if (index > match.groupCount) throw const FormatException();
                return match[index] ?? '';
              });
        final diff = value.length - (match.end - match.start);
        if (diff > 0 && (growth -= diff) < 0) throw const FormatException();
        count++;
        if (diff != 0) {
          edits.addAll([
            match.start,
            match.end,
            match.start + delta,
            match.start + delta + value.length
          ]);
          delta += diff;
        }
        return value;
      });
      if (edits.isNotEmpty) passes.add(edits);
    }
    if (count > 0) changed[i] = (text: text, passes: passes, count: count);
  }
  return changed;
}

typedef _Request = (SendPort, List<String>, List<TextReplacement>);
void _worker(_Request request) {
  try {
    Isolate.exit(request.$1, _replace(request.$2, request.$3));
  } catch (_) {
    Isolate.exit(request.$1, null);
  }
}

/// Never run a user-supplied expression on the UI isolate. A timeout kills
/// the worker so the caller can display the untouched chapter immediately.
Future<Map<int, DisplayEdit>> replaceForDisplay(
    List<String> input, List<TextReplacement> rules,
    {Duration timeout = const Duration(seconds: 2)}) async {
  final active = rules.where((r) => r.enabled && r.find.isNotEmpty).toList();
  if (active.isEmpty || input.isEmpty) return {};
  if (!active.any((r) => r.regex) &&
      input.length <= 8 &&
      input.fold<int>(0, (n, v) => n + v.length) < 8192) {
    return _replace(input, active);
  }
  final port = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(_worker, (port.sendPort, input, active),
        onError: port.sendPort);
    final result = await port.first.timeout(timeout);
    if (result is Map<int, DisplayEdit>) return result;
    throw const FormatException();
  } finally {
    worker?.kill(priority: Isolate.immediate);
    port.close();
  }
}
