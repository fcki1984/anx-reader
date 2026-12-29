import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/sort_field.dart';
import 'package:anx_reader/enums/sort_order.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/models/tb_group.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/search/search_page.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/book_player/local_book_chapter.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/bookshelf/book_opened_folder.dart';
import 'package:anx_reader/widgets/bookshelf/continue_reading_card.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as app;
import 'package:shared_preferences/shared_preferences.dart';

class _OfflineSync extends Notifier<SyncStateModel> implements Sync {
  @override
  SyncStateModel build() => Sync.initialState;
  int downloads = 0;
  @override
  Future<bool> downloadBook(Book book) async {
    downloads++;
    return false;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Books extends BookList {
  _Books(this.books);
  final List<Book> books;
  int? moved;
  int? target;
  String? created;
  @override
  Future<void> groupComics(List<Book> volumes,
      {int? target, String? name}) async {
    created = name;
    for (final volume in volumes) {
      final i = books.indexWhere((b) => b.id == volume.id);
      books[i] = volume.copyWith(groupId: target ?? 5);
    }
    await refresh();
  }

  @override
  Future<List<List<Book>>> build() async {
    final filter = ref.watch(readingStatusFilterNotifierProvider);
    return groupBooks(books
        .where((book) =>
            filter == ReadingStatusFilter.none || shelfStatus(book) == filter)
        .toList());
  }

  @override
  Iterable<Book> get library => books;

  @override
  Future<void> refresh() async => state = AsyncData(await build());

  @override
  Future<void> createBookGroup(List<Book> books, {int? target}) async {
    moved = books.first.id;
    this.target = target ?? books.last.id;
  }
}

class _Tags extends TagList {
  @override
  Future<List<Tag>> build() async => [];
}

class _Groups extends GroupDao {
  @override
  Future<List<TbGroup>> build() async =>
      [const TbGroup(id: 5, name: 'Fiction')];
}

Book _book(int id, {double progress = .41, int group = 0}) =>
    Book.mock().copyWith(
      id: id,
      title: 'Book $id with an unusually long title for a narrow screen',
      author: 'Writer $id',
      updateTime: DateTime(2026, 1, 31 - id),
      filePath: 'file/t$id.epub',
      groupId: group,
      readingPercentage: progress,
      lastReadPosition: progress > 0 ? 'cfi$id' : '',
    );

Book _comic(int id, {int page = 0, int group = 0}) =>
    _book(id, group: group).copyWith(
      title: 'Comic $id',
      author: 'Ink $id',
      filePath: 'file/t$id.CBZ',
      lastReadPosition:
          page == 0 ? '' : ComicProgress(page: page, total: 100).encode(),
      readingPercentage: page / 100,
    );

Future<_Books> _open(WidgetTester tester, List<Book> books,
    {double width = 390,
    double scale = 1,
    Widget home = const BookshelfPage()}) async {
  tester.view.physicalSize = Size(width, 940);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  late _Books shelf;
  await tester.pumpWidget(ProviderScope(
    overrides: [
      syncProvider.overrideWith(_OfflineSync.new),
      syncV2ReportProvider.overrideWith((ref) async => null),
      bookListProvider.overrideWith(() => shelf = _Books(books)),
      tagListProvider.overrideWith(_Tags.new),
      groupDaoProvider.overrideWith(_Groups.new),
    ],
    child: app.ChangeNotifierProvider.value(
      value: Prefs(),
      child: MaterialApp(
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: home,
      ),
    ),
  ));
  await tester.pumpAndSettle();
  return shelf;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.dragAndDropToCreateFolder, false);
  });

  for (final list in [true, false]) {
    testWidgets(
        'a tap brakes a 200-book fling and closing the reader restores the same row, list $list',
        (tester) async {
      Prefs().bookshelfListView = list;
      Prefs().sortField = SortFieldEnum.title;
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await _open(
        tester,
        List.generate(200, (i) => _book(i + 1)),
        home: BookshelfPage(controller: controller),
      );
      final shelf = find.byKey(const PageStorageKey('home-bookshelf'));
      final context = tester.element(shelf);
      final sync = ProviderScope.containerOf(context)
          .read(syncProvider.notifier) as _OfflineSync;
      controller.jumpTo(4500);
      await tester.pumpAndSettle();
      await tester.fling(shelf, const Offset(0, -450), 4200);
      await tester.pump();
      final released = controller.offset;
      await tester.pump(const Duration(milliseconds: 48));
      expect(controller.position.isScrollingNotifier.value, isTrue);
      final visible = find.byType(BookItem).evaluate().where((element) {
        final box = element.renderObject! as RenderBox;
        final center = box.localToGlobal(box.size.center(Offset.zero));
        return center.dy > 320 && center.dy < 720;
      }).first;
      final id = (visible.widget as BookItem).book.id;
      final card =
          find.byWidgetPredicate((w) => w is BookItem && w.book.id == id);
      final point = tester.getCenter(card);
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(sync.downloads, 0);
      expect(controller.position.isScrollingNotifier.value, isFalse);
      final saved = controller.offset;
      expect(saved, greaterThan(released));
      expect(tester.getCenter(card), point);
      await tester.tapAt(point);
      await tester.pumpAndSettle();
      expect(sync.downloads, 1);
      final nav = Navigator.of(context);
      final route = ReaderRoute<void>(
        cover: null,
        paper: Colors.black,
        builder: (_) => const Scaffold(backgroundColor: Colors.black),
      );
      nav.push(route);
      route.revealReader();
      await tester.pumpAndSettle();
      nav.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      expect(controller.offset, saved);
      expect(tester.getCenter(card), point);
      await tester.pumpAndSettle();
      expect(controller.offset, saved);
      expect(tester.getCenter(card), point);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        '100 books retain the last row and scroll position across tabs, list $list',
        (tester) async {
      Prefs().bookshelfListView = list;
      Prefs().autoHideBottomBar = true;
      final books = List.generate(100, (i) => _book(i + 1, progress: 0));
      var tab = 0;
      late ScrollController controller;
      await _open(tester, books,
          width: 360,
          scale: 1.4,
          home: StatefulBuilder(
              builder: (context, update) => MobileHomeFrame(
                    autoHide: true,
                    selected: tab,
                    destinations: const [
                      NavigationDestination(
                          icon: Icon(Icons.book), label: 'Library'),
                      NavigationDestination(
                          icon: Icon(Icons.settings), label: 'Preferences'),
                    ],
                    onSelect: (value) => update(() => tab = value),
                    body: (c) {
                      controller = c!;
                      return tab == 0
                          ? BookshelfPage(controller: c)
                          : ListView(
                              key: const PageStorageKey('home-settings'),
                              controller: c,
                              children: const [Text('Top of settings')],
                            );
                    },
                  )));
      final bar = find.byType(NavigationBar);
      final shelf = find.byKey(const PageStorageKey('home-bookshelf'));
      await tester.drag(shelf, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(bar, findsNothing);
      for (var i = 0; i < 5; i++) {
        controller.jumpTo(controller.position.maxScrollExtent);
        await tester.pumpAndSettle();
      }
      final last =
          find.byWidgetPredicate((w) => w is BookItem && w.book.id == 100);
      expect(
          tester.getBottomLeft(last).dy,
          lessThan(
              tester.getTopLeft(find.byIcon(Icons.arrow_upward_rounded)).dy));
      await tester.drag(shelf, const Offset(0, 110));
      await tester.pumpAndSettle();
      expect(bar, findsOneWidget);
      final saved = controller.offset;
      expect(saved, greaterThan(0));
      await tester.tap(find.text('Preferences'));
      await tester.pumpAndSettle();
      expect(controller.offset, 0);
      await tester.tap(find.text('Library'));
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(saved, 1));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('A27 a narrow empty shelf keeps recently deleted discoverable',
      (tester) async {
    final shelf = await _open(tester, [], width: 320, scale: 1.55);
    final restore = find.byTooltip('Recently deleted');
    expect(restore, findsNothing);
    shelf.hasRecentlyDeleted = true;
    await shelf.refresh();
    await tester.pumpAndSettle();
    expect(restore, findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(tester.getRect(restore).right, lessThan(320));
  });

  testWidgets(
      'shelf follows opens without a position but skips untouched and completed books',
      (tester) async {
    final active =
        _book(4, progress: 0).copyWith(lastReadAt: DateTime(2026, 3));
    final untouched =
        _book(1, progress: 0).copyWith(updateTime: DateTime(2026, 5));
    final finished =
        _book(2, progress: 1).copyWith(lastReadAt: DateTime(2026, 4));
    final legacy = _book(3, progress: .005);
    final shelf = await _open(tester, [untouched, finished, legacy, active]);
    expect(shelfLastRead(untouched), isNull);
    expect(shelfLastRead(legacy), legacy.updateTime);
    expect(shelf.sortBooks([...shelf.books]).map((b) => b.id), [2, 4, 3, 1]);
    expect(
        tester
            .widget<ContinueReadingCard>(find.byType(ContinueReadingCard))
            .title,
        active.title);
  });

  test('folder management uses the numeric title and author order of the shelf',
      () {
    final shelf = BookList();
    final rows = [
      for (final n in [10, 2, 1])
        _book(n).copyWith(title: '游记第${n}卷', author: 'Writer $n'),
    ];
    for (final field in [SortFieldEnum.title, SortFieldEnum.author]) {
      Prefs().sortField = field;
      Prefs().sortOrder = SortOrderEnum.ascending;
      expect(shelf.sortBooks([...rows]).map((b) => b.id), [1, 2, 10]);
      Prefs().sortOrder = SortOrderEnum.descending;
      expect(shelf.sortBooks([...rows]).map((b) => b.id), [10, 2, 1]);
    }
  });

  testWidgets('shelf sync conflict names the remote folder and owning shelf',
      (tester) async {
    await _open(tester, [_book(1)]);
    final l = L10n.of(tester.element(find.byType(BookshelfPage)));
    expect(FolderNameTaken.fromResponse({'error': 'library_changed'}), isNull);
    final conflict = FolderNameTaken.fromResponse(
        {'error': 'duplicate_folder_comic', 'name': 'Atlas'});
    expect(conflict!.message(l), contains('Atlas'));
    expect(conflict.message(l), contains('Comics'));
  });

  testWidgets(
      'folder management uses the unfiltered shelf and warns before shared edits',
      (tester) async {
    await _open(
        tester, [_book(1, group: 5), _book(2, group: 5), _comic(3, group: 5)],
        width: 340);
    await tester.tap(find.byTooltip('Sort'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Manage folders'));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    Finder inDialog(Finder matching) =>
        find.descendant(of: dialog, matching: matching);
    expect(inDialog(find.textContaining('Books · 2')), findsOneWidget);
    await tester.tap(inDialog(find.text('Comics')));
    await tester.pumpAndSettle();
    expect(inDialog(find.textContaining('Comics · 1')), findsOneWidget);
    await tester.tap(inDialog(find.text('Fiction')));
    await tester.pumpAndSettle();
    expect(
        find.textContaining('affects both Books and Comics'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first comic reveals tabs, each with its own resume card',
      (tester) async {
    final shelf = await _open(tester, [_book(1)]);
    final comics = find.byKey(const ValueKey('shelf-comics'));
    String resume() => tester
        .widget<ContinueReadingCard>(find.byType(ContinueReadingCard))
        .title;
    expect(comics, findsNothing);
    shelf.books.addAll([_comic(2, page: 100), _comic(3, page: 99), _comic(4)]);
    await shelf.refresh();
    shelf.showComics();
    await tester.pumpAndSettle();
    expect(comics, findsOneWidget);
    expect(resume(), 'Comic 3');
    expect(find.text('Page 99 of 100'), findsOneWidget);
    expect(
        find.descendant(
            of: find.byType(ContinueReadingCard),
            matching: find.text('Missing original')),
        findsOneWidget);
    expect(find.text('3 volumes'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('shelf-books')));
    await tester.pumpAndSettle();
    expect(resume(), _book(1).title);
    expect(find.byType(BookItem), findsOneWidget);
    await tester.tap(comics);
    await tester.pumpAndSettle();
    expect(resume(), 'Comic 3');
    shelf.books.removeWhere((b) => b.isComic);
    await shelf.refresh();
    await tester.pumpAndSettle();
    expect(comics, findsNothing);
    expect(resume(), _book(1).title);
  });

  testWidgets('comic filters and search use real pages and comic metadata only',
      (tester) async {
    final book = _book(1).copyWith(title: 'Comic 1', author: 'Ink 1');
    await _open(tester, [book, _comic(2, page: 1), _comic(3, page: 100)]);
    await tester.tap(find.byKey(const ValueKey('shelf-comics')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Switch to list view'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Finished'));
    await tester.pumpAndSettle();
    expect(tester.widget<BookItem>(find.byType(BookItem)).book.id, 3);

    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    expect(find.byType(TabBar), findsNothing);
    expect(find.byType(ChoiceChip), findsNWidgets(3));
    await tester.enterText(find.byType(TextField), 'iNk');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(
        tester
            .widgetList<BookItem>(find.byType(BookItem))
            .map((item) => item.book.id),
        unorderedEquals([2, 3]));
    await tester.tap(find.text('Title'));
    await tester.pumpAndSettle();
    expect(find.byType(BookItem), findsNothing);
    await tester.enterText(find.byType(TextField), 'Comic 2');
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(tester.widget<BookItem>(find.byType(BookItem)).book.id, 2);
  });

  testWidgets('comic actions can create and empty a one-volume group',
      (tester) async {
    final shelf = await _open(tester, [_comic(1)]);
    Future<void> tap(Finder f) async {
      await tester.tap(f);
      await tester.pumpAndSettle();
    }

    Future<void> groups() async {
      await tester.longPress(find.byType(BookItem));
      await tester.pumpAndSettle();
      await tap(find.byIcon(Icons.more_vert));
      expect(find.byIcon(Icons.cloud_upload_outlined), findsNothing);
      expect(find.byIcon(Icons.refresh), findsNothing);
      await tap(find.text('Group comics'));
    }

    await groups();
    await tap(find.text('New group'));
    await tester.enterText(find.byType(TextField), '  Fiction  ');
    await tester.pump();
    await tap(find.text('Save'));
    expect(shelf.created, 'Fiction');
    await tap(find.text('Fiction'));
    await groups();
    await tap(find.text('Remove from group'));
    expect(shelf.books.single.groupId, 0);
    expect(find.byType(BookOpenedFolder), findsNothing);
    expect(find.text('Fiction'), findsNothing);
  });

  testWidgets('comics-only shelf shows a one-volume group even at large type',
      (tester) async {
    await _open(tester, [_comic(1, group: 5)], width: 320, scale: 2);
    expect(find.text('Fiction'), findsOneWidget);
    expect(find.byType(ContinueReadingCard), findsNothing);
    await tester.tap(find.text('Fiction'));
    await tester.pumpAndSettle();
    expect(find.byType(BookOpenedFolder), findsOneWidget);
    expect(tester.widget<BookItem>(find.byType(BookItem)).book.id, 1);
    expect(tester.takeException(), isNull);
  });

  test('chapter label is local and only matches the exact book and location',
      () async {
    final book = _book(10);
    await LocalBookChapter.save(book, 'Chapter 4');
    expect(LocalBookChapter.read(book), 'Chapter 4');
    expect(
        LocalBookChapter.read(book.copyWith(lastReadPosition: 'new')), isNull);
    expect(
        LocalBookChapter.read(book.copyWith(filePath: 'replacement')), isNull);
    expect(
        (await Prefs().buildPrefsBackupMap())
            .keys
            .where((k) => k.startsWith('localBookChapter.')),
        isEmpty);
  });

  testWidgets(
      'a fresh import does not displace a saved position and list filters show all matches',
      (tester) async {
    final book = _book(2);
    await LocalBookChapter.save(book, 'Chapter 4');
    await _open(tester, [_book(1, progress: 0), book, _book(3, progress: 1)]);
    expect(find.text('Chapter 4'), findsOneWidget);
    expect(find.text('Download to device'), findsOneWidget);
    expect(find.byType(BookItem), findsNWidgets(3));
    await tester.tap(find.byTooltip('Switch to list view'));
    await tester.pumpAndSettle();
    expect(Prefs().bookshelfListView, isTrue);
    expect(find.byType(ContinueReadingCard), findsNothing);
    expect(find.text('Writer 2  ·  EPUB'), findsOneWidget);
    await tester.tap(find.text('Finished'));
    await tester.pumpAndSettle();
    expect(find.byType(BookItem), findsOneWidget);
    expect(find.text('100%'), findsOneWidget);
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.byType(BookItem), findsNWidgets(3));
  });

  testWidgets('no duplicate or empty section for one book', (tester) async {
    await _open(tester, [_book(4)]);
    expect(find.byType(BookItem), findsOneWidget);
    expect(find.text('Other books'), findsNothing);
  });

  testWidgets('custom sorting keeps all books in the grid', (tester) async {
    await _open(tester, [_book(1), _book(2)]);
    expect(find.byType(ContinueReadingCard), findsOneWidget);
    await tester.tap(find.byTooltip('Sort'));
    await tester.pumpAndSettle();
    // CheckedPopupMenuItem routes pointer events around the label.
    await tester.tapAt(tester.getCenter(find.text('Title')));
    await tester.pumpAndSettle();
    expect(Prefs().sortField, SortFieldEnum.title);
    expect(find.byType(ContinueReadingCard), findsNothing);
    expect(find.byType(BookItem), findsNWidgets(2));
  });

  testWidgets('latest reader label is available before the exit cache write',
      (tester) async {
    final book = _book(1);
    final shelf = await _open(tester, [book]);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(BookItem)));
    final reader = container.read(currentReadingProvider.notifier);
    reader.start(CurrentReadingState(
        book: book, cfi: book.lastReadPosition, chapterTitle: 'New position'));
    reader.finish();
    await shelf.refresh();
    await tester.pumpAndSettle();
    expect(find.text('New position'), findsOneWidget);
    expect(LocalBookChapter.read(book), isNull);
  });

  testWidgets('a new folder import does not promote older books in the folder',
      (tester) async {
    await _open(tester,
        [_book(1, progress: 0, group: 5), _book(2), _book(3, group: 5)]);
    expect(
        tester
            .widget<ContinueReadingCard>(find.byType(ContinueReadingCard))
            .title,
        _book(2).title);
  });

  testWidgets('grouped recent stays in the folder on desktop', (tester) async {
    await _open(tester, [_book(1, group: 5), _book(2, group: 5)], width: 1100);
    expect(tester.getSize(find.byType(ContinueReadingCard)).width,
        lessThanOrEqualTo(680));
    await tester.tap(find.text('Fiction'));
    await tester.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byType(BookOpenedFolder), matching: find.byType(BookItem)),
        findsNWidgets(2));
  });

  testWidgets(
      'narrow screen, long titles, missing covers and large type in both views',
      (tester) async {
    await _open(
        tester, [_book(1), _book(2, progress: 1), _book(3, progress: 0)],
        width: 320, scale: 2);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('Switch to list view'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty shelf offers import and no resume section',
      (tester) async {
    await _open(tester, [], width: 320, scale: 2);
    expect(find.text('Import books'), findsOneWidget);
    expect(find.byType(ContinueReadingCard), findsNothing);
  });

  testWidgets('a failed download leaves the reader closed and allows retry',
      (tester) async {
    await _open(tester, [_book(1)]);
    final container =
        ProviderScope.containerOf(tester.element(find.byType(BookItem)));
    final sync = container.read(syncProvider.notifier) as _OfflineSync;
    for (final count in [1, 2]) {
      await tester.tap(find.byType(ContinueReadingCard));
      await tester.pumpAndSettle();
      expect(sync.downloads, count);
      expect(find.text('Download to device'), findsOneWidget);
    }
  });

  testWidgets(
      'list shows saved PDF page and keyboard search opens the existing search page',
      (tester) async {
    Prefs().bookshelfListView = true;
    await _open(
        tester,
        [
          _book(1).copyWith(
              filePath: 'file/t.pdf', lastReadPosition: 'epubcfi(/6/46)')
        ],
        width: 1000);
    expect(find.text('Current Page 23'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus,
        isTrue);
  });

  testWidgets('filters with no matches keep controls available',
      (tester) async {
    Prefs().bookshelfListView = true;
    await _open(tester, [_book(1, progress: 0)]);
    await tester.tap(find.text('Finished'));
    await tester.pumpAndSettle();
    expect(find.text('No books match these filters'), findsOneWidget);
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.byType(BookItem), findsOneWidget);
  });

  for (final list in [true, false]) {
    testWidgets(
        'long press and drop creates a folder in ${list ? 'list' : 'cover'} view',
        (tester) async {
      Prefs().bookshelfListView = list;
      final shelf = await _open(tester, [_book(1), _book(2)]);
      final source = tester.getCenter(find.byType(BookItem).first);
      final destination = tester.getCenter(find.byType(BookItem).last);
      final gesture = await tester.startGesture(source);
      await tester.pump(const Duration(milliseconds: 400));
      await gesture.moveTo(destination);
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(shelf.moved, 1);
      expect(shelf.target, 2);
    });
  }
}
