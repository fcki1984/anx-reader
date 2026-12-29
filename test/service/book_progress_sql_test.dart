import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;
import 'package:sqlite3/sqlite3.dart';

// Use the same SQL dialect as the release sqlite3.dll on Windows, even
// when the system SQLite accepts double-quoted string literals.
class _StrictProgressDao extends BookDao {
  final db = sqlite3.openInMemory();

  @override
  Future<int> update(String table, Map<String, Object?> values,
      {String? where,
      List<Object?>? whereArgs,
      ConflictAlgorithm? conflictAlgorithm,
      int? changedBookId}) async {
    final fields = values.keys.map((column) => '$column = ?').join(', ');
    db.execute('UPDATE $table SET $fields WHERE $where',
        [...values.values, ...?whereArgs]);
    return db.updatedRows;
  }
}

void main() {
  test('native requests normalize local offline and offset progress to UTC',
      () {
    final local = DateTime(2026, 3, 1, 14);
    final times = [
      local.toIso8601String(),
      '2026-03-01T14:00:00+08:00',
      '2026-03-01T01:00:00-05:00',
      '2026-03-01T06:00:00Z',
    ];
    final request = CloudPushRequest(idempotencyKey: 'wire-clock', books: [
      for (final time in times)
        SyncBookRecord.fromJson(
            {'bookKey': time, 'progressUpdateTimeIso': time})
    ]);
    final wire = request.toJson()['books'] as List;
    expect(wire.map((book) => book['progressUpdateTimeIso']), [
      local.toUtc().toIso8601String(),
      for (var i = 0; i < 3; i++) '2026-03-01T06:00:00.000Z',
    ]);
    expect(request.books.first.progressUpdateTimeIso, times.first);
  });

  test('progress saves on strict SQLite without overwriting another edition',
      () async {
    final dao = _StrictProgressDao();
    final db = dao.db;
    addTearDown(db.dispose);
    db.config.doubleQuotedStringLiterals = false;
    db.execute('''CREATE TABLE tb_books (
      id INTEGER PRIMARY KEY, file_path TEXT, file_md5 TEXT, is_deleted INTEGER,
      last_read_position TEXT, reading_percentage REAL, update_time TEXT, last_read_at TEXT)''');
    const page = 'cbz:1:3:3:0';
    Future<bool> save({bool first = false}) => dao.updateReadingProgress(
        bookId: 1,
        expectedFilePath: 'file/story.cbz',
        expectedMd5: 'current',
        lastReadPosition: page,
        readingPercentage: 1,
        updateTime: DateTime(2026),
        onlyIfUnread: first);
    for (final digest in ['current', '', null, 'replaced']) {
      db.execute(
          'INSERT OR REPLACE INTO tb_books VALUES (1, ?, ?, 0, ?, 0, NULL, NULL)',
          ['file/story.cbz', digest, 'cbz:1:2:3:0']);
      expect(await save(first: true), isFalse);
      expect(await save(), digest != 'replaced');
      final row = db.select('SELECT * FROM tb_books').single;
      final stamp = digest == 'replaced'
          ? null
          : DateTime(2026).toUtc().toIso8601String();
      expect(row['update_time'], stamp);
      expect(row['last_read_at'], stamp);
      expect(row['last_read_position'],
          digest == 'replaced' ? 'cbz:1:2:3:0' : page);
    }
    db.execute("UPDATE tb_books SET file_md5 = 'current', is_deleted = 1");
    expect(await save(), isFalse);
  });
}
