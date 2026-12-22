import 'dart:async';

import 'package:anx_reader/dao/base_dao.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/reading_time.dart';

class ReadingTimeDao extends BaseDao {
  ReadingTimeDao();

  final _recorded = StreamController<int>.broadcast();
  Stream<int> recordedFor(int bookId) =>
      _recorded.stream.where((id) => id == bookId);

  static const String table = 'tb_reading_time';

  Future<void> insertReadingTime(
    ReadingTime readingTime, {
    DateTime? startedAt,
  }) async {
    if (readingTime.readingTime <= 0) return;
    final sessionStart = readingTime.startedAt ?? startedAt;
    final segments = _splitByLocalDay(
      sessionStart ?? DateTime.now(),
      readingTime.readingTime,
    );
    final resolvedDay = segments.keys.first;
    readingTime.date ??= resolvedDay;

    await writeTransaction((txn) async {
      for (final segment in segments.entries) {
        final existing = await txn.rawQuery(
          'SELECT id, reading_time FROM $table WHERE book_id = ? AND DATE(date) = DATE(?) LIMIT 1',
          [readingTime.bookId, segment.key],
        );

        if (existing.isNotEmpty) {
          final current = existing.first['reading_time'] as int? ?? 0;
          await txn.update(
            table,
            {'reading_time': current + segment.value},
            where: 'id = ?',
            whereArgs: [existing.first['id']],
          );
        } else {
          await txn.insert(
            table,
            {
              'book_id': readingTime.bookId,
              'date': segment.key,
              'reading_time': segment.value,
            },
          );
        }
      }
    }, changedBookId: readingTime.bookId);
    _recorded.add(readingTime.bookId);
  }

  Future<void> insertReadingSession({
    required int bookId,
    required int readingTime,
    DateTime? startedAt,
  }) async {
    final session = ReadingTime(
      bookId: bookId,
      readingTime: readingTime,
      date: startedAt?.toIso8601String(),
    );

    await insertReadingTime(session, startedAt: startedAt);
  }

  /// Splits elapsed whole seconds at local midnight. Calendar boundaries are
  /// constructed in local time so DST days naturally last 23 or 25 hours.
  Map<String, int> _splitByLocalDay(DateTime start, int seconds) {
    if (seconds <= 0) return {_dayKey(start): seconds};
    final localStart = start.toLocal();
    final localEnd = localStart.add(Duration(seconds: seconds));
    var cursor = localStart;
    var allocatedSeconds = 0;
    final segments = <String, int>{};
    while (cursor.isBefore(localEnd)) {
      final nextMidnight = DateTime(cursor.year, cursor.month, cursor.day + 1);
      final segmentEnd =
          nextMidnight.isBefore(localEnd) ? nextMidnight : localEnd;
      final elapsedAtBoundary =
          segmentEnd.difference(localStart).inMicroseconds;
      final cumulativeSeconds = segmentEnd == localEnd
          ? seconds
          : elapsedAtBoundary ~/ Duration.microsecondsPerSecond;
      final portion = cumulativeSeconds - allocatedSeconds;
      final day = _dayKey(cursor);
      if (portion > 0) segments[day] = (segments[day] ?? 0) + portion;
      allocatedSeconds = cumulativeSeconds;
      cursor = segmentEnd;
    }
    return segments;
  }

  String _dayKey(DateTime dateTime) =>
      dateTime.toIso8601String().substring(0, 10);

  Future<List<ReadingTime>> selectAllReadingTime() async {
    return queryList(
      table,
      mapper: ReadingTime.fromDb,
      orderBy: 'datetime(date) DESC, id DESC',
    );
  }

  Future<int> selectTotalReadingTime() async {
    final result = await rawQuerySingle(
      'SELECT SUM(reading_time) AS total_sum FROM $table',
      mapper: (row) => row['total_sum'] as int? ?? 0,
    );
    return result ?? 0;
  }

  /// Use the recorded calendar date, including old rows with a time suffix.
  /// No matching row means the book has not yet accrued any reading time.
  Future<int?> selectBookOrdinal(int bookId) => rawQuerySingle<int>(
        """
    WITH first_read AS (
      SELECT book_id, MIN(substr(date, 1, 10)) AS first_day
      FROM $table
      WHERE reading_time > 0 AND date(date) IS NOT NULL
      GROUP BY book_id
    )
    SELECT COUNT(*) AS ordinal
    FROM first_read target
    JOIN first_read prior ON prior.first_day < target.first_day
      OR (prior.first_day = target.first_day AND prior.book_id <= target.book_id)
    WHERE target.book_id = ?
    HAVING COUNT(*) > 0
    """,
        arguments: [bookId],
        mapper: (row) => row['ordinal'] as int,
      );

  Future<int> selectTotalNumberOfBook() async {
    final result = await rawQuerySingle(
      'SELECT COUNT(DISTINCT book_id) AS total_count FROM $table',
      mapper: (row) => row['total_count'] as int? ?? 0,
    );
    return result ?? 0;
  }

  Future<int> selectTotalNumberOfDate() async {
    final result = await rawQuerySingle(
      'SELECT COUNT(DISTINCT DATE(date)) AS total_count FROM $table',
      mapper: (row) => row['total_count'] as int? ?? 0,
    );
    return result ?? 0;
  }

  Future<DateTime?> selectEarliestReadingDate() async {
    final value = await rawQuerySingle(
      'SELECT MIN(DATE(date)) AS earliest_day FROM $table',
      mapper: (row) => row['earliest_day'] as String?,
    );
    if (value == null) return null;
    return DateTime.tryParse(value);
  }

  Future<int> selectTotalNumberOfNotes() async {
    final result = await rawQuerySingle(
      'SELECT COUNT(*) AS total_count FROM tb_notes',
      mapper: (row) => row['total_count'] as int? ?? 0,
    );
    return result ?? 0;
  }

  Future<List<int>> selectReadingTimeOfWeek(DateTime dateTime) async {
    final start = DateTime(
        dateTime.year, dateTime.month, dateTime.day - dateTime.weekday + 1);
    final end = DateTime(start.year, start.month, start.day + 6);
    final rows = await rawQueryList(
      '''
      SELECT DATE(date) AS day, SUM(reading_time) AS total_sum 
      FROM $table 
      WHERE DATE(date) BETWEEN DATE(?) AND DATE(?) 
      GROUP BY day
      ''',
      arguments: [
        start.toIso8601String().substring(0, 10),
        end.toIso8601String().substring(0, 10),
      ],
      mapper: (row) => row,
    );

    final totals = {
      for (final row in rows)
        row['day'] as String: row['total_sum'] as int? ?? 0,
    };

    return List<int>.generate(7, (index) {
      final day = DateTime(start.year, start.month, start.day + index);
      final key = day.toIso8601String().substring(0, 10);
      return totals[key] ?? 0;
    });
  }

  Future<List<int>> selectReadingTimeOfMonth(DateTime dateTime) async {
    final firstDay = DateTime(dateTime.year, dateTime.month, 1);
    final lastDay = DateTime(dateTime.year, dateTime.month + 1, 0);

    final rows = await rawQueryList(
      '''
      SELECT DATE(date) AS day, SUM(reading_time) AS total_sum 
      FROM $table 
      WHERE DATE(date) BETWEEN DATE(?) AND DATE(?) 
      GROUP BY day
      ''',
      arguments: [
        firstDay.toIso8601String().substring(0, 10),
        lastDay.toIso8601String().substring(0, 10),
      ],
      mapper: (row) => row,
    );

    final totals = {
      for (final row in rows)
        row['day'] as String: row['total_sum'] as int? ?? 0,
    };

    final daysInMonth = lastDay.day;
    return List<int>.generate(daysInMonth, (index) {
      final day = DateTime(firstDay.year, firstDay.month, firstDay.day + index);
      final key = day.toIso8601String().substring(0, 10);
      return totals[key] ?? 0;
    });
  }

  Future<List<int>> selectReadingTimeOfYear(DateTime dateTime) async {
    final yearStart = DateTime(dateTime.year, 1, 1);
    final yearEnd = DateTime(dateTime.year, 12, 31);

    final rows = await rawQueryList(
      '''
      SELECT strftime('%Y-%m', date) AS month, SUM(reading_time) AS total_sum 
      FROM $table 
      WHERE DATE(date) BETWEEN DATE(?) AND DATE(?) 
      GROUP BY month
      ''',
      arguments: [
        yearStart.toIso8601String().substring(0, 10),
        yearEnd.toIso8601String().substring(0, 10),
      ],
      mapper: (row) => row,
    );

    final totals = {
      for (final row in rows)
        row['month'] as String: row['total_sum'] as int? ?? 0,
    };

    return List<int>.generate(12, (index) {
      final monthKey = DateTime(dateTime.year, index + 1, 1)
          .toIso8601String()
          .substring(0, 7);
      return totals[monthKey] ?? 0;
    });
  }

  Future<List<ReadingTime>> selectReadingTimeByBookId(int bookId) {
    return queryList(
      table,
      mapper: ReadingTime.fromDb,
      where: 'book_id = ?',
      whereArgs: [bookId],
      orderBy: 'datetime(date) DESC, id DESC',
    );
  }

  Future<List<ReadingTime>> queryReadingHistory({
    int? bookId,
    DateTime? from,
    DateTime? to,
    int? limit,
  }) async {
    final where = <String>[];
    final whereArgs = <Object?>[];

    if (bookId != null) {
      where.add('book_id = ?');
      whereArgs.add(bookId);
    }

    String? toDateTimeString(DateTime? date) => date?.toIso8601String();

    final fromStr = toDateTimeString(from);
    final toStr = toDateTimeString(to);

    if (fromStr != null) {
      where.add('datetime(date) >= datetime(?)');
      whereArgs.add(fromStr);
    }

    if (toStr != null) {
      where.add('datetime(date) <= datetime(?)');
      whereArgs.add(toStr);
    }

    return queryList(
      table,
      mapper: ReadingTime.fromDb,
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: where.isEmpty ? null : whereArgs,
      orderBy: 'datetime(date) DESC, id DESC',
      limit: limit,
    );
  }

  Future<List<Map<int, int>>> selectThisWeekBooks() async {
    final today = DateTime.now();
    final monday =
        DateTime(today.year, today.month, today.day - today.weekday + 1);
    final rows = await rawQueryList(
      '''
      SELECT book_id, SUM(reading_time) AS total_sum 
      FROM $table 
      WHERE DATE(date) >= DATE(?) 
      GROUP BY book_id 
      ORDER BY total_sum DESC
      ''',
      arguments: [monday.toIso8601String().substring(0, 10)],
      mapper: (row) => {
        (row['book_id'] as int?) ?? 0: row['total_sum'] as int? ?? 0,
      },
    );
    return rows;
  }

  Future<int> selectTotalReadingTimeByBookId(int bookId) async {
    final total = await rawQuerySingle(
      'SELECT SUM(reading_time) AS total_sum FROM $table WHERE book_id = ?',
      arguments: [bookId],
      mapper: (row) => row['total_sum'] as int? ?? 0,
    );
    return total ?? 0;
  }

  Future<List<Map<Book, int>>> _booksIn(ReadingPeriod period) async {
    final rows =
        await _aggregateByBook(where: period.filter, whereArgs: period.dates);
    return _attachBooks(rows);
  }

  Future<List<Map<Book, int>>> selectBookReadingTimeOfDay(DateTime date) =>
      _booksIn(ReadingPeriod(date, ChartMode.week, day: true));
  Future<List<Map<Book, int>>> selectBookReadingTimeOfWeek(DateTime date) =>
      _booksIn(ReadingPeriod(date, ChartMode.week));
  Future<List<Map<Book, int>>> selectBookReadingTimeOfMonth(DateTime date) =>
      _booksIn(ReadingPeriod(date, ChartMode.month));
  Future<List<Map<Book, int>>> selectBookReadingTimeOfYear(DateTime date) =>
      _booksIn(ReadingPeriod(date, ChartMode.year));

  Future<Map<DateTime, int>> selectAllReadingTimeGroupByDay() async {
    final rows = await rawQueryList(
      '''
      SELECT DATE(date) AS day, SUM(reading_time) AS total_time 
      FROM $table 
      GROUP BY day 
      ORDER BY day ASC
      ''',
      mapper: (row) => row,
    );

    final result = <DateTime, int>{};
    for (final row in rows) {
      // SQLite DATE() returns null for an unparseable legacy date. Keep the
      // stored row intact, but do not discard all the other heatmap days.
      final day = row['day'] as String?;
      if (day == null) continue;
      final date = DateTime.tryParse(day);
      if (date != null)
        result[date] = (row['total_time'] as num?)?.toInt() ?? 0;
    }
    return result;
  }

  Future<List<Map<Book, int>>> selectBookReadingTimeOfAll() async {
    final rows = await _aggregateByBook();
    return _attachBooks(rows);
  }

  Future<Map<String, dynamic>?> selectLatestReadingRecord() async {
    return await rawQuerySingle(
      '''
      SELECT book_id, date, reading_time 
      FROM $table 
      ORDER BY datetime(date) DESC, id DESC 
      LIMIT 1
      ''',
      mapper: (row) => row,
    );
  }

  Future<List<Map<String, dynamic>>> _aggregateByBook({
    String? where,
    List<Object?>? whereArgs,
  }) async {
    final db = await database;
    return db.rawQuery(
      '''
      SELECT book_id, SUM(reading_time) AS total_time 
      FROM $table 
      ${where != null ? 'WHERE $where' : ''} 
      GROUP BY book_id 
      ORDER BY total_time DESC
      ''',
      whereArgs,
    );
  }

  Future<List<Map<Book, int>>> _attachBooks(
      List<Map<String, dynamic>> rows) async {
    final ids = rows
        .map((row) => row['book_id'] as int?)
        .whereType<int>()
        .toSet()
        .toList();
    if (ids.isEmpty) {
      return const [];
    }

    final books = await bookDao.selectBooksByIds(ids);
    final bookMap = {for (final book in books) book.id: book};

    final result = <Map<Book, int>>[];
    for (final row in rows) {
      final bookId = row['book_id'] as int?;
      if (bookId == null) continue;
      final book = bookMap[bookId];
      if (book == null) continue;
      result.add({book: row['total_time'] as int? ?? 0});
    }
    return result;
  }

  Future<List<Map<String, dynamic>>> selectBookDailyReadingTime({
    required int bookId,
    required int days,
  }) async {
    final today = DateTime.now();
    final startDate = DateTime(today.year, today.month, today.day - days + 1);

    return rawQueryList(
      '''
      SELECT DATE(date) as day, SUM(reading_time) as total_time
      FROM $table
      WHERE book_id = ? AND DATE(date) >= DATE(?)
      GROUP BY day
      ORDER BY day ASC
      ''',
      arguments: [
        bookId,
        startDate.toIso8601String().substring(0, 10),
      ],
      mapper: (row) => {
        'day': row['day'] as String,
        'total_time': row['total_time'] as int? ?? 0,
      },
    );
  }

  Future<Map<DateTime, int>> selectDailyReadingTimeSince(
      DateTime startDate) async {
    final rows = await rawQueryList(
      '''
      SELECT DATE(date) as day, SUM(reading_time) as total_time
      FROM $table
      WHERE DATE(date) >= DATE(?)
      GROUP BY day
      ORDER BY day ASC
      ''',
      arguments: [startDate.toIso8601String().substring(0, 10)],
      mapper: (row) => row,
    );

    final result = <DateTime, int>{};
    for (final row in rows) {
      final day = row['day'] as String?;
      if (day == null) continue;
      result[DateTime.parse(day)] = row['total_time'] as int? ?? 0;
    }
    return result;
  }
}

final readingTimeDao = ReadingTimeDao();
