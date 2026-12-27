import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/search_repository.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/search_result_data.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/page/book_player/image_viewer.dart';
import 'package:anx_reader/page/search/library_results.dart';
import 'package:anx_reader/page/search/search_page.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/search.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/bookshelf/book_folder.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:photo_view/photo_view.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _English extends LocalizationsDelegate<L10n> {
  const _English(this.value);
  final L10n value;
  @override
  bool isSupported(Locale locale) => true;
  @override
  Future<L10n> load(Locale locale) => SynchronousFuture(value);
  @override
  bool shouldReload(_English old) => false;
}

class _Shelf extends BookList {
  final groups = <List<int>>[];
  @override
  Future<List<List<Book>>> build() async => [];
  @override
  Future<void> createBookGroup(List<Book> books, {int? target}) async {
    groups.add([for (final book in books) book.id]);
  }
}

class _Tags extends BookTagEditor {
  @override
  Future<BookTagState> build(int bookId) async =>
      const BookTagState(tags: [], attachedIds: {});
}

class _Queries extends SearchRepository {
  final pending = <String, Completer<SearchResultData>>{};
  @override
  Future<SearchResultData> search(String keyword,
      {LibrarySearchScope scope = LibrarySearchScope.all,
      int? bookId,
      DateTime? from,
      DateTime? to,
      int? limit}) {
    return (pending[keyword] = Completer<SearchResultData>()).future;
  }
}

class _CoverFile implements File {
  _CoverFile(this.path);

  int checks = 0;
  int loads = 0;
  @override
  final String path;
  @override
  bool existsSync() {
    checks++;
    return true;
  }

  final bytes = img.encodePng(img.Image(width: 32, height: 48));
  @override
  Future<int> length() async => bytes.length;
  @override
  Future<Uint8List> readAsBytes() async {
    loads++;
    return bytes;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Files extends IOOverrides {
  _Files(String path) : cover = _CoverFile(path);

  final _CoverFile cover;
  @override
  File createFile(String path) =>
      path == cover.path ? cover : super.createFile(path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late L10n english;
  late _Shelf shelf;
  late _Queries queries;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    english = await L10n.delegate.load(const Locale('en'));
    shelf = _Shelf();
    queries = _Queries();
  });

  Widget app(Widget child, {bool reduced = false}) => ProviderScope(
          overrides: [
            bookListProvider.overrideWith(() => shelf),
            searchRepositoryProvider.overrideWithValue(queries),
            bookDetailTimesProvider(1).overrideWith((_) async => []),
            bookTagEditorProvider(1).overrideWith(_Tags.new),
          ],
          child: MaterialApp(
            locale: const Locale('en'),
            localizationsDelegates: [_English(english)],
            supportedLocales: L10n.supportedLocales,
            builder: (context, body) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
              child: body!,
            ),
            home: Scaffold(body: child),
          ));

  Widget cards() => ListView(children: [
        for (final id in [1, 2, 3])
          BookFolder(layout: BookLayout.list, books: [
            Book.mock().copyWith(
                id: id,
                title: 'Card $id',
                filePath: id == 3 ? 'third.cbz' : 'book-$id.pdf')
          ]),
      ]);

  testWidgets('thumbnail rebuilds share the same load without sync file checks',
      (t) async {
    final book = Book.mock().copyWith(coverPath: 'cover-test.png');
    final files = _Files(book.coverFullPath);
    final original = IOOverrides.current;
    IOOverrides.global = files;
    addTearDown(() => IOOverrides.global = original);
    for (var i = 0; i < 10; i++) {
      await t.pumpWidget(app(BookCover(book: book, width: 90, height: 135)));
    }
    expect(files.cover.loads, 1);
    expect(files.cover.checks, 0);
    expect(t.widget<Image>(find.byType(Image)).image, isA<ResizeImage>());
  });

  testWidgets('drag leaves targets clear and commits only on a valid drop',
      (t) async {
    await t.pumpWidget(app(cards()));
    Future<TestGesture> start() async {
      final gesture =
          await t.startGesture(t.getCenter(find.text('Card 1').last));
      await t.pump(const Duration(milliseconds: 350));
      await t.pump();
      expect(find.byType(BookBottomSheet), findsNothing);
      return gesture;
    }

    final canceled = await start();
    await canceled.cancel();
    await t.pumpAndSettle();
    expect(find.byType(BookBottomSheet), findsNothing);
    for (final target in [2, 3]) {
      final gesture = await start();
      await gesture.moveTo(t.getCenter(find.text('Card $target').last));
      await t.pump();
      if (target != 3) {
        await gesture.cancel();
      } else {
        await gesture.up();
      }
      await t.pumpAndSettle();
      expect(find.byType(BookBottomSheet), findsNothing);
      expect(shelf.groups, isEmpty);
    }
    final gesture = await start();
    await gesture.moveTo(t.getCenter(find.text('Card 2').last));
    await gesture.up();
    await t.pumpAndSettle();
    expect(shelf.groups, [
      [1, 2]
    ]);
  });

  testWidgets('stationary long press opens actions and details match the card',
      (t) async {
    await t.pumpWidget(app(cards()));
    final card = find.byType(BookItem).first;
    final origin = t.getRect(card);
    final tag = t
        .widget<Hero>(find.descendant(of: card, matching: find.byType(Hero)))
        .tag;
    final l = L10n.of(t.element(card));
    await t.longPress(find.text('Card 1').last);
    await t.pumpAndSettle();
    expect(find.byType(BookBottomSheet), findsOneWidget);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pumpAndSettle();
    await t.tap(find.text(l.notesPageDetail));
    await t.pumpAndSettle();
    expect(find.byType(BookDetail), findsOneWidget);
    expect(t.widget<Hero>(find.byType(Hero).first).tag, tag);
    await t.pageBack();
    await t.pumpAndSettle();
    expect(t.getRect(card), origin);
    expect(find.byType(BookBottomSheet), findsNothing);
  });

  testWidgets(
      'moving the cursor does not rebuild results, swipe keeps the query',
      (t) async {
    await t.pumpWidget(app(const SearchPage()));
    await t.pumpAndSettle();
    final chip = find.widgetWithText(ChoiceChip, 'Author');
    final before = t.widget<ChoiceChip>(chip);
    await t.enterText(find.byType(TextField), 'word');
    await t.pump();
    final controller = t.widget<TextField>(find.byType(TextField)).controller!;
    controller.selection = const TextSelection.collapsed(offset: 1);
    await t.pump();
    expect(t.widget<ChoiceChip>(chip), same(before));
    await t.dragFrom(const Offset(710, 300), const Offset(-620, 0));
    await t.pumpAndSettle();
    expect(find.byType(LibraryResults), findsOneWidget);
    expect(controller.text, 'word');
    await t.tap(find.byIcon(Icons.clear));
    await t.pumpAndSettle();
    expect(controller.text, isEmpty);
    await t.dragFrom(const Offset(100, 300), const Offset(620, 0));
    await t.pumpAndSettle();
    expect(chip, findsOneWidget);
    queries.pending['word']?.complete(
        SearchResultData(books: [Book.mock()], noteGroups: const []));
    await t.pumpAndSettle();
    expect(find.byType(BookItem), findsNothing);
    expect(find.text(english.startTypingToSearch), findsOneWidget);
  });

  testWidgets(
      'previous matches remain visible while waiting for the latest search',
      (t) async {
    await t.pumpWidget(app(const SearchPage()));
    await t.pumpAndSettle();
    Future<void> enter(String text) async {
      await t.enterText(find.byType(TextField), text);
      await t.pump(const Duration(milliseconds: 320));
      await t.pump();
    }

    void answer(String text) {
      queries.pending[text]!.complete(SearchResultData(
          books: [Book.mock().copyWith(title: text)], noteGroups: const []));
    }

    await enter('first');
    answer('first');
    await t.pumpAndSettle();
    final result = find.byType(BookItem);
    expect(t.widget<BookItem>(result).book.title, 'first');
    await t.enterText(find.byType(TextField), 'second');
    await t.pump(const Duration(milliseconds: 16));
    expect(result.hitTestable(), findsNothing);
    expect(queries.pending.containsKey('second'), isFalse);
    await t.pump(const Duration(milliseconds: 310));
    await t.pump();
    expect(t.widget<BookItem>(result).book.title, 'first');
    expect(result.hitTestable(), findsNothing);
    await enter('latest');
    answer('latest');
    await t.pumpAndSettle();
    answer('second');
    await t.pumpAndSettle();
    expect(t.widget<BookItem>(result).book.title, 'latest');
    expect(result.hitTestable(), findsOneWidget);

    await enter('failed');
    queries.pending['failed']!.completeError(StateError('offline'));
    await t.pumpAndSettle();
    expect(t.widget<BookItem>(result).book.title, 'latest');
    expect(result.hitTestable(), findsNothing);
    await t.tap(find.text(english.commonRetry));
    await t.pump();
    answer('failed');
    await t.pumpAndSettle();
    expect(t.widget<BookItem>(result).book.title, 'failed');
    expect(result.hitTestable(), findsOneWidget);
  });

  testWidgets('motion can be disabled and restored on the same detail page',
      (t) async {
    final book = Book.mock().copyWith(filePath: 'book.pdf');
    for (final reduced in [false, true, false]) {
      await t.pumpWidget(app(BookDetail(book: book), reduced: reduced));
      await t.pumpAndSettle();
      final detail = find.byType(BookDetail);
      for (final type in [Hero, ImageFiltered]) {
        expect(find.descendant(of: detail, matching: find.byType(type)),
            reduced ? findsNothing : findsOneWidget);
      }
      expect(find.byType(BookCover), findsNWidgets(reduced ? 1 : 2));
    }
  });

  testWidgets('reduced motion keeps tab taps and swipes operational',
      (t) async {
    await t.pumpWidget(app(const SearchPage()));
    await t.pumpAndSettle();
    await t.tap(find.text(english.libraryText));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'word');
    await t.pumpWidget(app(const SearchPage(), reduced: true));
    await t.pump();
    expect(t.widget<TabBar>(find.byType(TabBar)).controller!.animationDuration,
        Duration.zero);
    await t.tap(find.text(english.libraryMetadata));
    await t.pump();
    expect(find.byType(ChoiceChip), findsWidgets);
    expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text, 'word');
    await t.dragFrom(const Offset(710, 300), const Offset(-620, 0));
    await t.pumpAndSettle();
    expect(find.byType(LibraryResults), findsOneWidget);
    await t.pumpWidget(app(const SearchPage()));
    await t.pump();
    expect(t.widget<TabBar>(find.byType(TabBar)).controller!.animationDuration,
        isNot(Duration.zero));
    expect(find.byType(LibraryResults), findsOneWidget);
  });

  testWidgets('preview skips a brief spinner and reports a slow image',
      (t) async {
    final data = img.encodePng(img.Image(width: 4, height: 3));
    final uri = 'data:image/png;base64,${base64Encode(data)}';
    await t.pumpWidget(app(ImageViewer(image: uri, bookName: 'title')));
    final view = t.widget<PhotoView>(find.byType(PhotoView));
    // Keep the real loading UI mounted independently of host decode speed.
    final waiting =
        view.loadingBuilder!(t.element(find.byType(PhotoView)), null);
    await t.pumpWidget(app(waiting));
    await t.pump(const Duration(milliseconds: 175));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await t.pump(const Duration(milliseconds: 60));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    await t.pumpWidget(app(const SizedBox()));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });

  testWidgets('large image keeps its bytes until the next illustration',
      (t) async {
    String data(int width) =>
        'data:image/png;base64,${base64Encode(img.encodePng(img.Image(width: width, height: 3)))}';
    Future<void> show(String uri) async {
      await t.pumpWidget(app(ImageViewer(image: uri, bookName: 'title')));
    }

    PhotoView view() => t.widget<PhotoView>(find.byType(PhotoView));
    await show(data(1));
    final first = view().imageProvider;
    for (var i = 0; i < 50 && find.byType(RawImage).evaluate().isEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(find.byType(RawImage), findsOneWidget);
    await show(data(1));
    expect(view().imageProvider, same(first));
    await show(data(2));
    expect(find.byType(RawImage), findsNothing);
    expect(view().imageProvider, isNot(first));
    expect((view().imageProvider! as MemoryImage).bytes,
        base64Decode(data(2).split(',').last));
    await show('bad');
    expect(find.byType(PhotoView), findsNothing);
    await show(data(1));
    expect(find.byType(PhotoView), findsOneWidget);
  });
}
