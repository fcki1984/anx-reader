import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:crypto/crypto.dart';

/// Local consent for one version of a reader's own thought. The text stays in
/// the original note. Deleting the source leaves no secondary copy of it.
class ReadingMemory {
  const ReadingMemory._(
      this.source, this.tags, this.paused, this.confirmed, this.savedAt);
  final BookNote source;
  final List<String> tags;
  final bool paused, confirmed;
  final DateTime savedAt;
  bool get available => !paused && confirmed;
  String get text => ReadingQuestion.text(source);
  String get token =>
      _digest([source.type, _version(source), savedAt.toIso8601String()]);

  static String _digest(List<Object?> data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();
  static String _version(BookNote note) =>
      _digest([note.cfi, note.chapter, note.readerNote, note.content]);
  static String _key(Book book, BookNote note) =>
      'localReadingMemory.${_digest([book.id, book.filePath, note.type])}';

  // Legacy, explicitly shared book thoughts are still available to their
  // owners. New users should only see the global personal memory library.
  static bool get hasLegacyEntries => Prefs().prefs.getKeys().any((key) =>
      key.startsWith('localReadingMemory.') &&
      !key.startsWith('localReadingMemory.personal.'));

  static Future<bool> hasEntriesFor(Book book) async {
    if (!hasLegacyEntries) return false;
    try {
      return (await list(book)).isNotEmpty;
    } catch (_) {
      // A damaged legacy record must not block opening the chat menu.
      return false;
    }
  }

  static bool eligible(Book book, BookNote note) =>
      note.bookId == book.id &&
      note.isThought &&
      !note.isAiThought &&
      note.thoughtId?.isNotEmpty == true &&
      ReadingQuestion.text(note).trim().isNotEmpty;

  static ReadingMemory? read(Book book, BookNote note) {
    if (!eligible(book, note)) return null;
    final raw = Prefs().prefs.get(_key(book, note));
    if (raw is! String) return null;
    try {
      final item = jsonDecode(raw) as Map;
      return ReadingMemory._(
          note,
          List<String>.from(item['tags']),
          item['paused'] == true,
          item['version'] == _version(note),
          DateTime.parse(item['savedAt']));
    } catch (_) {
      return null;
    }
  }

  static Future<void> save(Book book, BookNote note, String labels,
      {bool paused = false}) async {
    if (!eligible(book, note)) {
      throw ArgumentError('Expected a personal thought in this book');
    }
    final tags = labels
        .split(RegExp(r'[\s,，]+'))
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    final ok = await Prefs().prefs.setString(
        _key(book, note),
        jsonEncode({
          'version': _version(note),
          'tags': tags,
          'paused': paused,
          'savedAt': DateTime.now().toIso8601String(),
        }));
    if (!ok) throw StateError('Cannot save reading memory');
  }

  static Future<void> forget(Book book, BookNote note) async {
    if (!await Prefs().prefs.remove(_key(book, note))) {
      throw StateError('Cannot remove reading memory');
    }
  }

  static Future<List<ReadingMemory>> list(Book book) async {
    final notes = await bookNoteDao.selectBookNotesByBookId(book.id,
        includeThoughts: true);
    final pending = (await bookNoteDao.thoughtReviews(bookId: book.id))
        .map((c) => c.note.id)
        .toSet();
    return [
      for (final note in notes)
        if (!pending.contains(note.id))
          if (read(book, note) case final memory?) memory
    ];
  }

  /// Check the exact selected versions again immediately before generation.
  static Future<List<String>> material(Book book, Set<String> selected) async {
    if (selected.isEmpty) return const [];
    final current = await list(book);
    final matches = {
      for (final m in current)
        if (m.available) m.token: m.text
    };
    if (!selected.every(matches.containsKey)) {
      throw StateError('Review the selected memories');
    }
    return [for (final token in selected) matches[token]!];
  }
}
