import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Only file fingerprints identify a book version across libraries. An id,
/// title or path can be reused for a different book, even in the same ZIP.
class LocalTranslations {
  static const _modes = 'bookTranslationModes';
  static const _session = 'localEpubTranslation.';
  final Map<String, String?> _detached = {};
  final Map<String, String> _modesByBook = {};

  static Future<Map<String, int>> _books(Database db) async {
    final rows = await db.query('tb_books',
        columns: ['id', 'file_md5'],
        where: 'coalesce(is_deleted, 0) = 0 AND file_md5 IS NOT NULL');
    final byBook = <String, int>{};
    final ambiguous = <String>{};
    for (final row in rows) {
      if (row case {'file_md5': String md5, 'id': int id}) {
        final fingerprint = md5.trim().toLowerCase();
        if (fingerprint.isEmpty) continue;
        final key = 'md5:$fingerprint';
        if (byBook.containsKey(key)) ambiguous.add(key);
        byBook[key] = id;
      }
    }
    byBook.removeWhere((key, _) => ambiguous.contains(key));
    return byBook;
  }

  static Future<LocalTranslations> capture(Database db) async {
    final state = LocalTranslations();
    final prefs = Prefs().prefs;
    final keys =
        prefs.getKeys().where((key) => key.startsWith(_session)).toSet();
    final raw = prefs.get(_modes);
    if (keys.isEmpty && raw == null) return state;

    final books = await _books(db);
    if (raw != null) state._detached[_modes] = raw is String ? raw : null;
    if (raw is String) {
      try {
        final modes = jsonDecode(raw);
        if (modes is Map) {
          for (final MapEntry(:key, :value) in books.entries) {
            if (modes[value.toString()] case String mode) {
              state._modesByBook[key] = mode;
            }
          }
        }
      } on FormatException {
        // An unreadable id map cannot authorize requests in the new library.
      }
    }

    // Fingerprinted sessions already check the exact translation profile.
    // Remove id/path fallbacks, including orphaned entries from older imports.
    if (keys.isNotEmpty) {
      for (final key in books.keys) {
        keys.remove('$_session${readingDigest(key)}');
      }
      for (final key in keys) {
        if (prefs.get(key) case String value) state._detached[key] = value;
      }
    }
    return state;
  }

  Future<void> detach() async {
    for (final key in _detached.keys) {
      if (!await Prefs().prefs.remove(key)) {
        throw StateError('Could not detach local translation preferences');
      }
    }
  }

  Future<void> undo() async {
    for (final MapEntry(:key, :value) in _detached.entries) {
      if (value != null && !await Prefs().prefs.setString(key, value)) {
        throw StateError('Could not reattach local translation preferences');
      }
    }
  }

  Future<void> remap(Database db) async {
    if (_modesByBook.isEmpty) return;
    final books = await _books(db);
    final next = {
      for (final MapEntry(:key, :value) in _modesByBook.entries)
        if (books[key] case int id) id.toString(): value,
    };
    if (next.isNotEmpty &&
        !await Prefs().prefs.setString(_modes, jsonEncode(next))) {
      throw StateError('Could not restore local translation preferences');
    }
  }
}
