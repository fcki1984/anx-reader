import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const libraryPreferencesFile = 'anx_shared_prefs.json';

/// Restores the live library inside Sync.restoreLibrary's exclusive section.
/// A missing preferences file is valid for old archives. A null result means
/// that the file could not be read, otherwise the result counts bad entries.
Future<int?> restoreLibraryBackup(Directory extractedDir) async {
  final translations =
      await _LocalTranslations.capture(await DBHelper().database);
  int? skipped;
  await BackupRestoreService.restoreFromExtractedDir(
    extractedDir: extractedDir,
    documentsDir: await getAnxDocumentDir(),
    databasesDir: await getAnxDataBasesDir(),
    closeDatabase: DBHelper.close,
    beforeSwap: translations.detach,
    openAndVerifyDatabase: () async {
      final db = await DBHelper().initDB();
      await db.rawQuery('SELECT COUNT(*) FROM tb_books');
    },
    afterRollback: translations.undo,
    restorePrefs: (dir) async {
      skipped = await _restorePreferences(dir, translations);
    },
  );
  return skipped;
}

Future<int?> _restorePreferences(
    String dir, _LocalTranslations translations) async {
  try {
    await translations.remap(await DBHelper().database);
    final file = File(p.join(dir, libraryPreferencesFile));
    if (!await file.exists()) return 0;
    final decoded = jsonDecode(await file.readAsString());
    if (decoded is Map<String, dynamic>) {
      return await Prefs().applyLibraryBackupPrefsMap(decoded);
    }
    AnxLog.warning('Library preferences have an unexpected format');
  } catch (e) {
    // FormatException may quote raw JSON from an old, unredacted backup.
    AnxLog.warning(
        'Library preferences could not be restored (${e.runtimeType})');
  }
  return null;
}

/// Only file fingerprints identify a book version across libraries. An id,
/// title or path can be reused for a different book, even in the same ZIP.
class _LocalTranslations {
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

  static Future<_LocalTranslations> capture(Database db) async {
    final state = _LocalTranslations();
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
