import 'package:anx_reader/dao/reading_time.dart';

class ReadingHistoryRepository {
  const ReadingHistoryRepository();

  Future<({int total, int seconds, List<Map<String, dynamic>> records})>
      fetchPage({
    int? bookId,
    DateTime? from,
    DateTime? to,
    required int limit,
    required int offset,
  }) async {
    final where = [
      'b.is_deleted=0',
      if (bookId != null) 'r.book_id = ?',
      if (from != null) 'date(r.date) >= date(?)',
      if (to != null) 'date(r.date) <= date(?)',
    ];
    final args = <Object?>[
      if (bookId != null) bookId,
      if (from != null) from.toIso8601String().substring(0, 10),
      if (to != null) to.toIso8601String().substring(0, 10)
    ];
    final source =
        'FROM tb_reading_time r JOIN tb_books b ON r.book_id=b.id WHERE ${where.join(" AND ")}';
    final db = await readingTimeDao.database;
    return db.transaction((txn) async {
      final totals = (await txn.rawQuery(
              'SELECT COUNT(*) AS n, SUM(r.reading_time) AS seconds $source',
              args))
          .single;
      final rows = await txn.rawQuery(
          'SELECT r.book_id, r.date, r.reading_time, b.title,b.author,b.group_id $source '
          'ORDER BY datetime(r.date) DESC, r.id DESC LIMIT ? OFFSET ?',
          [...args, limit, offset]);
      return (
        total: totals['n'] as int,
        seconds: totals['seconds'] as int? ?? 0,
        records: [
          for (final row in rows)
            <String, dynamic>{
              'bookId': row['book_id'],
              'bookTitle': row['title'],
              'author': row['author'],
              'date': row['date'],
              'readingDuration': '${row['reading_time']}s',
              'groupId': row['group_id'],
            }
        ]
      );
    });
  }
}
