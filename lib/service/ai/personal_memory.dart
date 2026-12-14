import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';

/// Confirmed by the reader. This namespace is excluded from backup/sync.
class PersonalMemory {
  const PersonalMemory(
      this.id, this.text, this.tags, this.enabled, this.source);
  final String id, text;
  final List<String> tags;
  final bool enabled;
  final String? source;
  static const _prefix = 'localReadingMemory.personal.';

  static List<PersonalMemory> all() {
    final prefs = Prefs().prefs;
    final result = <PersonalMemory>[];
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      try {
        final data = jsonDecode(prefs.getString(key)!) as Map;
        final id = key.substring(_prefix.length);
        if (int.tryParse(id) == null) continue;
        result.add(PersonalMemory(
            id,
            data['text'] as String,
            List<String>.from(data['tags'] as List),
            data['enabled'] == true,
            data['source'] as String?));
      } catch (_) {
        // A corrupt item must not prevent chat or hide other entries.
      }
    }
    return result..sort((a, b) => b.id.compareTo(a.id));
  }

  static List<PersonalMemory> relevant(String question, Book? book) {
    final context = [question, book?.title, book?.author, book?.description]
        .whereType<String>()
        .join(' ')
        .toLowerCase();
    return all()
        .where((m) =>
            m.enabled &&
            (m.tags.isEmpty ||
                m.tags.any((tag) => context.contains(tag.toLowerCase()))))
        .take(5)
        .toList();
  }

  Future<void> save() async {
    if (text.trim().isEmpty || text.length > 500)
      throw ArgumentError('Invalid memory');
    if (!await Prefs().prefs.setString(
        _prefix + id,
        jsonEncode({
          'text': text.trim(),
          'tags': tags,
          'source': source,
          'enabled': enabled
        }))) throw StateError('Memory write failed');
  }

  Future<void> forget() async {
    if (!await Prefs().prefs.remove(_prefix + id))
      throw StateError('Memory removal failed');
  }
}
