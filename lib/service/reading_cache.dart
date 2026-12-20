import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

String readingDigest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

String glossaryBookKey(Book book) => book.md5?.trim().isNotEmpty == true
    ? 'md5:${book.md5!.trim().toLowerCase()}'
    : '${book.id}:${book.filePath}';

String cacheBookHash(Book book) => readingDigest(glossaryBookKey(book));

enum ReadingCacheKind { audio, translations }

typedef ReadingCacheUsage = ({int audioBytes, int translations});

/// Derived data outside the library and WebDAV. The only persisted identifiers
/// are hashes. Both limits apply across books, on this device.
class ReadingCache {
  ReadingCache({this.path});
  static final instance = ReadingCache();
  static const fileName = 'epub_translations.db';
  static const mb = 1024 * 1024;
  final String? path;
  Future<Database>? _opening;

  int _revision = 0;
  int get revision => _revision;
  final _pending = <(String, String, int, Object?), Future<Uint8List>>{};

  int limit(ReadingCacheKind kind) =>
      Prefs().prefs.getInt('localReadingCache.${kind.name}') ??
      (kind == ReadingCacheKind.audio ? 256 * mb : 20000);

  Future<void> setLimit(ReadingCacheKind kind, int value) async {
    if (value < 0) throw ArgumentError.value(value, 'value');
    final db = await _db;
    await Prefs().prefs.setInt('localReadingCache.${kind.name}', value);
    await db.transaction((txn) => _trim(txn, kind));
  }

  Future<Database> get _db => _opening ??= _open();

  Future<Database> _open() async {
    try {
      final file = path ?? p.join((await getAnxCacheDir()).path, fileName);
      await File(file).parent.create(recursive: true);
      // Android and Apple already kept v1 in the app cache directory. On
      // Windows TEMP belongs to this user but differs from the app cache.
      if (path == null && AnxPlatform.isWindows && !await File(file).exists()) {
        final old =
            File(p.join((await getTemporaryDirectory()).path, fileName));
        if (await old.exists()) {
          try {
            await old.rename(file);
          } on FileSystemException {
            // A temporary drive can be on a different volume.
            await old.copy(file);
            await old.delete();
          }
        }
      }
      final ffi =
          AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS;
      if (ffi) sqfliteFfiInit();
      return await (ffi ? databaseFactoryFfi : databaseFactory).openDatabase(
        file,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 2,
          onConfigure: (db) async {
            // Release space on eviction as well as on explicit cleanup.
            final previous = await db.rawQuery('PRAGMA auto_vacuum');
            if (previous.single.values.first != 1) {
              await db.execute('PRAGMA auto_vacuum = FULL');
              if (await db.getVersion() > 0) await db.execute('VACUUM');
            }
          },
          onCreate: (db, _) async {
            await db.execute('''
              CREATE TABLE translations (
                id INTEGER PRIMARY KEY AUTOINCREMENT, book TEXT NOT NULL,
                digest TEXT NOT NULL, value TEXT NOT NULL, UNIQUE(book, digest)
              )''');
            await _addAudio(db);
          },
          onUpgrade: (db, _, __) => _addAudio(db),
          onOpen: (db) => db.transaction((txn) async {
            for (final kind in ReadingCacheKind.values) {
              await _trim(txn, kind);
            }
          }),
        ),
      );
    } catch (_) {
      _opening = null;
      rethrow;
    }
  }

  Future<void> _addAudio(Database db) async {
    await db.execute(
        'ALTER TABLE translations ADD COLUMN used INTEGER NOT NULL DEFAULT 0');
    await db.execute('CREATE INDEX translation_lru ON translations(used)');
    await db.execute('''
      CREATE TABLE audio (
        id INTEGER PRIMARY KEY, book TEXT NOT NULL, digest TEXT NOT NULL,
        used INTEGER NOT NULL, bytes INTEGER NOT NULL, value BLOB NOT NULL,
        UNIQUE(book, digest)
      )''');
    await db.execute('CREATE INDEX audio_lru ON audio(used, bytes)');
  }

  Future<void> _trim(Transaction txn, ReadingCacheKind kind) async {
    final max = limit(kind);
    if (max == 0) {
      await txn.delete(kind.name);
      return;
    }
    if (kind == ReadingCacheKind.translations) {
      final size = (await txn.rawQuery('SELECT COUNT(*) FROM translations'))
          .single
          .values
          .first as int;
      if (size > max) {
        await txn.rawDelete('''DELETE FROM translations WHERE id IN
          (SELECT id FROM translations ORDER BY used, id LIMIT ?)''',
            [size - max]);
      }
      return;
    }
    final size =
        (await txn.rawQuery('SELECT COALESCE(SUM(bytes), 0) FROM audio'))
            .single
            .values
            .first as int;
    var excess = size - max;
    while (excess > 0) {
      final oldest = await txn
          .rawQuery('SELECT id, bytes FROM audio ORDER BY used, id LIMIT 256');
      if (oldest.isEmpty) return;
      final ids = <int>[];
      for (final row in oldest) {
        ids.add(row['id'] as int);
        excess -= row['bytes'] as int;
        if (excess <= 0) break;
      }
      await txn.delete('audio',
          where: 'id IN (${List.filled(ids.length, '?').join(',')})',
          whereArgs: ids);
    }
  }

  Future<void> _touch(Transaction txn, ReadingCacheKind kind, Object? id) =>
      txn.update(kind.name, {'used': DateTime.now().microsecondsSinceEpoch},
          where: 'id = ?', whereArgs: [id]);

  Future<Object?> read(String book, String digest, int? count) async {
    if (limit(ReadingCacheKind.translations) == 0) return null;
    try {
      return await (await _db).transaction<Object?>((txn) async {
        final rows = await txn.query('translations',
            columns: ['id', 'value'],
            where: 'book = ? AND digest = ?',
            whereArgs: [book, digest]);
        if (rows.isEmpty) return null;
        final data = jsonDecode(rows.single['value'] as String);
        await _touch(txn, ReadingCacheKind.translations, rows.single['id']);
        if (data is String && data.trim().isNotEmpty) return data;
        if (data is List &&
            data.length == count &&
            data.isNotEmpty &&
            data.every((v) => v is String && v.trim().isNotEmpty)) {
          return data.cast<String>();
        }
        return null;
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> write(String book, String digest, Object value,
      {required int revision}) async {
    final encoded = jsonEncode(value);
    if (encoded.length > 32768 || limit(ReadingCacheKind.translations) == 0) {
      return;
    }
    await _write(
        ReadingCacheKind.translations, book, digest, encoded, revision);
  }

  Future<void> _write(ReadingCacheKind kind, String book, String digest,
      Object data, int revision) async {
    try {
      await (await _db).transaction((txn) async {
        // Clearing the cache while a request is running must stay effective.
        if (revision != _revision || limit(kind) == 0) return;
        if (data is Uint8List && data.length > limit(kind)) return;
        await txn.insert(
            kind.name,
            {
              'book': book,
              'digest': digest,
              'used': DateTime.now().microsecondsSinceEpoch,
              if (data is Uint8List) 'bytes': data.length,
              'value': data,
            },
            conflictAlgorithm: ConflictAlgorithm.replace);
        await _trim(txn, kind);
      });
    } catch (_) {
      // A damaged or evicted cache must never interrupt reading or playback.
    }
  }

  Future<Uint8List?> _audio(String book, String digest) async {
    try {
      return await (await _db).transaction((txn) async {
        // Android CursorWindow cannot always hold a whole long utterance.
        final rows = await txn.rawQuery('''
          SELECT id, bytes, substr(value, 1, ?) AS chunk FROM audio
          WHERE book = ? AND digest = ?''', [mb, book, digest]);
        if (rows.isEmpty) return null;
        final row = rows.single;
        final bytes = BytesBuilder(copy: false)..add(row['chunk'] as Uint8List);
        while (bytes.length < (row['bytes'] as int)) {
          final next = await txn.rawQuery(
              'SELECT substr(value, ?, ?) FROM audio WHERE id = ?',
              [bytes.length + 1, mb, row['id']]);
          final chunk = next.single.values.first as Uint8List;
          if (chunk.isEmpty) return null;
          bytes.add(chunk);
        }
        await _touch(txn, ReadingCacheKind.audio, row['id']);
        return bytes.takeBytes();
      });
    } catch (_) {
      return null;
    }
  }

  /// Coalesce concurrent prefetches within a run. Reopening the same passage
  /// may reuse saved bytes, but must never wait for a cancelled synthesizer.
  Future<Uint8List> audio(
      String book, String digest, Future<Uint8List> Function() synthesize,
      {Object? playback}) {
    if (limit(ReadingCacheKind.audio) == 0) return synthesize();
    final key = (book, digest, _revision, playback);
    return _pending.putIfAbsent(key, () async {
      try {
        final cached = await _audio(book, digest);
        if (cached != null) return cached;
        final data = await synthesize();
        if (data.isNotEmpty) {
          await _write(ReadingCacheKind.audio, book, digest, data, key.$3);
        }
        return data;
      } finally {
        _pending.remove(key);
      }
    });
  }

  Future<Map<String, ReadingCacheUsage>> usage() async {
    final rows = await (await _db).rawQuery('''
      SELECT book, SUM(bytes) AS bytes, SUM(entries) AS entries FROM (
        SELECT book, SUM(bytes) AS bytes, 0 AS entries FROM audio GROUP BY book
        UNION ALL
        SELECT book, 0, COUNT(*) FROM translations GROUP BY book
      ) GROUP BY book ORDER BY bytes DESC, entries DESC''');
    return {
      for (final row in rows)
        row['book'] as String: (
          audioBytes: row['bytes'] as int,
          translations: row['entries'] as int,
        )
    };
  }

  Future<void> clear({String? book, ReadingCacheKind? kind}) async {
    _revision++;
    await (await _db).transaction((txn) async {
      for (final table in ReadingCacheKind.values) {
        if (kind != null && kind != table) continue;
        await txn.delete(table.name,
            where: book == null ? null : 'book = ?',
            whereArgs: book == null ? null : [book]);
      }
    });
  }

  Future<void> close() async {
    final db = await _opening;
    _opening = null;
    await db?.close();
  }
}
