import 'package:anx_reader/dao/book.dart';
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
  test('progress saves on strict SQLite without overwriting another edition',
      () async {
    final dao = _StrictProgressDao();
    final db = dao.db;
    addTearDown(db.dispose);
    db.config.doubleQuotedStringLiterals = false;
    db.execute('''CREATE TABLE tb_books (
      id INTEGER PRIMARY KEY, file_path TEXT, file_md5 TEXT, is_deleted INTEGER,
      last_read_position TEXT, reading_percentage REAL, update_time TEXT)''');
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
          'INSERT OR REPLACE INTO tb_books VALUES (1, ?, ?, 0, ?, 0, NULL)',
          ['file/story.cbz', digest, 'cbz:1:2:3:0']);
      expect(await save(first: true), isFalse);
      expect(await save(), digest != 'replaced');
      final row = db.select('SELECT last_read_position FROM tb_books').single;
      expect(row['last_read_position'],
          digest == 'replaced' ? 'cbz:1:2:3:0' : page);
    }
    db.execute("UPDATE tb_books SET file_md5 = 'current', is_deleted = 1");
    expect(await save(), isFalse);
  });
}
