import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:flutter/foundation.dart';

/// Sharing across devices and use in conversations are separate choices.
class PersonalMemory {
  const PersonalMemory(this.id, this.text, this.tags, this.enabled, this.source,
      {this.originals = const [], this.automatic = false});
  final String id, text;
  final List<String> tags;
  final bool enabled, automatic;
  final String? source;
  final List<PersonalMemory> originals;
  static const _prefix = 'localReadingMemory.personal.';
  static final changes = ValueNotifier<int>(0);

  static String newId() {
    var id = DateTime.now().microsecondsSinceEpoch;
    while (Prefs().prefs.containsKey('$_prefix$id')) {
      id++;
    }
    return id.toString();
  }

  PersonalMemory copyWith({String? text, List<String>? tags, bool? enabled}) =>
      PersonalMemory(id, text ?? this.text, tags ?? this.tags,
          enabled ?? this.enabled, source,
          automatic: automatic, originals: originals);

  Map<String, dynamic> _encode() => {
        'text': text.trim(),
        'tags': tags,
        'source': source,
        'enabled': enabled,
        if (automatic) 'automatic': true,
        if (originals.isNotEmpty)
          'originals': {for (final m in originals) m.id: m._encode()},
      };

  factory PersonalMemory._decode(String id, Map data) {
    DateTime.fromMicrosecondsSinceEpoch(int.parse(id));
    return PersonalMemory(
        id,
        data['text'] as String,
        List<String>.from(data['tags'] as List),
        data['enabled'] == true,
        data['source'] as String?,
        automatic: data['automatic'] == true,
        originals: [
          if (data['originals'] case final Map originals)
            for (final m in originals.entries)
              PersonalMemory._decode(m.key, m.value),
        ]);
  }

  static PersonalMemory? find(String id) {
    final raw = Prefs().prefs.getString(_prefix + id);
    return raw == null ? null : PersonalMemory._decode(id, jsonDecode(raw));
  }

  static List<PersonalMemory> all({bool strict = false}) {
    final prefs = Prefs().prefs;
    final result = <PersonalMemory>[];
    for (final key in prefs.getKeys().where((k) => k.startsWith(_prefix))) {
      final id = key.substring(_prefix.length);
      if (int.tryParse(id) == null) continue;
      try {
        result.add(find(id)!);
      } catch (_) {
        if (strict) rethrow;
        // A corrupt item must not prevent chat or hide other entries.
      }
    }
    return result..sort((a, b) => int.parse(b.id).compareTo(int.parse(a.id)));
  }

  static List<PersonalMemory> relevant(String question, Book? book,
      {List<PersonalMemory>? entries}) {
    final context = [question, book?.title, book?.author, book?.description]
        .whereType<String>()
        .join(' ')
        .toLowerCase();
    return (entries ?? all())
        .where((m) =>
            m.enabled &&
            (m.tags.isEmpty ||
                m.tags.any((tag) => context.contains(tag.toLowerCase()))))
        .take(5)
        .toList();
  }

  bool get isCurrent {
    try {
      checkCurrent();
      return true;
    } catch (_) {
      return false;
    }
  }

  void checkCurrent() {
    final raw = Prefs().prefs.getString(_prefix + id);
    if (raw == null ||
        jsonEncode(PersonalMemory._decode(id, jsonDecode(raw))._encode()) !=
            jsonEncode(_encode())) {
      throw StateError('Memory has changed');
    }
  }

  Future<void> save() async {
    if (int.tryParse(id) == null || text.trim().isEmpty || text.length > 500) {
      throw ArgumentError('Invalid memory');
    }
    if (!await Prefs().prefs.setString(_prefix + id, jsonEncode(_encode()))) {
      throw StateError('Memory write failed');
    }
    changes.value++;
  }

  Future<void> forget() async {
    if (!await Prefs().prefs.remove(_prefix + id)) {
      throw StateError('Memory removal failed');
    }
    changes.value++;
  }

  static Future<PersonalMemory> merge(List<PersonalMemory> entries, String text,
      {List<String>? tags, bool? enabled}) async {
    if (entries.map((m) => m.id).toSet().length < 2) {
      throw ArgumentError('Select at least two memories');
    }
    for (final m in entries) {
      m.checkCurrent();
    }
    final merged = PersonalMemory(
        newId(),
        text.trim(),
        tags ?? entries.expand((m) => m.tags).toSet().toList(),
        enabled ?? entries.every((m) => m.enabled),
        null,
        originals: entries);
    // Persist the originals before removing any individual keys. Undo survives
    // app restarts and later edits without keeping a separate trash archive.
    await merged.save();
    for (final m in entries) {
      await m.forget();
    }
    return merged;
  }

  Future<void> undoMerge() async {
    checkCurrent();
    if (originals.isEmpty) throw StateError('Not a merged memory');
    for (final m in originals) {
      if (Prefs().prefs.containsKey(_prefix + m.id)) {
        m.checkCurrent();
      } else {
        await m.save();
      }
    }
    await forget();
  }
}
