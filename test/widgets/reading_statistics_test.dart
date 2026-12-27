import 'package:anx_reader/widgets/statistic/statistic_card.dart';
import 'dart:async';
import 'dart:io';
import 'package:anx_reader/models/statistic_data_model.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/providers/statistic_data.dart';
import 'package:anx_reader/widgets/statistic/statistic_chart.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/dashboard_tiles_provider.dart';
import 'package:anx_reader/providers/reading_completion_provider.dart';
import 'package:anx_reader/providers/reading_streak_provider.dart';
import 'package:anx_reader/providers/notes_statistics.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/statistic/book_reading_chart.dart';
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
  testWidgets('unread books have no ordinal, first day and book id decide ties',
      (t) async {
    final a = (await t.runAsync(() => add(0)))!;
    final b = (await t.runAsync(() => add(0)))!;
    await t.pumpWidget(host(BookDetail(book: b)));
    Future<void> settle() async {
      for (var i = 0; i < 10; i++) {
        await t
            .runAsync(() => Future.delayed(const Duration(milliseconds: 12)));
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    await settle();
    final l = L10n.of(t.element(find.byType(BookDetail)));
    expect(find.text(l.bookshelfFilterNotStarted), findsOneWidget);
    expect(
        await t.runAsync(() => readingTimeDao.selectBookOrdinal(b.id)), isNull);
    for (final item in [(a, 2), (b, 2)]) {
      await t.runAsync(() => readingTimeDao.insertReadingSession(
          bookId: item.$1.id,
          readingTime: 50,
          startedAt: DateTime(2026, 1, item.$2)));
    }
    await settle();
    expect(find.text(l.bookshelfFilterNotStarted), findsNothing);
    expect(find.byTooltip(l.bookDetailOrdinalHint), findsOneWidget);
    expect(await t.runAsync(() => readingTimeDao.selectBookOrdinal(b.id)), 2);
    await t.runAsync(() => readingTimeDao.insertReadingSession(
        bookId: b.id, readingTime: 50, startedAt: DateTime(2026, 1, 1)));
    await settle();
    expect(container.read(bookDetailOrdinalProvider(b.id)).valueOrNull, 1);
    expect(await t.runAsync(() => readingTimeDao.selectBookOrdinal(a.id)), 2);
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
  testWidgets('statistics keeps the ranking and card while changing periods',
      (t) async {
    await t.binding.setSurfaceSize(const Size(800, 900));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final book = (await t.runAsync(() => add(55)))!;
    await t.runAsync(() => readingTimeDao.insertReadingSession(
        bookId: book.id, readingTime: 50, startedAt: DateTime.now()));
    await t.pumpWidget(host(const SingleChildScrollView(
        child: Column(
      children: [StatisticCard(), DateBooks()],
    ))));
    Future<void> wait() async {
      for (var i = 0; i < 10; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
        await t.pump(const Duration(milliseconds: 80));
      }
    }

    await wait();
    final card = find.byType(StatisticCard);
    final height = t.getSize(card).height;
    final row = find.byType(BookStatisticItem);
    expect(row.hitTestable(), findsOneWidget);
    expect(find.descendant(of: row, matching: find.byType(FutureBuilder<Book>)),
        findsNothing);
    final l = L10n.of(t.element(card));
    await t.tap(find.text(l.statisticMonth));
    await t.pump();
    expect(t.getSize(card).height, height);
    expect(find.byType(StatisticChart), findsOneWidget);
    expect(
        find.descendant(
            of: card, matching: find.byType(LinearProgressIndicator)),
        findsOneWidget);
    expect(row, findsOneWidget);
    expect(row.hitTestable(), findsNothing);
    await t.tap(find.text(l.statisticWeek));
    await wait();
    expect(t.getSize(card).height, height);
    expect(container.read(statisticDataProvider).requireValue.mode,
        ChartMode.week);
    expect(t.widget<StatisticChart>(find.byType(StatisticChart)).xLabels,
        hasLength(7));
    expect(t.widget<BookStatisticItem>(row).book.title, book.title);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'a failed or overtaken period cannot replace the last usable chart',
      (t) async {
    final pending = <Completer<StatisticDataModel>>[];
    container.dispose();
    container = ProviderContainer(overrides: [
      statisticDataProvider.overrideWith(() => _DelayedStatistics(pending)),
    ]);
    await t
        .pumpWidget(host(const SingleChildScrollView(child: StatisticCard())));
    for (var i = 0; i < 10 && pending.isEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await t.pump(const Duration(milliseconds: 16));
    }
    expect(pending, hasLength(1));
    final card = find.byType(StatisticCard);
    final l = L10n.of(t.element(card));
    final height = t.getSize(card).height;
    StatisticDataModel data(ChartMode mode) => StatisticDataModel.mock()
        .copyWith(mode: mode, readingTime: [120], xLabels: ['1']);
    pending.single.complete(data(ChartMode.week));
    await t.pumpAndSettle();
    expect(t.getSize(card).height, height);
    for (final mode in [ChartMode.month, ChartMode.year, ChartMode.week]) {
      await t.tap(find.text(switch (mode) {
        ChartMode.month => l.statisticMonth,
        ChartMode.year => l.statisticYear,
        _ => l.statisticWeek,
      }));
      await t.pump();
      await t.pump();
      expect(
          t
              .widget<SegmentedButton<ChartMode>>(
                  find.byType(SegmentedButton<ChartMode>))
              .selected,
          {mode});
      expect(find.byType(StatisticChart), findsOneWidget);
      expect(t.getSize(card).height, height);
    }
    expect(pending, hasLength(4));
    pending.last.completeError(StateError('simulated missing records'));
    await t.pumpAndSettle();
    expect(find.text(l.commonRetry), findsOneWidget);
    expect(find.byType(StatisticChart).hitTestable(), findsNothing);
    await t.tap(find.text(l.commonRetry));
    await t.pump();
    await t.pump();
    pending.last.complete(data(ChartMode.week));
    await t.pumpAndSettle();
    pending[2].complete(data(ChartMode.year));
    pending[1].completeError(StateError('late failure'));
    await t.pumpAndSettle();
    expect(container.read(statisticDataProvider).requireValue.mode,
        ChartMode.week);
    expect(find.text(l.commonRetry), findsNothing);
    expect(t.getSize(card).height, height);
  });

  test('continue reading stays in saved layouts but cannot be newly added', () {
    const tile = StatisticsDashboardTileType.continueReading;
    Prefs().statisticsDashboardTiles = [
      tile,
      StatisticsDashboardTileType.readingDaysTotal,
    ];
    final notifier = container.read(dashboardTilesProvider.notifier);
    expect(notifier.workingTiles, contains(tile));
    notifier.removeTile(tile);
    notifier.saveLayout();
    expect(notifier.availableTiles, isNot(contains(tile)));
    notifier.addTile(tile);
    expect(notifier.workingTiles, isNot(contains(tile)));
    expect(Prefs().statisticsDashboardTiles, isNot(contains(tile)));
  });
  test('the first partial month and week remain reachable', () {
    final first = DateTime(2021, 4, 29);
    for (final mode in [ChartMode.month, ChartMode.week, ChartMode.year]) {
      expect(
          statisticsPeriodDate(
              mode: mode,
              current: DateTime(2021, 5, 1),
              first: first,
              now: DateTime(2025),
              forward: false),
          first);
    }
  });
  test('concurrent folder creation and filtered dissolution preserve progress',
      () async {
    final books = [for (var i = 1; i <= 4; i++) await add(i)];
    container.listen(bookListProvider, (_, __) {});
    await container.read(bookListProvider.future);
    final shelf = container.read(bookListProvider.notifier);
    await Future.wait([
      shelf.createBookGroup(books.take(2).toList()),
      shelf.createBookGroup(books.skip(2).toList())
    ]);
    final groups = await container.read(bookListProvider.future);
    expect(groups.map((g) => g.first.groupId).toSet().length, 2);
    final folder = groups.first;
    expect(folder.length, 2);
    final first = folder.first;
    await bookDao.updateReadingProgress(
        bookId: first.id,
        expectedFilePath: first.filePath,
        expectedMd5: first.md5,
        lastReadPosition: 'p20',
        readingPercentage: 0.66,
        updateTime: DateTime.now());
    await shelf.createBookGroup(
        shelf.library.where((b) => b.groupId == first.groupId).toList(),
        target: 0);
    container.invalidate(bookListProvider);
    final saved = (await container.read(bookListProvider.future))
        .expand((g) => g)
        .toList();
    expect(saved.where((b) => b.groupId == 0), hasLength(2));
    expect(saved.firstWhere((b) => b.id == first.id).lastReadPosition, 'p20');
  });

  test('eight quick relocations produce a single shelf reload', () async {
    await add(12);
    int loads = 0;
    container.listen(bookListProvider, (_, next) {
      if (!next.isLoading && next.hasValue) loads++;
    });
    await container.read(bookListProvider.future);
    final initial = loads;
    for (var i = 0; i < 8; i++) {
      container.read(bookListProvider.notifier).scheduleProgressRefresh();
    }
    final done = container.read(bookListProvider.future);
    await Future<void>.delayed(const Duration(milliseconds: 450));
    await container.read(bookListProvider.future);
    expect(loads - initial, 1);
    expect(await done, isNotEmpty);
  });
  testWidgets('compact trend tile keeps both periods and a visible chart',
      (t) async {
    final tile = dashboardTileRegistry[
        StatisticsDashboardTileType.readingDurationLast7]!;
    for (final scale in [1.0, 1.5]) {
      await t.pumpWidget(host(Center(
          child: MediaQuery(
        key: ValueKey(scale),
        data: MediaQueryData(textScaler: TextScaler.linear(scale)),
        child: SizedBox(
          width: 190.7,
          height: 88,
          child: Consumer(
              builder: (context, ref, _) => tile.buildTile(context, ref)),
        ),
      ))));
      for (var i = 0; i < 8; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await t.pump(const Duration(milliseconds: 130));
      }
      final chart = find.byType(BookReadingChart);
      expect(t.takeException(), isNull);
      expect(t.widget<BookReadingChart>(chart).dates, hasLength(7));
      expect(t.getSize(chart).height, greaterThanOrEqualTo(24));
      await t.tap(find.byType(PopupMenuButton<int>));
      await t.pumpAndSettle();
      await t.tap(find.text('Past 30 days').last);
      await t.pumpAndSettle();
      expect(t.widget<BookReadingChart>(chart).dates, hasLength(30));
      expect(t.getSize(chart).height, greaterThanOrEqualTo(24));
      expect(t.takeException(), isNull);
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('7 and 30 day tiles can coexist and switch independently',
      (t) async {
    await t.pumpWidget(host(Row(children: [
      for (final type in [
        StatisticsDashboardTileType.readingDurationLast7,
        StatisticsDashboardTileType.readingDurationLast30
      ])
        SizedBox(
            width: 330,
            height: 174,
            child: Consumer(
                builder: (context, ref, _) =>
                    dashboardTileRegistry[type]!.buildTile(context, ref))),
    ])));
    for (var i = 0; i < 8; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await t.pump(const Duration(milliseconds: 130));
    }
    final controls = find.byType(SegmentedButton<int>);
    expect(controls, findsNWidgets(2));
    expect(t.widget<SegmentedButton<int>>(controls.first).selected, {7});
    expect(t.widget<SegmentedButton<int>>(controls.last).selected, {30});
    await t.tap(
        find.descendant(of: controls.first, matching: find.byType(Text)).last);
    await t.pump();
    expect(t.widget<SegmentedButton<int>>(controls.first).selected, {30});
    await t.pumpWidget(const SizedBox());
  });
  test('local streak ends today even after a sync from tomorrow', () async {
    final book = await add(38);
    final now = DateTime.now();
    Future<void> readOn(int offset) async {
      await readingTimeDao.insertReadingSession(
          bookId: book.id,
          readingTime: 6,
          startedAt: DateTime(now.year, now.month, now.day + offset, 12));
    }

    await readOn(1);
    container.listen(readingStreakProvider, (_, __) {});
    expect(
        (await container.read(readingStreakProvider.future)).currentStreak, 0);
    await readOn(-1);
    await container.read(readingStreakProvider.notifier).refresh();
    expect(
        (await container.read(readingStreakProvider.future)).currentStreak, 1);
    await readOn(0);
    await container.read(readingStreakProvider.notifier).refresh();
    final data = await container.read(readingStreakProvider.future);
    expect(data.currentStreak, 2);
    expect(data.longestStreak, 3);
    expect(data.lastReadingDay, DateTime(now.year, now.month, now.day + 1));
  });
  test(
      'trash retains the calendar and both note counters but hides book actions',
      () async {
    final book = await add(42);
    final db = await bookDao.database;
    for (final type in [
      'highlight',
      'bookmark',
      'thought:v1:user:first',
      'thought:v1:ai:second:first'
    ]) {
      await db.insert('tb_notes', {
        'book_id': book.id,
        'type': type,
        'color': type == 'bookmark' ? '0.25' : '66CCFF',
        'content': 'source',
        'chapter': 'Intro',
        'cfi': 'epubcfi(/6/2)',
        'create_time': '2026-12-31',
        'update_time': '2026-12-31',
      });
    }
    await readingTimeDao.insertReadingSession(
        bookId: book.id,
        readingTime: 6,
        startedAt: DateTime(2026, 12, 31, 23, 59, 57, 500));
    for (final deleted in [false, true, false]) {
      await db.update('tb_books', {'is_deleted': deleted ? 1 : 0},
          where: 'id=?', whereArgs: [book.id]);
      expect(await readingTimeDao.selectTotalNumberOfBook(), 1);
      expect(await readingTimeDao.selectTotalNumberOfDate(), 2);
      expect(await readingTimeDao.selectTotalNumberOfNotes(), 4);
      expect(await bookNoteDao.selectNoteBreakdown(),
          {'thoughts': 2, 'annotations': 2});
      expect(await readingTimeDao.selectAllReadingTimeGroupByDay(), {
        DateTime(2026, 12, 31): 2,
        DateTime(2027, 1, 1): 4,
      });
      expect(await readingTimeDao.selectBookReadingTimeOfAll(),
          hasLength(deleted ? 0 : 1));
      expect(
          await bookNoteDao.selectRandomNote(), deleted ? isNull : isNotNull);
    }
  });
  test('note counts use visible entries and refresh when notes change',
      () async {
    final book = await add(77);
    container.listen(notesStatisticsProvider, (_, __) {});
    expect(await container.read(notesStatisticsProvider.future),
        {'thoughts': 0, 'annotations': 0});

    await bookNoteDao.save(BookNote(
      bookId: book.id,
      content: 'highlight text',
      cfi: 'one',
      chapter: '1',
      type: 'highlight',
      color: '000000',
      updateTime: DateTime(2026, 1, 1),
    ));
    await bookNoteDao.save(BookNote(
      bookId: book.id,
      content: 'thought text',
      cfi: 'two',
      chapter: '1',
      type: 'thought:v1:user:one',
      color: '000000',
      readerNote: 'idea',
      updateTime: DateTime(2026, 1, 1),
    ));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(await container.read(notesStatisticsProvider.future),
        {'thoughts': 1, 'annotations': 1});
    expect((await bookNoteDao.selectRandomNote())?.content, 'highlight text');
    await (await bookDao.database).update('tb_books', {'is_deleted': 1},
        where: 'id=?', whereArgs: [book.id]);
    expect(await bookNoteDao.selectRandomNote(), isNull);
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

class _DelayedStatistics extends StatisticData {
  _DelayedStatistics(this.pending);
  final List<Completer<StatisticDataModel>> pending;

  @override
  Future<StatisticDataModel> build() {
    final load = Completer<StatisticDataModel>();
    pending.add(load);
    return load.future;
  }
}
