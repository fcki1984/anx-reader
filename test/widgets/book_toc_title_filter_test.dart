import 'package:anx_reader/widgets/reading_page/reader_tabs.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/bookmark.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/widgets/reading_page/widgets/bookmark.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart' show bookTocProvider;
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/widgets/reading_page/widgets/book_toc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _State extends EpubPlayerState {
  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

class _ReaderKey extends GlobalObjectKey<EpubPlayerState> {
  _ReaderKey(this.currentState) : super(currentState);
  @override
  final EpubPlayerState currentState;
}

class _Markers extends Bookmark {
  @override
  Future<List<BookmarkModel>> build(int bookId) async => List.generate(
      70,
      (i) => BookmarkModel(
          bookId: bookId,
          content: 'Marker $i',
          cfi: 'cfi-$i',
          chapter: 'Chapter $i',
          percentage: i / 70,
          updateTime: DateTime(2026)));
}

void main() {
  testWidgets(
      '216 long outline retains expansion and offset during horizontal paging',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final key = _ReaderKey(_State()..book = Book.mock());
    final container = ProviderContainer(overrides: [
      BookmarkProvider(key.currentState.book.id).overrideWith(_Markers.new)
    ]);
    addTearDown(container.dispose);
    final volume = TocItem(
        id: 'v',
        href: 'vol',
        label: 'Volume',
        level: 0,
        startPage: 0,
        startPercentage: 0,
        subitems: List.generate(2000, (i) => _item('$i', 'Title $i')));
    container.read(bookTocProvider.notifier).setToc([volume]);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
                body: DefaultTabController(
                    length: 2,
                    child: TabBarView(children: [
                      BookToc(
                          epubPlayerKey: GlobalKey(),
                          hideAppBarAndBottomBar: (_) {},
                          closeDrawer: () {}),
                      BookmarkWidget(epubPlayerKey: key, onNavigate: () {})
                    ]))))));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pumpAndSettle();
    await tester.drag(find.text('Title 2'), const Offset(0, -325));
    await tester.pumpAndSettle();
    final target = find.byType(TocItemWidget).hitTestable().first;
    final before = tester.widget<TocItemWidget>(target).tocItem;
    final offset = tester.getTopLeft(target).dy;
    expect(before.id, isNot('v'));
    Future<void> switchTab(double delta) async {
      await tester.timedDragFrom(const Offset(400, 300), Offset(delta, 0),
          const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
    }

    await switchTab(-40);
    expect(tester.widget<TocItemWidget>(target).tocItem, same(before));
    await switchTab(-600);
    await tester.drag(find.text('Marker 1'), const Offset(0, -530));
    await tester.pumpAndSettle();
    final marker = find.byType(BookmarkItem).hitTestable().first;
    final firstMarker = tester.widget<BookmarkItem>(marker).bookmark;
    expect(firstMarker.content, isNot('Marker 0'));
    final y = tester.getTopLeft(marker).dy;
    await switchTab(600);
    await switchTab(-600);
    expect(tester.widget<BookmarkItem>(marker).bookmark, same(firstMarker));
    expect(tester.getTopLeft(marker).dy, closeTo(y, .1));
    await switchTab(600);
    expect(tester.widget<TocItemWidget>(target).tocItem, same(before));
    expect(tester.getTopLeft(target).dy, closeTo(offset, .1));
    container
        .read(bookTocProvider.notifier)
        .setToc([_item('new', 'Replacement chapter')]);
    await tester.pumpAndSettle();
    expect(find.text('Replacement chapter'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'flinging the outline or bookmarks then swiping sideways preserves both anchors',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final key = _ReaderKey(_State()..book = Book.mock());
    final container = ProviderContainer(overrides: [
      BookmarkProvider(key.currentState.book.id).overrideWith(_Markers.new)
    ]);
    addTearDown(container.dispose);
    final volume = TocItem(
        id: 'v',
        href: 'vol',
        label: 'Volume',
        level: 0,
        startPage: 0,
        startPercentage: 0,
        subitems: List.generate(2000, (i) => _item('$i', 'Title $i')));
    container.read(bookTocProvider.notifier).setToc([volume]);
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(
                body: ReaderTabs(
                    tabs: const [Tab(text: 'Contents'), Tab(text: 'Bookmarks')],
                    children: [
                      BookToc(
                          epubPlayerKey: GlobalKey(),
                          hideAppBarAndBottomBar: (_) {},
                          closeDrawer: () {}),
                      BookmarkWidget(epubPlayerKey: key, onNavigate: () {})
                    ])))));
    await tester.pumpAndSettle();
    Finder firstVisibleIn<W extends Widget>(Finder viewport) {
      final bounds = tester.getRect(viewport);
      final visible = find.byType(W).evaluate().where((element) {
        final box = element.renderObject as RenderBox;
        final rect = box.localToGlobal(Offset.zero) & box.size;
        return rect.top >= bounds.top - 0.5 && rect.bottom <= bounds.bottom + 0.5;
      }).toList()
        ..sort((a, b) => (a.renderObject as RenderBox)
            .localToGlobal(Offset.zero)
            .dy
            .compareTo((b.renderObject as RenderBox)
                .localToGlobal(Offset.zero)
                .dy));
      expect(visible, isNotEmpty);
      final widget = visible.first.widget as W;
      return find.byWidget(widget);
    }

    await tester.tap(find.byIcon(Icons.expand_more));
    await tester.pumpAndSettle();
    await tester.fling(find.text('Title 2'), const Offset(0, -325), 1800);
    await tester.pump(const Duration(milliseconds: 32));
    final tocViewport = find.byType(ScrollablePositionedList);
    final before =
        tester.widget<TocItemWidget>(firstVisibleIn<TocItemWidget>(tocViewport))
            .tocItem;
    final target = find.byWidgetPredicate(
        (w) => w is TocItemWidget && identical(w.tocItem, before));
    final offset = tester.getTopLeft(target).dy;
    expect(before.id, isNot('v'));
    Future<void> switchTab(double delta) async {
      await tester.timedDragFrom(const Offset(400, 300), Offset(delta, 0),
          const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
    }

    await switchTab(-600);
    await tester.fling(find.text('Marker 1'), const Offset(0, -390), 1600);
    await tester.pump(const Duration(milliseconds: 24));
    final firstMarker = tester
        .widget<BookmarkItem>(
            firstVisibleIn<BookmarkItem>(find.byType(BookmarkWidget)))
        .bookmark;
    final marker = find.byWidgetPredicate(
        (w) => w is BookmarkItem && identical(w.bookmark, firstMarker));
    expect(firstMarker.content, isNot('Marker 0'));
    final y = tester.getTopLeft(marker).dy;
    await switchTab(600);
    await switchTab(-600);
    expect(marker.hitTestable(), findsOneWidget);
    expect(tester.widget<BookmarkItem>(marker).bookmark, same(firstMarker));
    expect(tester.getTopLeft(marker).dy, closeTo(y, .1));
    await switchTab(600);
    expect(target.hitTestable(), findsOneWidget);
    expect(tester.widget<TocItemWidget>(target).tocItem, same(before));
    expect(tester.getTopLeft(target).dy, closeTo(offset, .1));
    await tester.tap(find.text('Bookmarks'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tap(find.text('Contents'));
    await tester.pumpAndSettle();
    expect(target.hitTestable(), findsOneWidget);
    expect(tester.widget<TocItemWidget>(target).tocItem, same(before));
    expect(tester.getTopLeft(target).dy, closeTo(offset, .1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('title filtering leaves body results available after clearing',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.read(tocSearchProvider.notifier).start('river');
    container.read(tocSearchProvider.notifier).addResult(SearchResultModel(
          label: 'Body result chapter',
          cfi: '',
          subitems: [
            SearchResultSubitemModel(
              cfi: 'epubcfi(/6/2!/4/2/1:0)',
              pre: 'the ',
              match: 'river',
              post: ' bends',
            ),
          ],
        ));
    container.read(bookTocProvider.notifier).setToc([
      _item('one', 'Matched chapter title'),
      _item('two', 'Unrelated chapter title'),
    ]);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: BookToc(
            epubPlayerKey: GlobalKey(),
            hideAppBarAndBottomBar: (_) {},
            closeDrawer: () {},
          ),
        ),
      ),
    ));
    container.read(tocSearchProvider.notifier).updateProgress(1.0);
    await tester.pumpAndSettle();
    expect(find.text('Body result chapter'), findsOneWidget);

    await tester.tap(find.text('Body ⌄'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Titles ⌄').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(SearchBar), 'matched');
    await tester.pumpAndSettle();

    expect(find.text('Matched chapter title'), findsOneWidget);
    expect(find.text('Unrelated chapter title'), findsNothing);
    expect(container.read(tocSearchProvider).query, 'river');
    expect(container.read(tocSearchProvider).results, hasLength(1));

    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();
    expect(find.text('Body ⌄'), findsOneWidget);
    expect(find.text('Body result chapter'), findsOneWidget);
    expect(find.textContaining('river'), findsOneWidget);
    expect(container.read(tocSearchProvider).query, 'river');
  });
}

TocItem _item(String id, String label) => TocItem(
      id: id,
      href: '$id.xhtml',
      label: label,
      level: 0,
      startPage: 0,
      startPercentage: 0,
      subitems: const [],
    );
