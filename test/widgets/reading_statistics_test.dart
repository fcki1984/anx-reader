import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/dashboard_tiles_provider.dart';
import 'package:anx_reader/providers/reading_completion_provider.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:anx_reader/widgets/statistic/statistics_dashboard_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as provider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;
  late ProviderContainer container;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-stats');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    container = ProviderContainer();
    await L10n.delegate.load(const Locale("en"));
  });
  tearDown(() async {
    container.dispose();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  Widget host(Widget child) => UncontrolledProviderScope(
      container: container,
      child: provider.ChangeNotifierProvider<Prefs>.value(
          value: Prefs(),
          child: MaterialApp(
              navigatorKey: navigatorKey,
              locale: const Locale('en'),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: Scaffold(body: child))));
  Future<Book> add(num n, {bool deleted = false, bool comic = false}) async {
    final book = Book.mock().copyWith(
        id: -1,
        title: 'P$n',
        filePath: '$n.${comic ? 'cbz' : 'epub'}',
        coverPath: '$n.jpg',
        readingPercentage: n / 100,
        isDeleted: deleted,
        lastReadPosition: comic ? 'cbz:1:$n:100:0' : '');
    book.id = await bookDao.insertBook(book);
    return book;
  }

  test(
      'books with time count once even on two days, progress alone never counts',
      () async {
    final book = await add(60);
    await add(100);
    expect(await readingTimeDao.selectTotalNumberOfBook(), 0);
    for (final day in [1, 2]) {
      await readingTimeDao.insertReadingSession(
          bookId: book.id, readingTime: 1, startedAt: DateTime(2026, 1, day));
      expect(await readingTimeDao.selectTotalNumberOfBook(), 1);
    }
  });
  test(
      'completion follows the entire refreshed library across panes and filters',
      () async {
    for (final n in [60, 92, 93, 95, 98, 59.99]) {
      await add(n);
    }
    await add(97.9, deleted: true);
    container.listen(readingCompletionProvider, (_, __) {});
    Future<List<String>> titles() async =>
        (await container.read(readingCompletionProvider.future))
            .map((e) => e.title)
            .toList();
    expect(await titles(), ['P95', 'P93', 'P92', 'P60']);
    final almost = await add(97.99);
    expect(shelfPercent(almost), 97);
    expect(shelfStatus(almost), ReadingStatusFilter.reading);
    final comic = await add(98, comic: true);
    final done = await add(100, comic: true);
    expect(shelfStatus(comic), ReadingStatusFilter.reading);
    expect(shelfStatus(done), ReadingStatusFilter.finished);
    await container.read(bookListProvider.notifier).refresh();
    expect(await titles(), ['P98', 'P97.99', 'P95', 'P93', 'P92']);
    await bookDao.updateBook(almost.copyWith(readingPercentage: .98));
    await bookDao.updateBook(comic.copyWith(
        lastReadPosition: 'cbz:1:100:100:0', readingPercentage: 1));
    await container.read(bookListProvider.notifier).refresh();
    expect(await titles(), ['P95', 'P93', 'P92', 'P60']);
    container
        .read(readingStatusFilterNotifierProvider.notifier)
        .toggle(ReadingStatusFilter.finished);
    await container.read(bookListProvider.future);
    expect(await titles(), ['P95', 'P93', 'P92', 'P60']);
  });
  testWidgets(
      'dashboard refuses the last removal, plus and save survive reopening',
      (t) async {
    for (final stale in [
      <String>[],
      ['obsolete', 'unknown']
    ]) {
      SharedPreferences.setMockInitialValues(
          {'statisticsDashboardTiles': stale});
      await Prefs().initPrefs();
      expect(Prefs().statisticsDashboardTiles, defaultStatisticsDashboardTiles);
    }
    final dash = container.read(dashboardTilesProvider.notifier);
    for (final tile in dash.workingTiles.toList()) {
      dash.removeTile(tile);
    }
    expect(dash.workingTiles, hasLength(1));
    await t.pumpWidget(host(const StatisticsDashboardTitle()));
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byIcon(Icons.add));
    await t.pump();
    for (var i = 0; i < 12; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 25)));
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pump(const Duration(milliseconds: 500));
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.descendant(
        of: find.byType(AddTileSheetContent),
        matching: find.byIcon(Icons.add)));
    await t.pump();
    await t.tap(find.byIcon(Icons.close));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.tap(find.byIcon(Icons.save));
    await t.pump();
    final reopened = DashboardTilesNotifier();
    expect(reopened.workingTiles, hasLength(2));
    expect(reopened.workingTiles, dash.workingTiles);
    reopened.dispose();
    await t.pumpWidget(const SizedBox());
    await t.runAsync(() => Future.delayed(const Duration(milliseconds: 120)));
    await t.pump();
  });
  testWidgets('detail scroll reuses one query, switch and time edits refresh',
      (t) async {
    final a = (await t.runAsync(() => add(60)))!;
    final b = (await t.runAsync(() => add(70)))!;
    Future<void> record(Book book, int day) =>
        t.runAsync(() => readingTimeDao.insertReadingSession(
            bookId: book.id,
            readingTime: 60,
            startedAt: DateTime(2026, 1, day)));
    await record(a, 2);
    await record(b, 3);
    final queries = <int>[];
    container.dispose();
    container = ProviderContainer(overrides: [
      bookDetailTimeDaoProvider.overrideWithValue(_CountingDao(queries))
    ]);
    Future<void> settle() async {
      for (var i = 0; i < 8; i++) {
        await t
            .runAsync(() => Future.delayed(const Duration(milliseconds: 12)));
        await t.pump(const Duration(milliseconds: 100));
      }
    }

    await t.pumpWidget(host(BookDetail(book: a)));
    await settle();
    expect(queries, [a.id]);
    final view = find.byType(CustomScrollView).first;
    for (final delta in [-220.0, -160.0, -900.0, 1700.0]) {
      await t.drag(view, Offset(0, delta));
      await settle();
    }
    expect(queries, [a.id]);
    await t.pumpWidget(host(BookDetail(book: b)));
    await settle();
    expect(queries, [a.id, b.id]);
    expect(find.text('2026-01-02'), findsNothing);
    await record(b, 4);
    await settle();
    await t.drag(view, const Offset(0, -1200));
    await settle();
    expect(find.text('2026-01-03'), findsOneWidget);
    expect(find.text('2026-01-04'), findsOneWidget);
    await t.runAsync(() async {
      await ReadingTimeEdit.delete(await readingTimeDao.database,
          bookId: b.id,
          period:
              ReadingPeriod(DateTime(2026, 1, 4), ChartMode.week, day: true),
          expectedSeconds: 60);
    });
    container.invalidate(bookDetailTimesProvider);
    await settle();
    expect(find.text('2026-01-04'), findsNothing);
    expect(find.text('2026-01-03'), findsOneWidget);
    expect(queries, [a.id, b.id, b.id, b.id]);
    await t.pumpWidget(const SizedBox());
  });
}

class _CountingDao extends ReadingTimeDao {
  _CountingDao(this.queries);
  final List<int> queries;
  @override
  Stream<int> recordedFor(int bookId) => readingTimeDao.recordedFor(bookId);
  @override
  selectReadingTimeByBookId(int bookId) {
    queries.add(bookId);
    return super.selectReadingTimeByBookId(bookId);
  }
}
