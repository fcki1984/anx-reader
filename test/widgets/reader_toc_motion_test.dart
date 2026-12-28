import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/providers/book_toc.dart' show bookTocProvider;
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/book_player/toc_thought.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/book_notes_list.dart';
import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:anx_reader/widgets/reading_page/side_by_side.dart';
import 'package:anx_reader/widgets/reading_page/widgets/book_toc.dart';
import 'package:anx_reader/widgets/reading_page/toc_widget.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _profile = bool.fromEnvironment('ANX_TOC_PROFILE');
const _length = 2000;
const _target = 1650;

TocItem _chapter(int i, {List<TocItem> children = const []}) => TocItem(
      id: '$i',
      href: 'chapter$i.xhtml',
      label: 'Chapter $i',
      subitems: children,
      level: 0,
      startPage: i + 1,
      startPercentage: i / _length,
    );

// Looking up the active href may inspect the tree. Preparing every label,
// percentage and row widget before the drawer paints is unnecessary.
class _MeasuredChapter extends TocItem {
  _MeasuredChapter(this.index, this.reads)
      : super(
            id: '$index',
            href: 'chapter$index.xhtml',
            label: 'Chapter $index',
            subitems: const [],
            level: 0,
            startPage: index + 1,
            startPercentage: index / _length);
  final int index;
  final Set<int> reads;

  @override
  String get label {
    reads.add(index);
    return super.label;
  }
}

class _Book extends EpubPlayerState {
  final jumps = <String>[];
  @override
  void goToHref(String href) => jumps.add(href);
  @override
  void goToCfi(String cfi) => jumps.add(cfi);
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _Key extends GlobalObjectKey<EpubPlayerState> {
  const _Key(this.currentState) : super(currentState);
  @override
  final _Book currentState;
}

class _Notes extends BookNotesController {
  void publish(BookNotesState data) => state = AsyncData(data);

  @override
  Future<BookNotesState> build(Book book) async {
    const sort =
        NotesSortMode(field: NotesSortField.cfi, direction: SortDirection.asc);
    final notes = List.generate(
        _length,
        (i) => BookNote(
            id: i + 1,
            bookId: book.id,
            content: 'Passage $i',
            cfi: 'epubcfi(/6/${2 * i + 2}!/4/2:5)',
            chapter: 'Chapter $i',
            type: 'highlight',
            color: 'FFD700',
            updateTime: DateTime(2026, 1, 1)));
    return BookNotesState(
      book: book,
      allNotes: notes,
      visibleNotes: notes,
      viewSortMode: sort,
      exportSortMode: sort,
      showBookmarks: true,
      enabledTypeColors: NoteFilterDefaults.initialTypeColorSelection(),
      selectedNoteIds: {},
    );
  }
}

class _Bookmarks extends Bookmark {
  _Bookmarks(this.count);
  final int count;
  @override
  Future<List<BookmarkModel>> build(int bookId) async => List.generate(
      count,
      (i) => BookmarkModel(
          id: i + 1,
          bookId: bookId,
          content: 'Marker $i',
          cfi: PdfLocator.encodePageCfi(i + 1),
          chapter: 'Title $i',
          percentage: i / count,
          updateTime: DateTime(2026)));
}

class _Fixture {
  final player = _Key(_Book()
    ..book = Book.mock()
    ..chapterHref = _chapter(_target).href
    ..chapterCurrentPage = 3
    ..chapterTotalPages = 18);
  late final book = player.currentState.book;
  late final container = ProviderContainer(overrides: [
    bookNotesControllerProvider(book).overrideWith(_Notes.new),
    BookmarkProvider(book.id).overrideWith(() => _Bookmarks(bookmarkCount)),
  ]);
  final chapters = List.generate(_length, (i) => _chapter(i));

  final int bookmarkCount;
  _Fixture({this.bookmarkCount = 0}) {
    addTearDown(container.dispose);
    container.read(bookTocProvider.notifier).setToc(chapters);
  }

  Widget host(Widget child) => UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(body: child),
        ),
      );

  Widget get toc => BookToc(
        epubPlayerKey: player,
        hideAppBarAndBottomBar: (_) {},
        closeDrawer: () {},
      );

  Widget get tabs => TocWidget(
      epubPlayerKey: player,
      hideAppBarAndBottomBar: (_) {},
      closeDrawer: () {});

  Widget get notes => BookNotesList(book: book, reading: true);

  final pdfEvents = <String>[];
  Widget pdf(PdfTextSearchSession session,
          {int tab = 0, int switchToken = 0, int focusToken = 0}) =>
      PdfDrawer(
          initialTabIndex: tab,
          tabSwitchToken: switchToken,
          focusSearchToken: focusToken,
          bookId: book.id,
          currentPage: _target + 1,
          totalPages: _length,
          currentChapterHref: player.currentState.chapterHref,
          isDocumentReady: true,
          searchSession: session,
          searchStatus: PdfSearchUiStatus.idle,
          onGoToPage: (page) async => pdfEvents.add('page $page'),
          onGoToHref: (href) async => pdfEvents.add(href),
          onGoToSearchMatch: (_) async => false,
          onStartSearch: (query) => pdfEvents.add(query),
          onCancelSearch: () {},
          onClearSearch: () {},
          onCloseDrawer: () => pdfEvents.add('closed'));
}

Finder get _scroll => find.byWidgetPredicate(
    (w) => w is Scrollable && w.axisDirection == AxisDirection.down);
Finder get _current => find.text('Chapter $_target');

void _checkCoverage(WidgetTester tester, Finder rows) {
  final viewport = tester.getRect(_scroll);
  final bounds = rows
      .evaluate()
      .map((element) {
        final box = element.renderObject! as RenderBox;
        return box.localToGlobal(Offset.zero) & box.size;
      })
      .where((r) => r.overlaps(viewport))
      .toList()
    ..sort((a, b) => a.top.compareTo(b.top));
  expect(bounds, isNotEmpty);
  expect(bounds.first.top, lessThanOrEqualTo(viewport.top + 1));
  expect(bounds.last.bottom, greaterThanOrEqualTo(viewport.bottom - 1));
  for (var i = 1; i < bounds.length; i++) {
    expect(bounds[i].top, closeTo(bounds[i - 1].bottom, 1));
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.bookNotesOperations, false);
  });

  for (final pdf in [false, true]) {
    final format = pdf ? 'PDF' : 'EPUB';
    testWidgets(
        '$format bookmarks stop on touch and preserve a partial row on tab taps',
        (t) async {
      final f = _Fixture(bookmarkCount: 400);
      final session = PdfTextSearchSession(PdfViewerController());
      addTearDown(session.dispose);
      await t.pumpWidget(f.host(pdf ? f.pdf(session) : f.tabs));
      await t.pumpAndSettle();
      final contents = find.text('Contents');
      final bookmarks = find.text('Bookmark');
      final viewport = _scroll.hitTestable();
      final toc = t.state<ScrollableState>(viewport).position;
      toc.jumpTo(351.75);
      await t.pumpAndSettle();
      await t.tap(bookmarks);
      await t.pumpAndSettle();
      final position = t.state<ScrollableState>(viewport).position;
      position.jumpTo(489.5);
      await t.pumpAndSettle();
      final touch = t.getCenter(viewport);
      await t.flingFrom(touch, const Offset(0, -180), 3000);
      await t.pump(const Duration(milliseconds: 32));
      final atTouch = position.pixels;
      await t.tapAt(touch);
      await t.pumpAndSettle();
      expect(position.pixels, closeTo(atTouch, .1));
      expect(f.pdfEvents, isEmpty);
      expect(f.player.currentState.jumps, isEmpty);
      await t.flingFrom(touch, const Offset(0, -180), 3000);
      await t.pump(const Duration(milliseconds: 32));
      final atTab = position.pixels;
      await t.tap(contents);
      await t.pumpAndSettle();
      expect(t.state<ScrollableState>(viewport).position.pixels,
          closeTo(351.75, .1));
      await t.tap(bookmarks);
      await t.pumpAndSettle();
      expect(t.state<ScrollableState>(viewport).position.pixels,
          closeTo(atTab, .1));
      expect(f.pdfEvents, isEmpty);
      expect(f.player.currentState.jumps, isEmpty);
      final row = find.textContaining('Marker ').hitTestable().first;
      final page = int.parse(t.widget<Text>(row).data!.split(' ').last) + 1;
      await t.tap(row);
      await t.pumpAndSettle();
      if (pdf) {
        expect(f.pdfEvents, ['page $page', 'closed']);
      } else {
        expect(f.player.currentState.jumps, [PdfLocator.encodePageCfi(page)]);
      }
    });

    testWidgets('$format only relocates on demand after browsing bookmarks',
        (t) async {
      final f = _Fixture(bookmarkCount: 400);
      final session = PdfTextSearchSession(PdfViewerController());
      addTearDown(session.dispose);
      Future<void> publish() =>
          t.pumpWidget(f.host(pdf ? f.pdf(session) : f.tabs));
      await publish();
      await t.pumpAndSettle();
      // The selected EPUB title loses its second line of page details.
      // Compare the row anchor, not the re-centred glyphs inside it.
      final row = pdf
          ? _current
          : find.ancestor(of: _current, matching: find.byType(TocItemWidget));
      final y = t.getTopLeft(row).dy;
      await t.tap(find.text('Bookmark'));
      await t.pumpAndSettle();
      f.player.currentState.chapterHref = f.chapters[40].href;
      await publish();
      await t.pumpAndSettle();
      await t.tap(find.text('Contents'));
      await t.pumpAndSettle();
      expect(t.getTopLeft(row).dy, closeTo(y, .1));
      expect(find.text('Chapter 40'), findsNothing);
      await t.tap(find.byIcon(Icons.my_location));
      await t.pump();
      expect(find.text('Chapter 40').hitTestable(), findsOneWidget);
      expect(f.pdfEvents, isEmpty);
      expect(f.player.currentState.jumps, isEmpty);
    });

    testWidgets(
        '$format diagonal drags stay in the drawer and wheel scroll stays in its tab',
        (t) async {
      final f = _Fixture(bookmarkCount: 400);
      final session = PdfTextSearchSession(PdfViewerController());
      addTearDown(session.dispose);
      final host = GlobalKey<ScaffoldState>();
      await t.pumpWidget(f.host(Scaffold(
          key: host, drawer: Drawer(child: pdf ? f.pdf(session) : f.tabs))));
      await t.pumpAndSettle();
      host.currentState!.openDrawer();
      await t.pumpAndSettle();
      final viewport = _scroll.hitTestable();
      final outline = t.state<ScrollableState>(viewport).position;
      await t.sendEventToBinding(PointerScrollEvent(
          position: t.getCenter(viewport),
          scrollDelta: const Offset(0, 267.5)));
      await t.pumpAndSettle();
      expect(outline.pixels, closeTo(267.5, .1));
      await t.timedDragFrom(t.getCenter(viewport), const Offset(-219, -85),
          const Duration(milliseconds: 400));
      await t.pumpAndSettle();
      expect(host.currentState!.isDrawerOpen, isTrue);
      expect(find.text('Marker 0').hitTestable(), findsOneWidget);
      await t.sendEventToBinding(PointerScrollEvent(
          position: t.getCenter(viewport),
          scrollDelta: const Offset(0, 505.5)));
      await t.pumpAndSettle();
      final bookmarks = t.state<ScrollableState>(viewport).position;
      expect(bookmarks.pixels, closeTo(505.5, .1));
      await t.timedDragFrom(t.getCenter(viewport), const Offset(211, 72),
          const Duration(milliseconds: 400));
      await t.pumpAndSettle();
      expect(host.currentState!.isDrawerOpen, isTrue);
      expect(t.state<ScrollableState>(viewport).position.pixels,
          closeTo(267.5, .1));
      expect(f.pdfEvents, isEmpty);
      expect(f.player.currentState.jumps, isEmpty);
    });

    testWidgets('$format single-group search only builds visible hits',
        (t) async {
      final f = _Fixture();
      final session = PdfTextSearchSession(PdfViewerController());
      addTearDown(session.dispose);
      final search = f.container.read(tocSearchProvider.notifier);
      search.start('river');
      search.addResult(
          SearchResultModel(label: 'Large group', cfi: 'g', subitems: [
        for (var i = 0; i < 500; i++)
          SearchResultSubitemModel(
              cfi: 'hit$i', pre: 'start$i ', match: 'river', post: ' end$i')
      ]));
      search.updateProgress(1);
      await t.pumpWidget(f.host(pdf ? f.pdf(session) : f.tabs));
      await t.pumpAndSettle();
      final hits = find.byWidgetPredicate(
          (w) => w is RichText && w.text.toPlainText().startsWith('start'));
      final mounted = hits.evaluate().length;
      debugPrint('$format single-group search mounted $mounted/500');
      expect(mounted, inInclusiveRange(1, 45));
      final viewport = _scroll.hitTestable();
      final position = t.state<ScrollableState>(viewport).position;
      position.jumpTo(580.75);
      await t.pumpAndSettle();
      await t.tap(find.text('Bookmark'));
      await t.pumpAndSettle();
      await t.tap(find.text('Contents'));
      await t.pumpAndSettle();
      expect(t.state<ScrollableState>(viewport).position.pixels,
          closeTo(580.75, .1));
      for (var i = 0; i < 3; i++) {
        position.jumpTo(position.maxScrollExtent);
        await t.pumpAndSettle();
      }
      expect(
          find.text('start499 river end499', findRichText: true).hitTestable(),
          findsOneWidget);
      expect(f.pdfEvents, isEmpty);
      expect(f.player.currentState.jumps, isEmpty);
    });
  }

  testWidgets('a page update rebuilds only the visible progress marker',
      (t) async {
    final f = _Fixture();
    final reads = <int>{};
    f.container
        .read(bookTocProvider.notifier)
        .setToc(List.generate(_length, (i) => _MeasuredChapter(i, reads)));
    await t.pumpWidget(f.host(f.toc));
    await t.pumpAndSettle();
    reads.clear();
    f.player.currentState.chapterCurrentPage++;
    await t.pumpWidget(f.host(f.toc));
    await t.pumpAndSettle();
    expect(find.text('4 / 18'), findsOneWidget);
    expect(reads, {_target});
    debugPrint('Updated chapter labels: $reads/$_length');
  });

  testWidgets(
      'opening or reopening the outline paints the nested current chapter immediately',
      (tester) async {
    final f = _Fixture();
    await tester.pumpWidget(f.host(const SizedBox()));
    await tester.pumpAndSettle();
    f.container.read(bookTocProvider.notifier).setToc([
      _chapter(-2, children: [_chapter(-1, children: f.chapters)])
    ]);
    for (var pass = 0; pass < 2; pass++) {
      await tester.pumpWidget(f.host(f.toc));
      expect(_current.hitTestable(), findsOneWidget);
      final y = tester.getTopLeft(_current).dy;
      final selected = tester.widget<TocItemWidget>(
          find.ancestor(of: _current, matching: find.byType(TocItemWidget)));
      expect(selected.isSelected, isTrue);
      expect(find.text('3 / 18'), findsOneWidget);
      for (final ms in [8, 16, 32, 8]) {
        await tester.pump(Duration(milliseconds: ms));
        expect(tester.getTopLeft(_current).dy, closeTo(y, .1));
      }
      await tester.drag(_scroll, const Offset(0, -320));
      await tester.pumpAndSettle();
      await tester.pumpWidget(f.host(const SizedBox()));
    }
  });

  testWidgets('PDF opens the current nested destination in the first frame',
      (tester) async {
    final f = _Fixture();
    await tester.pumpWidget(f.host(const SizedBox()));
    await tester.pumpAndSettle();
    final session = PdfTextSearchSession(PdfViewerController());
    addTearDown(session.dispose);
    f.container.read(bookTocProvider.notifier).setToc([
      _chapter(-2, children: [_chapter(-1, children: f.chapters)])
    ]);
    await tester.pumpWidget(f.host(f.pdf(session)));
    expect(_current.hitTestable(), findsOneWidget);
    expect(tester.widget<Text>(_current).style!.fontWeight, FontWeight.bold);
    final y = tester.getTopLeft(_current).dy;
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(_current).dy, closeTo(y, .1));
  });

  for (final reduced in [false, true]) {
    testWidgets(
        'PDF tabs keep position, latest request and search focus, reduced=$reduced',
        (tester) async {
      final f = _Fixture();
      final session = PdfTextSearchSession(PdfViewerController());
      addTearDown(session.dispose);
      var tab = 0, switchToken = 0, focusToken = 0;
      Future<void> publish() => tester.pumpWidget(f.host(MediaQuery(
          data: MediaQueryData(disableAnimations: reduced),
          child: f.pdf(session,
              tab: tab, switchToken: switchToken, focusToken: focusToken))));
      final contents = find.text('Contents');
      final bookmarks = find.text('Bookmark');
      final empty = find.text('No Bookmarks');
      await publish();
      await tester.pumpAndSettle();
      await tester.drag(_scroll, const Offset(0, -315));
      await tester.pumpAndSettle();
      final title = tester.widget<Text>(find
          .byWidgetPredicate(
              (w) => w is Text && (w.data?.startsWith('Chapter ') ?? false))
          .hitTestable()
          .first);
      final row = find.text(title.data!);
      final before = tester.getTopLeft(row).dy;
      await tester.tap(bookmarks);
      await tester.pump();
      if (reduced) expect(empty.hitTestable(), findsOneWidget);
      await tester.pumpAndSettle();
      expect(empty.hitTestable(), findsOneWidget);
      await tester.tap(contents);
      await tester.pump();
      if (reduced) {
        expect(row.hitTestable(), findsOneWidget);
      } else {
        await tester.pump(const Duration(milliseconds: 45));
        final page =
            tester.widget<PageView>(find.byType(PageView)).controller!.page!;
        expect(page, inExclusiveRange(0, 1));
      }
      await tester.tap(bookmarks);
      await tester.pumpAndSettle();
      await publish();
      expect(empty.hitTestable(), findsOneWidget);

      focusToken++;
      await publish();
      if (reduced) expect(row.hitTestable(), findsOneWidget);
      await tester.pumpAndSettle();
      expect(
          tester.widget<SearchBar>(find.byType(SearchBar)).focusNode!.hasFocus,
          isTrue);
      expect(tester.getTopLeft(row).dy, closeTo(before, .1));
      await tester.enterText(find.byType(SearchBar), 'river');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(f.pdfEvents, ['river']);

      tab = 1;
      switchToken++;
      await publish();
      if (reduced) expect(empty.hitTestable(), findsOneWidget);
      await tester.pumpAndSettle();
      expect(empty.hitTestable(), findsOneWidget);
      tab = 0;
      switchToken++;
      await publish();
      if (reduced) expect(row.hitTestable(), findsOneWidget);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(row).dy, closeTo(before, .1));
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(f.pdfEvents, [
        'river',
        f.chapters.singleWhere((c) => c.label == title.data).href,
        'closed'
      ]);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
      'last chapter fills the viewport, short books still start at the top',
      (tester) async {
    final f = _Fixture();
    f.player.currentState.chapterHref = f.chapters.last.href;
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    final last = find.text('Chapter 1999');
    final rows = find.byType(TocItemWidget);
    expect(last.hitTestable(), findsOneWidget);
    _checkCoverage(tester, rows);
    await tester.binding.setSurfaceSize(const Size(380, 790));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpAndSettle();
    _checkCoverage(tester, rows);
    expect(last.hitTestable(), findsOneWidget);
    await tester.drag(_scroll, const Offset(0, 360));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pump();
    expect(last.hitTestable(), findsOneWidget);
    _checkCoverage(tester, rows);
    f.container.read(bookTocProvider.notifier).setToc([
      f.chapters.first,
      f.chapters.last,
    ]);
    await tester.pump();
    expect(last.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(rows.first).dy,
        closeTo(tester.getTopLeft(_scroll).dy, .1));
    expect(tester.state<ScrollableState>(_scroll).position.extentAfter, 0);
  });

  testWidgets(
      'collapsing and reopening an earlier volume keeps its row in place',
      (tester) async {
    final f = _Fixture();
    final volume = _chapter(-1, children: f.chapters.sublist(100, 145));
    f.container.read(bookTocProvider.notifier).setToc([
      ...f.chapters.take(_target - 2),
      volume,
      ...f.chapters.skip(_target - 2),
    ]);
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    await tester.drag(_scroll, const Offset(0, 310));
    await tester.pumpAndSettle();
    final label = find.text(volume.label);
    final y = tester.getTopLeft(label).dy;
    for (final icon in [
      Icons.expand_more,
      Icons.expand_less,
      Icons.expand_more
    ]) {
      await tester.tap(find.byIcon(icon));
      await tester.pump();
      expect(tester.getTopLeft(label).dy, closeTo(y, .1));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(label).dy, closeTo(y, .1));
      expect(find.text('Chapter 100').hitTestable(),
          icon == Icons.expand_more ? findsOneWidget : findsNothing);
    }
    await tester.tap(find.text('Body'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), '1924');
    await tester.pumpAndSettle();
    expect(find.text('Chapter 1924').hitTestable(), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(label).dy, closeTo(y, .1));
    expect(find.text('Chapter 100').hitTestable(), findsOneWidget);
    expect(f.player.currentState.jumps, isEmpty);
  });

  testWidgets(
      'search updates and title filtering keep the body result and draft',
      (tester) async {
    final f = _Fixture();
    final search = f.container.read(tocSearchProvider.notifier)..start('river');
    for (var i = 0; i < 80; i++) {
      search.addResult(
          SearchResultModel(label: 'Result $i', cfi: 'group$i', subitems: [
        SearchResultSubitemModel(
            cfi: 'location$i', pre: 'the ', match: 'river', post: ' $i'),
      ]));
    }
    search.updateProgress(1);
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    await tester.drag(_scroll, const Offset(0, -350));
    await tester.pumpAndSettle();
    final result = find.text('Result 6');
    await tester.tap(result);
    await tester.pumpAndSettle();
    final before = tester.getTopLeft(result).dy;
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    await tester.enterText(find.byType(SearchBar), 'river draft');
    search.updateProgress(.9);
    await tester.pump();
    search.updateProgress(1);
    await tester.pumpAndSettle();
    expect(find.text('river draft'), findsOneWidget);
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    await tester.tap(find.text('Body'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), 'Chapter 59');
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('river draft'), findsOneWidget);
    expect(find.byIcon(Icons.expand_more), findsOneWidget);
    expect(tester.getTopLeft(result).dy, closeTo(before, .1));
    expect(f.container.read(tocSearchProvider).query, 'river');
    expect(f.container.read(tocSearchProvider).scrollOffset, greaterThan(0));
    search.clear();
    await tester.pumpAndSettle();
    expect(_current.hitTestable(), findsOneWidget);
  });

  testWidgets(
      'reference book shows the selected chapter and keeps its flat list',
      (tester) async {
    final f = _Fixture();
    TocItem? selected;
    final guard = ReaderDrawerGuard();
    await tester.pumpWidget(f.host(Builder(
        builder: (context) => TextButton(
            onPressed: () async {
              selected = await chooseReferenceChapter(
                  context,
                  [_chapter(-1, children: f.chapters)],
                  f.chapters[_target].href,
                  guard: guard);
            },
            child: const Text('Open chapters')))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open chapters'));
    await tester.pumpAndSettle();
    expect(guard.blocked, isTrue);
    expect(_current.hitTestable(), findsOneWidget);
    expect(
        tester
            .widget<ListTile>(
                find.ancestor(of: _current, matching: find.byType(ListTile)))
            .selected,
        isTrue);
    await tester.tap(find.text('Chapter 1651'));
    await tester.pump();
    expect(guard.blocked, isTrue);
    await tester.pumpAndSettle();
    expect(guard.blocked, isFalse);
    expect(selected, same(f.chapters[_target + 1]));
    expect(f.player.currentState.jumps, isEmpty);
  });

  testWidgets('a late chapter update leaves manual browsing alone until Locate',
      (tester) async {
    final f = _Fixture();
    f.player.currentState.chapterHref = '';
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    await tester.drag(_scroll, const Offset(0, -343));
    await tester.pumpAndSettle();
    final manual = find.text('Chapter 8');
    final before = tester.getTopLeft(manual).dy;
    f.player.currentState.chapterHref = f.chapters[_target].href;
    f.container.read(bookTocProvider.notifier).setToc([...f.chapters]);
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(manual).dy, closeTo(before, .1));
    expect(_current, findsNothing);
    await tester.tap(find.byIcon(Icons.my_location));
    await tester.pump();
    expect(_current.hitTestable(), findsOneWidget);
    expect(f.player.currentState.jumps, isEmpty);
    await tester.tap(_current);
    await tester.pumpAndSettle();
    expect(f.player.currentState.jumps, [f.chapters[_target].href]);
  });

  testWidgets(
      'narrow outline keeps long chapter names and percentages accessible',
      (tester) async {
    final f = _Fixture();
    f.container.read(bookTocProvider.notifier).setToc([
      _chapter(-3, children: [
        _chapter(-2, children: [_chapter(-1, children: f.chapters)]),
      ]),
    ]);
    await tester.pumpWidget(f.host(MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: SizedBox(width: 224, child: f.toc),
    )));
    await tester.pumpAndSettle();
    expect(_current.hitTestable(), findsOneWidget);
    expect(find.text('82.50%'), findsOneWidget);
    expect(find.text('3 / 18'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a new chapter reply only rebuilds the matching badge',
      (t) async {
    final f = _Fixture();
    final notes = bookNotesControllerProvider(f.book);
    final sub = f.container.listen(notes, (_, __) {});
    addTearDown(sub.close);
    final data = await f.container.read(notes.future);
    final id = TocThought([f.chapters[_target]]).id;
    final comments = data.allNotes.take(2).toList();
    for (final note in comments) {
      note
        ..readerNote = 'Reply'
        ..cfi = 'epubcfi(/6/2!/4/2/1:0[;vnd.anx.toc=$id])';
    }
    final controller = f.container.read(notes.notifier) as _Notes;
    controller.publish(data.copyWith(allNotes: comments.take(1).toList()));
    await t.pumpWidget(f.host(f.toc));
    await t.pumpAndSettle();
    Map<String, TocItemWidget> mounted() => {
          for (final row
              in t.widgetList<TocItemWidget>(find.byType(TocItemWidget)))
            row.tocItem.id: row
        };
    final before = mounted();
    expect(before['$_target']!.thoughtCount, 1);
    controller.publish(data.copyWith(allNotes: comments));
    await t.pumpAndSettle();
    final after = mounted();
    expect(after['$_target']!.thoughtCount, 2);
    expect(before.keys.where((id) => !identical(before[id], after[id])),
        ['$_target']);
  });

  testWidgets('a filtered chapter retains its volume-specific thought count',
      (tester) async {
    final f = _Fixture();
    final volume = _chapter(-1, children: f.chapters);
    f.container.read(bookTocProvider.notifier).setToc([volume]);
    final notes = bookNotesControllerProvider(f.book);
    final sub = f.container.listen(notes, (_, __) {});
    addTearDown(sub.close);
    final data = await f.container.read(notes.future);
    final chapter = f.chapters[_target];
    final id = TocThought([volume, chapter]).id;
    final other = TocThought([_chapter(-2), chapter]).id;
    for (final (i, link) in [id, other, id].indexed) {
      data.allNotes[i]
        ..readerNote = 'Thought $i'
        ..cfi = 'epubcfi(/6/2!/4/2/1:0[;vnd.anx.toc=$link])';
    }
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    final current =
        find.ancestor(of: _current, matching: find.byType(TocItemWidget));
    final badge = find.descendant(of: current, matching: find.byType(Badge));
    expect(badge, findsOneWidget);
    expect(tester.widget<TocItemWidget>(current).thoughtCount, 2);
    await tester.tap(find.text('Body'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), '1650');
    await tester.pumpAndSettle();
    expect(badge, findsOneWidget);
    expect(tester.widget<TocItemWidget>(current).thoughtCount, 2);
    await Prefs().prefs.setBool('showThoughtCounts', false);
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    expect(badge, findsNothing);
    expect(tester.widget<TocItemWidget>(current).thoughtCount, 2);
    expect(f.player.currentState.jumps, isEmpty);
  });

  testWidgets('EPUB and PDF only prepare the nearby chapter titles',
      (tester) async {
    final f = _Fixture();
    final session = PdfTextSearchSession(PdfViewerController());
    addTearDown(session.dispose);
    final reads = <int>{};
    f.container
        .read(bookTocProvider.notifier)
        .setToc(List.generate(_length, (i) => _MeasuredChapter(i, reads)));
    for (final page in [f.toc, f.pdf(session)]) {
      reads.clear();
      await tester.pumpWidget(f.host(page));
      await tester.pumpAndSettle();
      expect(reads, contains(_target));
      expect(reads.length, lessThan(40));
      expect(reads, isNot(contains(0)));
      expect(_current.hitTestable(), findsOneWidget);
    }
  });

  testWidgets('returning from search lays out only the nearby browsed rows',
      (tester) async {
    final f = _Fixture();
    final reads = <int>{};
    f.container
        .read(bookTocProvider.notifier)
        .setToc(List.generate(_length, (i) => _MeasuredChapter(i, reads)));
    await tester.pumpWidget(f.host(f.toc));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Body'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles').last);
    await tester.pumpAndSettle();
    for (final direction in [1, -1]) {
      final position = tester.state<ScrollableState>(_scroll).position;
      position.jumpTo(5000.5 * direction);
      await tester.pumpAndSettle();
      final row = find.byType(TocItemWidget).hitTestable().first;
      final before = tester.widget<TocItemWidget>(row).tocItem;
      final y = tester.getTopLeft(row).dy;
      await tester.enterText(find.byType(SearchBar), '1924');
      await tester.pumpAndSettle();
      reads.clear();
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(tester.widget<TocItemWidget>(row).tocItem, same(before));
      expect(tester.getTopLeft(row).dy, closeTo(y, .1));
      expect(reads.length, lessThan(40));
    }
  });

  // Optional timings measure the test host's wall time around pump() in debug
  // mode. They do not measure display, raster or Android input latency.
  testWidgets(
      'same long-list fling, reversal and touch stop for contents and notes',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final f = _Fixture();
    await tester.pumpWidget(f.host(const SizedBox()));
    await tester.pumpAndSettle();
    for (var pass = 0; pass < (_profile ? 4 : 1); pass++) {
      for (final isToc in [true, false]) {
        final rows = find.byType(isToc ? TocItemWidget : BookNoteTile,
            skipOffstage: false);
        final ticks = <int>[];
        final offsets = <double>[];
        final counts = <int>[];
        final opening = <String>[];
        final timer = Stopwatch()..start();
        await tester.pumpWidget(f.host(isToc ? f.toc : f.notes));
        final openUs = timer.elapsedMicroseconds;
        for (final ms in [0, 8, 16, 8, 32]) {
          if (ms > 0) await tester.pump(Duration(milliseconds: ms));
          if (isToc) {
            opening.add(
                '${_current.hitTestable().evaluate().length}/${rows.evaluate().length}');
          }
        }
        await tester.pumpAndSettle();
        final position = tester.state<ScrollableState>(_scroll).position;
        Future<void> frame(int ms) async {
          timer.reset();
          await tester.pump(Duration(milliseconds: ms));
          ticks.add(timer.elapsedMicroseconds);
          offsets.add(position.pixels);
          counts.add(rows.evaluate().length);
          _checkCoverage(tester, rows);
        }

        const touch = Offset(160, 400);
        await tester.flingFrom(touch, const Offset(0, -300), 4100);
        for (final step in [8, 16, 8, 32, 8, 16, 8, 16, 8, 16, 8, 16]) {
          await frame(step);
        }
        expect(offsets.last, greaterThan(offsets.first));
        for (var i = 1; i < offsets.length; i++) {
          expect(offsets[i], greaterThanOrEqualTo(offsets[i - 1]));
        }
        final reverse = await tester.startGesture(const Offset(160, 180));
        await reverse.moveBy(const Offset(0, 30));
        for (var i = 0; i < 10; i++) {
          await reverse.moveBy(const Offset(0, 24));
          await frame(i.isEven ? 8 : 16);
          expect(offsets.last, lessThan(offsets[offsets.length - 2]));
        }
        await reverse.up();
        expect(offsets.last, lessThan(offsets[11]));
        await tester.flingFrom(touch, const Offset(0, -300), 4100);
        await frame(16);
        await frame(32);
        final stoppedAt = position.pixels;
        await tester.tapAt(touch);
        await frame(8);
        await frame(16);
        await frame(32);
        expect(position.pixels, closeTo(stoppedAt, .1));
        expect(f.player.currentState.jumps, isEmpty);
        if (_profile) {
          debugPrint('toc_sample ${jsonEncode({
                'name': isToc ? 'toc' : 'notes',
                'pass': pass,
                'firstPumpUs': openUs,
                'firstFramesCurrentAndRows': opening,
                'pumpUs': ticks,
                'pixels': offsets,
                'mountedRows': counts,
              })}');
        }
        await tester.pumpWidget(f.host(const SizedBox()));
        await tester.pumpAndSettle();
      }
    }
  });
}
