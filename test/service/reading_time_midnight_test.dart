import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/reading_session.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late int bookId;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('reading-time-midnight');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    bookId = await bookDao.insertBook(Book.mock().copyWith(
      id: -1,
      title: 'clock',
      filePath: 'clock.epub',
      coverPath: 'clock.jpg',
    ));
  });

  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test(
      'checkpoints do not discard short tails, count twice, or join short visits',
      () {
    final clock = _Clock();
    final time = ForegroundReadingTime(clock: clock);
    final start = DateTime(2026, 1, 1, 23, 59, 57);
    time.start(at: start);
    clock.seconds = 4;
    expect(time.take(), isNull);
    clock.seconds = 5;
    expect(time.take(), (start: start, seconds: 5));
    expect(time.take(), isNull);
    clock.seconds = 8;
    expect(time.take(finish: true),
        (start: DateTime(2026, 1, 2, 0, 0, 2), seconds: 3));
    expect(time.take(finish: true), isNull);
    for (final n in [3, 4]) {
      time.start();
      clock.seconds = n;
      expect(time.take(finish: true), isNull);
    }
  });
  test(
      'failed pre-midnight write and later visit retain separate dates on retry',
      () async {
    var failed = true;
    final queue =
        PdfPersistenceCoordinator(insertReadingTime: (book, seconds, at) async {
      if (failed) throw StateError('sqlite busy');
      await readingTimeDao.insertReadingSession(
          bookId: book, readingTime: seconds, startedAt: at);
    });
    queue.recordPendingReadingTime(PendingPdfReadingTime(
        bookId: bookId,
        readingSeconds: 5,
        startedAt: DateTime(2026, 12, 1, 23, 59, 58)));
    expect((await queue.flushAll(maxAttemptsPerItem: 1)).allSucceeded, isFalse);
    failed = false;
    queue.recordPendingReadingTime(PendingPdfReadingTime(
        bookId: bookId,
        readingSeconds: 8,
        startedAt: DateTime(2026, 12, 4, 9)));
    expect(await queue.flushBeforeSync(), isTrue);
    expect(queue.hasPendingWrites, isFalse);
    final rows = await readingTimeDao.selectReadingTimeByBookId(bookId);
    expect({for (final row in rows) row.date: row.readingTime},
        {'2026-12-01': 2, '2026-12-02': 3, '2026-12-04': 8});
  });
  test('splits a local midnight session and preserves elapsed seconds',
      () async {
    await readingTimeDao.insertReadingSession(
      bookId: bookId,
      readingTime: 180,
      startedAt: DateTime(2026, 3, 8, 23, 59),
    );
    final rows = await readingTimeDao.selectReadingTimeByBookId(bookId);
    expect(rows.map((row) => [row.date, row.readingTime]).toList(), [
      ['2026-03-09', 120],
      ['2026-03-08', 60],
    ]);
    expect(await readingTimeDao.selectTotalReadingTime(), 180);
  });

  test('DAO preserves caller-selected short durations', () async {
    await readingTimeDao.insertReadingSession(
        bookId: bookId, readingTime: 4, startedAt: DateTime(2026, 3, 8));
    expect(await readingTimeDao.selectTotalReadingTime(), 4);
    await readingTimeDao.insertReadingSession(
        bookId: bookId, readingTime: 5, startedAt: DateTime(2026, 3, 8));
    expect(await readingTimeDao.selectTotalReadingTime(), 9);
  });

  test('all reader formats share the five second recording boundary', () {
    expect(shouldRecordReadingSession(4), isFalse);
    expect(shouldRecordReadingSession(5), isTrue);
    expect(shouldRecordReadingSession(6), isTrue);
  });

  test('fractional start before midnight assigns the elapsed second after it',
      () async {
    await readingTimeDao.insertReadingSession(
      bookId: bookId,
      readingTime: 1,
      startedAt: DateTime(2026, 11, 1, 23, 59, 59, 800),
    );
    final rows = await readingTimeDao.selectReadingTimeByBookId(bookId);
    expect(rows.map((row) => [row.date, row.readingTime]).toList(), [
      ['2026-11-02', 1],
    ]);
  });

  test('November month and week queries return each local calendar day once',
      () async {
    for (var day = 1; day <= 30; day++) {
      await readingTimeDao.insertReadingSession(
        bookId: bookId,
        readingTime: day,
        startedAt: DateTime(2026, 11, day, 12),
      );
    }
    final month = await readingTimeDao.selectReadingTimeOfMonth(
      DateTime(2026, 11, 15),
    );
    expect(month, List<int>.generate(30, (index) => index + 1));
    final week = await readingTimeDao.selectReadingTimeOfWeek(
      DateTime(2026, 11, 15),
    );
    expect(week, [9, 10, 11, 12, 13, 14, 15]);
  });

  test('DST midnight splitting conserves seconds and does not create a gap',
      () async {
    await readingTimeDao.insertReadingSession(
      bookId: bookId,
      readingTime: 240,
      startedAt: DateTime(2026, 3, 8, 1, 59),
    );
    final rows = await readingTimeDao.selectReadingTimeByBookId(bookId);
    expect(rows.map((row) => [row.date, row.readingTime]).toList(), [
      ['2026-03-08', 240],
    ]);
    expect(rows.fold<int>(0, (sum, row) => sum + row.readingTime), 240);
  });

  test('earliest date uses DATE and empty database returns null', () async {
    expect(await readingTimeDao.selectEarliestReadingDate(), isNull);
    await readingTimeDao.insertReadingSession(
        bookId: bookId, readingTime: 10, startedAt: DateTime(2020, 2, 3, 22));
    expect(
        await readingTimeDao.selectEarliestReadingDate(), DateTime(2020, 2, 3));
  });

  test(
      'a malformed legacy date does not hide valid heatmap days or get rewritten',
      () async {
    final db = await readingTimeDao.database;
    await db.insert('tb_reading_time',
        {'book_id': bookId, 'date': 'bad-date', 'reading_time': 22});
    await readingTimeDao.insertReadingSession(
        bookId: bookId, readingTime: 65, startedAt: DateTime(2026, 11, 1, 21));
    expect(await readingTimeDao.selectAllReadingTimeGroupByDay(), {
      DateTime(2026, 11, 1): 65,
    });
    expect(await readingTimeDao.selectEarliestReadingDate(),
        DateTime(2026, 11, 1));
    expect(
        (await db.query('tb_reading_time', where: "date = 'bad-date'"))
            .single['reading_time'],
        22);
  });

  test('deleting split days removes both rows and undo restores their totals',
      () async {
    await readingTimeDao.insertReadingSession(
      bookId: bookId,
      readingTime: 180,
      startedAt: DateTime(2026, 3, 8, 23, 59),
    );
    final db = await DBHelper().database;
    final first = await ReadingTimeEdit.delete(
      db,
      bookId: bookId,
      period: ReadingPeriod(DateTime(2026, 3, 8), ChartMode.week, day: true),
      expectedSeconds: 60,
    );
    final second = await ReadingTimeEdit.delete(
      db,
      bookId: bookId,
      period: ReadingPeriod(DateTime(2026, 3, 9), ChartMode.week, day: true),
      expectedSeconds: 120,
    );
    expect(await readingTimeDao.selectTotalReadingTime(), 0);
    final deletes = await db.query('anx_pending_time_delete');
    expect(deletes.map((row) => row['date']).toSet(),
        {'2026-03-08', '2026-03-09'});
    await first.undo(db);
    await second.undo(db);
    expect(await readingTimeDao.selectTotalReadingTime(), 180);
  });
}

class _Clock implements Stopwatch {
  int seconds = 0;
  @override
  bool isRunning = false;
  @override
  Duration get elapsed => Duration(seconds: seconds);
  @override
  void start() => isRunning = true;
  @override
  void stop() => isRunning = false;
  @override
  void reset() => seconds = 0;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
