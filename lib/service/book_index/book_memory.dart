import 'dart:io';
import 'dart:math';

import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Derived text only. Source passages, prompts and vectors belong elsewhere.
/// Callers include the memory kind and prompt version in the entry key.
typedef MemoryEntry = ({int updatedAt, String value});

class BookMemory {
  BookMemory({this.dbPathOverride});

  static final instance = BookMemory();
  final String? dbPathOverride;
  Future<Database>? _opening;

  Future<Database> get _db => _opening ??= _open();

  Future<Database> _open() async {
    try {
      final path = dbPathOverride ??
          p.join(await getAnxDataBasesPath(), 'book_memory.db');
      await File(path).parent.create(recursive: true);
      final ffi =
          AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS;
      if (ffi) sqfliteFfiInit();
      return await (ffi ? databaseFactoryFfi : databaseFactory).openDatabase(
        path,
        options: OpenDatabaseOptions(
          version: 1,
          singleInstance: false,
          onCreate: (db, _) async {
            // REPLACE allocates a fresh revision even if the device clock
            // moves backwards. It also distinguishes edits made during a PUT.
            await db.execute('''
              CREATE TABLE entries (
                revision INTEGER PRIMARY KEY AUTOINCREMENT,
                bookKey TEXT NOT NULL,
                entryKey TEXT NOT NULL,
                updatedAt INTEGER NOT NULL,
                value TEXT NOT NULL,
                UNIQUE(bookKey, entryKey)
              )
            ''');
            await db.execute('''
              CREATE TABLE receipts (
                deviceId TEXT NOT NULL,
                bookKey TEXT NOT NULL,
                digest TEXT NOT NULL,
                revision INTEGER,
                PRIMARY KEY(deviceId, bookKey)
              )
            ''');
          },
        ),
      );
    } catch (_) {
      _opening = null;
      rethrow;
    }
  }

  Future<void> close() async {
    final db = await _opening;
    _opening = null;
    await db?.close();
  }

  Future<void> resetSyncState() async {
    await (await _db).delete('receipts');
  }

  /// Previous releases cached generated chapter summaries outside of chats.
  /// Avoid creating a database when checking for them on a fresh install.
  Future<bool> hasSavedSummaries() async {
    final path =
        dbPathOverride ?? p.join(await getAnxDataBasesPath(), 'book_memory.db');
    if (!await File(path).exists()) return false;
    return (await (await _db).query('entries',
            columns: ['revision'],
            where: "entryKey LIKE 'summary:%'",
            limit: 1))
        .isNotEmpty;
  }

  Future<List<({String bookKey, String text})>> savedSummaries() async {
    final rows = await (await _db).query('entries',
        columns: ['bookKey', 'value'],
        where: "entryKey LIKE 'summary:%'",
        orderBy: 'updatedAt DESC');
    return [
      for (final row in rows)
        (bookKey: row['bookKey'] as String, text: row['value'] as String)
    ];
  }

  Future<String?> read(String bookKey, String entryKey) async {
    final rows = await (await _db).query(
      'entries',
      columns: ['value'],
      where: 'bookKey = ? AND entryKey = ?',
      whereArgs: [bookKey.trim().toLowerCase(), entryKey],
    );
    return rows.isEmpty ? null : rows.single['value'] as String;
  }

  Future<void> write(String bookKey, String entryKey, String value) async {
    final key = bookKey.trim().toLowerCase();
    if (key.isEmpty || entryKey.isEmpty || value.trim().isEmpty) return;
    await (await _db).transaction((txn) async {
      final rows = await txn.query(
        'entries',
        where: 'bookKey = ? AND entryKey = ?',
        whereArgs: [key, entryKey],
      );
      final previous = rows.singleOrNull;
      if (previous?['value'] == value) return;
      final last = previous?['updatedAt'] as int? ?? 0;
      await txn.insert(
          'entries',
          {
            'bookKey': key,
            'entryKey': entryKey,
            'updatedAt': max(DateTime.now().microsecondsSinceEpoch, last + 1),
            'value': value,
          },
          conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<Map<String, int>> revisions() async {
    final rows = await (await _db).rawQuery(
      'SELECT bookKey, MAX(revision) AS revision FROM entries GROUP BY bookKey',
    );
    return {
      for (final row in rows) row['bookKey'] as String: row['revision'] as int
    };
  }

  Future<({int revision, Map<String, MemoryEntry> entries})> snapshot(
    String bookKey,
  ) async {
    final rows = await (await _db).query(
      'entries',
      where: 'bookKey = ?',
      whereArgs: [bookKey],
      orderBy: 'entryKey',
    );
    final entries = <String, MemoryEntry>{};
    var revision = 0;
    for (final row in rows) {
      revision = max(revision, row['revision'] as int);
      entries[row['entryKey'] as String] = (
        updatedAt: row['updatedAt'] as int,
        value: row['value'] as String,
      );
    }
    return (revision: revision, entries: entries);
  }

  /// Resolve each entry independently, breaking timestamp ties by value.
  /// Compare inside the transaction so a slow download cannot undo local edits.
  Future<void> merge(String bookKey, Map<String, MemoryEntry> incoming) async {
    await (await _db).transaction((txn) async {
      final batch = txn.batch();
      for (final entry in incoming.entries) {
        final item = entry.value;
        batch.rawInsert('''
          INSERT OR REPLACE INTO entries (bookKey, entryKey, updatedAt, value)
          SELECT ?, ?, ?, ?
          WHERE NOT EXISTS (
            SELECT 1 FROM entries WHERE bookKey = ? AND entryKey = ?
              AND (updatedAt > ? OR (updatedAt = ? AND value >= ?))
          )
        ''', [
          bookKey,
          entry.key,
          item.updatedAt,
          item.value,
          bookKey,
          entry.key,
          item.updatedAt,
          item.updatedAt,
          item.value,
        ]);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<Map<String, ({String digest, int? revision})>> receipts(
      String deviceId) async {
    final rows = await (await _db).query(
      'receipts',
      where: 'deviceId = ?',
      whereArgs: [deviceId],
    );
    return {
      for (final row in rows)
        row['bookKey'] as String: (
          digest: row['digest'] as String,
          revision: row['revision'] as int?,
        ),
    };
  }

  Future<void> recordTransfer(String deviceId, String bookKey, String digest,
      {int? revision}) async {
    await (await _db).insert(
        'receipts',
        {
          'deviceId': deviceId,
          'bookKey': bookKey,
          'digest': digest,
          'revision': revision,
        },
        conflictAlgorithm: ConflictAlgorithm.replace);
  }
}
