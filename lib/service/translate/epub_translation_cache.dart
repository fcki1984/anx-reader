import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

String translationDigest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

/// Derived translations only. The temporary directory is outside book sync,
/// preference backups, and the database used for synced reading memories.
class EpubTranslationCache {
  EpubTranslationCache({this.path});
  static final instance = EpubTranslationCache();
  final String? path;
  Future<Database>? _opening;
  Future<Database> get _db => _opening ??= _open();

  Future<Database> _open() async {
    final file = path ??
        p.join((await getTemporaryDirectory()).path, 'epub_translations.db');
    await File(file).parent.create(recursive: true);
    final ffi =
        AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS;
    if (ffi) sqfliteFfiInit();
    return (ffi ? databaseFactoryFfi : databaseFactory).openDatabase(file,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onCreate: (db, _) => db.execute('''
          CREATE TABLE translations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            book TEXT NOT NULL, digest TEXT NOT NULL, value TEXT NOT NULL,
            UNIQUE(book, digest)
          )'''),
        ));
  }

  Future<Object?> read(String book, String digest, int? count) async {
    try {
      final rows = await (await _db).query('translations',
          columns: ['value'],
          where: 'book = ? AND digest = ?',
          whereArgs: [book, digest]);
      if (rows.isEmpty) return null;
      final data = jsonDecode(rows.single['value'] as String);
      if (data is String && data.trim().isNotEmpty) return data;
      if (data is List &&
          data.length == count &&
          data.isNotEmpty &&
          data.every((v) => v is String && v.trim().isNotEmpty)) {
        return data.cast<String>();
      }
    } catch (_) {
      // A damaged or evicted entry must never interrupt reading.
    }
    return null;
  }

  Future<void> write(String book, String digest, Object value) async {
    final encoded = jsonEncode(value);
    if (encoded.length > 32768) return;
    try {
      final db = await _db;
      final id = await db.insert(
          'translations', {'book': book, 'digest': digest, 'value': encoded},
          conflictAlgorithm: ConflictAlgorithm.replace);
      if (id % 100 == 0) {
        await db
            .delete('translations', where: 'id <= ?', whereArgs: [id - 20000]);
      }
    } catch (_) {
      // Cache writes are best effort.
    }
  }

  Future<void> clear(String book) async {
    await (await _db)
        .delete('translations', where: 'book = ?', whereArgs: [book]);
  }

  Future<void> close() async {
    final db = await _opening;
    _opening = null;
    await db?.close();
  }
}
