import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:sqlite3/sqlite3.dart';

// Run as a fresh OS process. The parent kills this process with the SQLite
// connection still open as soon as the position and reading time are durable.
Future<void> main(List<String> args) async {
  final db = sqlite3.open(args.single);
  db.execute('PRAGMA journal_mode=WAL');
  db.execute('BEGIN IMMEDIATE');
  db.execute(
      'UPDATE tb_books SET last_read_position=?, reading_percentage=?, '
      'update_time=? WHERE id=?',
      [
        'epubcfi(/6/18!/4/6/1:12)',
        0.18,
        DateTime.now().toUtc().toIso8601String(),
        124
      ]);
  if (db.updatedRows != 1) throw StateError('Expected edition 124');
  db.execute(
      'INSERT INTO tb_reading_time(book_id,date,reading_time) VALUES(?,?,?)',
      [124, '2026-03-14', 37]);
  db.execute('COMMIT');
  stdout.writeln('committed');
  await stdout.flush();
  await stdin.drain<void>();
  db.dispose();
}
