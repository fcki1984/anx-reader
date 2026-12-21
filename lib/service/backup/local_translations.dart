import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/v2/book_settings_codec.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Only file fingerprints identify a book version across libraries. An id,
/// title or path can be reused for a different book, even in the same ZIP.
class LocalTranslations {
  static const _pdf = 'pdfBookConfigs';
  static const _pdfBackup = 'localReadingCache.pdfBeforeRestore';
  static const _modes = 'bookTranslationModes';
  static const _session = 'localEpubTranslation.';
  final Map<String, String?> _detached = {};
  final Map<String, String> _modesByBook = {};
  Map<String, dynamic> _pdfByBook = {};
  String? _pdfSnapshot;
  String? _priorSnapshot;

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
    // A ZIP may omit preferences altogether, and a database-only restore
    // always does. Preserve the old ID map locally before swapping libraries.
    // A complete ZIP will apply its own map only after this remapping.
    if (prefs.get(_pdf) case String raw) {
      state._detached[_pdf] = raw;
      state._priorSnapshot = prefs.getString(_pdfBackup);
      final local = {_pdf: raw};
      var ids = <int, String>{};
      try {
        ids = await BookSettingsCodec.verifiedBooks(db,
            local: local, remoteBookKeys: const {});
        state._pdfByBook = BookSettingsCodec.encode(local, ids);
      } on FormatException {
        // Keep unreadable settings in the recovery copy, never reassign
        // their local IDs to books in the next library.
      }
      state._pdfSnapshot = jsonEncode({
        'raw': raw,
        'editions': {
          for (final entry in ids.entries) '${entry.key}': entry.value
        },
      });
    }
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
          // A legacy non-AI mode starts sending text as soon as the book
          // opens. The catalogue alone does not establish which bytes the
          // reader authorized, especially across a database-only swap.
          final verified = await BookSettingsCodec.verifiedBooks(db,
              local: const {},
              remoteBookKeys: {
                for (final MapEntry(:key, value: id) in books.entries)
                  if (modes['$id'] is String) key,
              });
          for (final MapEntry(key: id, value: key) in verified.entries) {
            state._modesByBook[key] = modes['$id'] as String;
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
    if (_pdfSnapshot case final snapshot?) {
      if (!await Prefs().prefs.setString(_pdfBackup, snapshot)) {
        throw StateError('Could not retain PDF book settings');
      }
    }
    for (final key in _detached.keys) {
      if (!await Prefs().prefs.remove(key)) {
        throw StateError('Could not detach local book preferences');
      }
    }
  }

  Future<void> undo() async {
    for (final MapEntry(:key, :value) in _detached.entries) {
      if (value != null && !await Prefs().prefs.setString(key, value)) {
        throw StateError('Could not reattach local book preferences');
      }
    }
    if (_pdfSnapshot != null) {
      final restored = _priorSnapshot == null
          ? await Prefs().prefs.remove(_pdfBackup)
          : await Prefs().prefs.setString(_pdfBackup, _priorSnapshot!);
      if (!restored) throw StateError('Could not restore PDF settings backup');
    }
  }

  Future<void> remap(Database db) async {
    if (_pdfByBook.isEmpty && _modesByBook.isEmpty) return;
    final ids = await BookSettingsCodec.verifiedBooks(db,
        local: const {},
        remoteBookKeys: {..._pdfByBook.keys, ..._modesByBook.keys});
    if (_pdfByBook.isNotEmpty) {
      final patch = BookSettingsCodec.decode(_pdfByBook, const {}, ids);
      if (patch[_pdf] case String raw) {
        if (!await Prefs().prefs.setString(_pdf, raw)) {
          throw StateError('Could not restore PDF book settings');
        }
      }
    }
    if (_modesByBook.isEmpty) return;
    final next = {
      for (final MapEntry(key: id, value: key) in ids.entries)
        if (_modesByBook[key] case String mode) '$id': mode,
    };
    if (next.isNotEmpty &&
        !await Prefs().prefs.setString(_modes, jsonEncode(next))) {
      throw StateError('Could not restore local translation preferences');
    }
  }
}
