import 'package:anx_reader/enums/chart_mode.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

/// Immutable calendar bounds shared by the list, delete and undo UI.
class ReadingPeriod {
  const ReadingPeriod._(this.dates);
  final List<String> dates;

  factory ReadingPeriod(DateTime date, ChartMode mode, {bool day = false}) {
    String iso(DateTime d) => d.toIso8601String().substring(0, 10);
    final y = date.year, m = date.month;
    if (day) return ReadingPeriod._([iso(date), iso(date)]);
    final monday = date.day - date.weekday + 1;
    return ReadingPeriod._(switch (mode) {
      ChartMode.week => [
          iso(DateTime(y, m, monday)),
          iso(DateTime(y, m, monday + 6))
        ],
      ChartMode.month => [iso(DateTime(y, m)), iso(DateTime(y, m + 1, 0))],
      ChartMode.year => [iso(DateTime(y)), iso(DateTime(y, 12, 31))],
      ChartMode.heatmap => const [],
    });
  }

  String? get filter => dates.isEmpty ? null : 'DATE(date) BETWEEN ? AND ?';
}

/// Only lives as long as the statistic page. The durable outbox, by contrast,
/// survives closing the page or restarting offline.
class ReadingTimeEdit {
  ReadingTimeEdit._(this.bookId, this._seconds);
  final int bookId;
  final Map<String, int> _seconds;
  bool _restoring = false;

  static Future<ReadingTimeEdit> delete(
    Database db, {
    required int bookId,
    required ReadingPeriod period,
    required int expectedSeconds,
  }) =>
      db.transaction((txn) async {
        final where = ['book_id = ?', if (period.filter != null) period.filter!]
            .join(' AND ');
        final args = [bookId, ...period.dates];
        final rows =
            await txn.query('tb_reading_time', where: where, whereArgs: args);
        final removed = <String, int>{};
        final rawDates = <String>{};
        for (final row in rows) {
          final rawDate = row['date'] as String?;
          if (rawDate == null || rawDate.length < 10) continue;
          rawDates.add(rawDate);
          final date = rawDate.substring(0, 10);
          removed[date] = (removed[date] ?? 0) + (row['reading_time'] as int);
        }
        if (expectedSeconds <= 0 ||
            removed.values.fold<int>(0, (a, b) => a + b) != expectedSeconds) {
          throw StateError('Reading time changed since the list was displayed');
        }
        await txn.execute('''CREATE TABLE IF NOT EXISTS anx_pending_time_delete(
      book_id INTEGER NOT NULL, date TEXT NOT NULL, token TEXT NOT NULL UNIQUE,
      PRIMARY KEY(book_id, date))''');
        final batch = txn.batch();
        for (final date in rawDates) {
          batch.insert('anx_pending_time_delete',
              {'book_id': bookId, 'date': date, 'token': const Uuid().v4()},
              conflictAlgorithm: ConflictAlgorithm.replace);
        }
        batch.delete('tb_reading_time', where: where, whereArgs: args);
        await batch.commit(noResult: true);
        return ReadingTimeEdit._(bookId, removed);
      });

  // Compensating addition works even if the deletion has already reached
  // another device. Do not overwrite any time earned in the meantime.
  Future<void> undo(Database db) async {
    if (_restoring) return;
    _restoring = true;
    try {
      await db.transaction((txn) async {
        for (final entry in _seconds.entries) {
          final updated = await txn.rawUpdate('''UPDATE tb_reading_time
            SET reading_time=reading_time+? WHERE id=(SELECT id FROM tb_reading_time
            WHERE book_id=? AND date=? LIMIT 1)''',
              [entry.value, bookId, entry.key]);
          if (updated == 0) {
            await txn.insert('tb_reading_time', {
              'book_id': bookId,
              'date': entry.key,
              'reading_time': entry.value
            });
          }
        }
      });
    } catch (_) {
      _restoring = false;
      rethrow;
    }
  }
}
