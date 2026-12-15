import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:crypto/crypto.dart';

enum ReadingScope { book, group, library }

/// One local, user-approved reading preference and its reversible predecessor.
/// Neither the feedback nor any unaccepted drafts are persisted.
class ReadingSkill {
  const ReadingSkill._(this._key, this._raw,
      {this.current, this.previous, this.enabled = false});

  static const maxLength = 600;
  final String _key;
  final Object? _raw;
  final String? current;
  final String? previous;
  final bool enabled;
  String? get active => enabled ? current : null;

  /// Use one active method at a time. Never use an ungrouped book as a
  /// category, and never broaden a book-specific preference on save.
  static ReadingSkill? effective(Book book) {
    for (final scope in ReadingScope.values) {
      if (scope == ReadingScope.group && book.groupId <= 0) continue;
      final skill = ReadingSkill.read(book, scope);
      if (skill.active != null) return skill;
    }
    return null;
  }

  factory ReadingSkill.read(Book book,
      [ReadingScope scope = ReadingScope.book]) {
    if (scope == ReadingScope.group && book.groupId <= 0) {
      throw ArgumentError('Book is not in a shelf group');
    }
    final digest =
        sha256.convert(utf8.encode(jsonEncode([book.id, book.filePath])));
    final key = switch (scope) {
      ReadingScope.book => 'localReadingSkill.$digest',
      ReadingScope.group => 'localReadingSkill.group.${book.groupId}',
      ReadingScope.library => 'localReadingSkill.library',
    };
    final raw = Prefs().prefs.get(key);
    if (raw is String) {
      try {
        final data = jsonDecode(raw);
        if (data
            case {
              'current': String current,
              'enabled': bool enabled,
              'previous': String? previous
            }) {
          if (current.trim().isNotEmpty &&
              current.runes.length <= maxLength &&
              (previous == null ||
                  previous.trim().isNotEmpty &&
                      previous.runes.length <= maxLength)) {
            return ReadingSkill._(key, raw,
                current: current, previous: previous, enabled: enabled);
          }
        }
      } on FormatException {
        // A damaged or unrecognized preference never goes to the model.
      }
    }
    return ReadingSkill._(key, raw);
  }

  bool get isCurrent => Prefs().prefs.get(_key) == _raw;

  Future<void> adopt(String draft) {
    final text = draft.trim();
    if (text.isEmpty || text.runes.length > maxLength || text == current) {
      throw ArgumentError('Invalid reading approach');
    }
    return _save(text, current, current == null || enabled);
  }

  Future<void> setEnabled(bool value) => _save(current!, previous, value);
  Future<void> restore() => adopt(previous!);
  Future<void> remove() => _save(null, null, false);

  Future<void> _save(String? text, String? old, bool enabled) async {
    if (!isCurrent) throw StateError('Stale reading approach');
    final prefs = Prefs().prefs;
    final ok = text == null
        ? await prefs.remove(_key)
        : await prefs.setString(
            _key,
            jsonEncode({
              'current': text,
              'previous': old,
              'enabled': enabled,
            }));
    if (!ok) throw StateError('Cannot save reading approach');
  }
}
