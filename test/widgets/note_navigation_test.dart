import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/book_notes_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/webView/epub_webview.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/widgets/book_notes/pdf_region_note_thumbnail.dart';
import 'package:anx_reader/widgets/reading_page/notes_widget.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import 'package:webview_cef/webview_cef.dart' as cef;

class _Wake extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
  @override
  Future<bool> get enabled async => false;
}

Future<void> _waitFor(WidgetTester t, Finder target) async {
  for (int i = 0; i < 100; ++i) {
    await t.pump(const Duration(milliseconds: 35));
    if (target.evaluate().isNotEmpty) return;
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
  }
  fail('Not visible: $target');
}

Future<void> _settleNotes(WidgetTester t) async {
  // A compact viewport can request a further page before its last row is
  // visible. Let the FFI isolate finish before settling progress animations.
  for (int i = 0; i < 100; ++i) {
    await t
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await t.pump(const Duration(milliseconds: 35));
    if (!t.binding.hasScheduledFrame) return;
  }
  fail('Notes are still loading');
}

Future<void> _mockReader(WidgetTester t) async {
  wakelockPlusPlatformInstance = _Wake();
  final manager = cef.WebviewManager();
  var next = 0;
  t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      manager.pluginChannel,
      (call) async => call.method == 'create' ? [++next, next] : null);
  final initialized = manager.initialize();
  await t.pump();
  await t.pump(const Duration(milliseconds: 310));
  await initialized;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  const labels = {
    NoteLayout.cards: '卡片',
    NoteLayout.compact: '紧凑',
    NoteLayout.journal: '手记',
  };
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.bookNotesOperations, false);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('note-navigation-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(id: -1, filePath: 'file/synthetic.epub');
    book.id = await bookDao.save(book);
    await File(book.fileFullPath).create(recursive: true);
    final batch = (await DBHelper().database).batch();
    for (int i = 0; i < 160; i++) {
      final time = DateTime(2026, 8, 24, 10).subtract(Duration(hours: i));
      final content = '原文第 $i 段。';
      batch.insert(
          BookNoteDao.table,
          BookNote(
            bookId: book.id,
            cfi: 'epubcfi(/6/${2 * (i + 1)}!/4/2,/1:0,/1:${content.length})',
            content: content,
            chapter: '第 $i 章',
            type: i.isEven ? 'highlight' : 'underline',
            color: 'FFD700',
            updateTime: time,
            createTime: time,
          ).toMap());
    }
    await batch.commit(noResult: true);
  });
  tearDown(() async {
    await Sync().closeSyncV2StoreForTesting();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> mount(WidgetTester t, Widget page) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: page),
    )));
    await _waitFor(t, find.byType(BookNoteTile));
    await t.pumpAndSettle();
  }

  test(
      'bookmarks and point locations keep page navigation, ranges carry the source',
      () {
    final note = BookNote(
        bookId: book.id,
        chapter: '',
        type: 'highlight',
        content: 'quoted sentence',
        color: 'FFD700',
        cfi: 'epubcfi(/6/8!/4/2,/1:0,/1:15)',
        updateTime: DateTime.now());
    expect(noteSourceText(note), note.content);
    note.type = 'bookmark';
    expect(noteSourceText(note), isNull);
    note.type = 'underline';
    note.cfi = 'epubcfi(/6/8!/4/2/1:34)';
    expect(noteSourceText(note), isNull);
    note.cfi = 'pdf-sel:v1:p=2&s=0&e=15';
    expect(noteSourceText(note), note.content);
    note.content = '';
    expect(noteSourceText(note), isNull);
    note.cfi = 'pdf-rect:v1:p=2&r=0.1000,0.1000,0.7000,0.5000';
    expect(noteSourceText(note), isNotNull);
  });

  testWidgets(
      'the source and the discussion have independent tap targets in each layout',
      (t) async {
    final post = BookNote(
        bookId: book.id,
        chapter: '第十章',
        type: 'thought:v1:reader:post',
        content: '这是原句。',
        readerNote: '第一条想法。',
        color: 'FFD700',
        cfi: 'epubcfi(/6/8!/4/2,/1:0,/1:5)',
        updateTime: DateTime.now());
    final events = <String>[];
    final heights = <NoteLayout, double>{};
    for (final layout in NoteLayout.values) {
      events.clear();
      await mount(
          t,
          SingleChildScrollView(
              child: BookNoteTile(
            note: post,
            layout: layout,
            journalPosts: layout == NoteLayout.journal ? [post] : null,
            onPostTap: (note) => events.add(note.readerNote!),
            onTap: () => events.add(post.readerNote!),
            onSource: () => events.add(post.content),
            onLongPress: () => events.add('select'),
          )));
      heights[layout] = t.getSize(find.byType(BookNoteTile)).height;
      final thought = find.text(post.readerNote!);
      final source = find.text(post.content);
      expect(t.getTopLeft(thought).dy, lessThan(t.getTopLeft(source).dy));
      expect(t.widget<Text>(thought).style!.fontSize,
          greaterThan(t.widget<Text>(source).style!.fontSize!));
      await t.tap(source);
      await t.tap(thought);
      await t.longPress(source);
      await t.pumpAndSettle();
      expect(events, [post.content, post.readerNote, 'select']);
      expect(find.byTooltip('查看原文'), findsOneWidget);
    }
    expect(heights[NoteLayout.compact]!, lessThan(heights[NoteLayout.cards]!));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'recent, per-book and reading lists display and change the layout',
      (t) async {
    for (final page in [
      const NotesPage(),
      BookNotesPage(book: book, numberOfNotes: 160, isMobile: true),
      ReadingNotes(book: book),
    ]) {
      await mount(t, page);
      for (final entry in labels.entries) {
        final layout = entry.key;
        final label = entry.value;
        final menu = find.byTooltip('笔记布局');
        expect(menu, findsOneWidget);
        await t.tap(menu);
        await t.pumpAndSettle();
        await t
            .tap(find.widgetWithText(CheckedPopupMenuItem<NoteLayout>, label));
        await t.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        expect(t.widget<BookNoteTile>(find.byType(BookNoteTile).first).layout,
            layout);
        expect(find.byType(BookNoteTile).evaluate().length, lessThan(24));
      }
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a PDF thumbnail loading above a note never moves it', (t) async {
    const region = PdfRegionAnchor(
        pageNumber: 3, left: .2, top: .3, right: .8, bottom: .5);
    final pdf = book.copyWith(filePath: 'file/synthetic.pdf');
    final cached = await t.runAsync(() =>
        PdfRegionThumbnailService.cacheThumbnailFromImageBytes(
            bookId: pdf.id,
            region: region,
            imageBytes: img.encodePng(img.Image(width: 360, height: 168))));
    expect(cached, isNotNull);
    final following = find.text('Next note');
    final heights = <double>[];
    for (final compact in [false, true]) {
      await t.pumpWidget(MaterialApp(
          home: Scaffold(
              body: SizedBox(
                  width: 335,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PdfRegionNoteThumbnail(
                          book: pdf,
                          region: region,
                          accentColor: Colors.blue,
                          compact: compact),
                      const Text('Next note'),
                    ],
                  )))));
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      final before = t.getTopLeft(following);
      heights.add(before.dy);
      await _waitFor(t, find.byType(Image));
      await t.pump();
      expect(t.getTopLeft(following), before);
      await t.pumpWidget(const SizedBox());
    }
    expect(heights.last, lessThan(heights.first));
  });

  testWidgets(
      'a short filter sheet keeps its height and a long one scrolls before dismissal',
      (t) async {
    await mount(
        t, BookNotesPage(book: book, numberOfNotes: 160, isMobile: true));
    final sheet = find.byType(BottomSheet);
    final content = find.descendant(
        of: sheet, matching: find.byType(SingleChildScrollView));
    final entry = find.byIcon(Icons.sort);
    final first = find.byType(BookNoteTile).first;
    final original = t.getTopLeft(first);
    await t.tap(entry);
    await t.pump();
    await t.pump(const Duration(milliseconds: 32));
    final opening = t.getTopLeft(content).dy;
    await t.pumpAndSettle();
    final builder = t.widget<BottomSheet>(sheet).builder;
    final rect = t.getRect(content);
    expect(opening - rect.top, inInclusiveRange(0, 28));
    expect(rect.bottom, closeTo(844, .1));
    expect(rect.height, lessThan(600));
    await t.tapAt(const Offset(20, 50));
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(t.getTopLeft(first), original);

    // Compare settled geometry to the same body in its previous route.
    final previous = showModalBottomSheet<void>(
        context: t.element(first),
        builder: builder,
        isScrollControlled: true,
        useSafeArea: true);
    await t.pumpAndSettle();
    expect(t.getRect(content), rect);
    debugPrint('Filter height: ${t.getSize(content).height} -> ${rect.height}');
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await previous;

    await t.tap(entry);
    await t.pumpAndSettle();
    t.view.physicalSize = const Size(390, 240);
    await t.pumpAndSettle();
    final scroll = t.state<ScrollableState>(
        find.descendant(of: content, matching: find.byType(Scrollable)));
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    final top = t.getTopLeft(content).dy;
    await t.drag(content, const Offset(0, -85));
    await t.pumpAndSettle();
    expect(scroll.position.pixels, greaterThan(0));
    debugPrint(
        'Filter content offset: ${scroll.position.pixels}, top $top -> ${t.getTopLeft(content).dy}');
    expect(t.getTopLeft(content).dy, closeTo(top, .1));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    t.view.physicalSize = const Size(390, 844);
    await t.pumpAndSettle();
    expect(t.getTopLeft(first), original);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets(
      'a saved reference opened outside the reader checks its source text',
      (t) async {
    await _mockReader(t);
    await mount(t, const NotesPage());
    const location = 'epubcfi(/6/34!/4/2,/1:0,/1:9)';
    const source = '原文第 16 段。';
    final passage = notePassage(book, location, '第十六章', source);
    final original = t.element(find.byType(BookNoteTile).first);
    final closed = previewNotePassage(original, passage);
    await t.pumpAndSettle();
    await t.tap(find.text(L10n.of(original).notesOpenSource));
    await _waitFor(t, find.byType(EpubWebView));
    final reader = t.widget<ReadingPage>(find.byType(ReadingPage));
    expect(reader.resumeAtCfi, isFalse);
    expect(reader.cfi, location);
    expect(reader.targetText, source);
    ReaderRoute.markReady(t.element(find.byType(EpubWebView)));
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await closed;
    await t.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets(
      'a middle note opens the exact passage and returns to the same pixel in every layout',
      (t) async {
    await _mockReader(t);
    for (final perBook in [true, false]) {
      await mount(
          t,
          perBook
              ? BookNotesPage(book: book, numberOfNotes: 160, isMobile: true)
              : const NotesPage());
      for (final layout in NoteLayout.values) {
        Prefs().noteLayout = layout;
        await t.pumpAndSettle();
        final row = find.text('原文第 68 段。');
        // Move beyond the first database page before measuring the return.
        final list = find.bySubtype<ListView>();
        if (!perBook) {
          await t.scrollUntilVisible(find.text('原文第 37 段。'), 330,
              scrollable: find
                  .descendant(of: list, matching: find.byType(Scrollable))
                  .first);
          await _waitFor(t, find.text('原文第 40 段。'));
        }
        await t.scrollUntilVisible(row, 330,
            scrollable: find
                .descendant(
                    of: find.bySubtype<ListView>(),
                    matching: find.byType(Scrollable))
                .first);
        await _settleNotes(t);
        await t.drag(list, const Offset(0, 157));
        await _settleNotes(t);
        expect(row.hitTestable(), findsOneWidget);
        final before = t.getTopLeft(row).dy;
        int rowIndex() => t
            .widget<IndexedSemantics>(find
                .ancestor(of: row, matching: find.byType(IndexedSemantics))
                .first)
            .index;
        final beforeIndex = rowIndex();
        await t.tap(row);
        await _waitFor(t, find.byType(EpubWebView));
        final reader = t.widget<ReadingPage>(find.byType(ReadingPage));
        final query =
            Uri.parse(t.widget<EpubWebView>(find.byType(EpubWebView)).url)
                .queryParameters;
        expect(reader.resumeAtCfi, isFalse);
        expect(reader.cfi, 'epubcfi(/6/138!/4/2,/1:0,/1:9)');
        expect(jsonDecode(query['initialCfi']!), reader.cfi);
        expect(jsonDecode(query['initialTargetText']!), '原文第 68 段。');
        ReaderRoute.markReady(t.element(find.byType(EpubWebView)));
        await t.pumpAndSettle();
        if (!perBook) {
          // A new mark above the visible window must not move this note
          // when the recent list refreshes on the way back.
          await t.runAsync(() async {
            final now = DateTime(2026, 8, 25, 10, layout.index);
            await bookNoteDao.save(BookNote(
              bookId: book.id,
              cfi: 'epubcfi(/6/${1000 + layout.index * 2}!/4/2,/1:0,/1:6)',
              content: '额外的笔记${layout.index}',
              chapter: '新标注',
              type: 'highlight',
              color: 'FFD700',
              updateTime: now,
              createTime: now,
            ));
          });
          await t.pump();
        }
        await t.binding.handlePopRoute();
        if (!perBook) {
          // Wait for the real SQLite read, not only the simulated route clock.
          for (int i = 0; i < 100; ++i) {
            await t.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)));
            await t.pump(const Duration(milliseconds: 40));
            if (row.evaluate().isEmpty) continue;
            expect(t.getTopLeft(row).dy, closeTo(before, .01));
            if (rowIndex() == beforeIndex + 1) break;
          }
        }
        await _settleNotes(t);
        expect(rowIndex(), beforeIndex + (perBook ? 0 : 1));
        final after = t.getTopLeft(row).dy;
        debugPrint(
            '${perBook ? 'book' : 'recent'} ${layout.name}: row $beforeIndex -> ${rowIndex()}, y $before -> $after');
        expect(after, closeTo(before, .01));
        expect(Prefs().noteLayout, layout);
        expect(t.widget<BookNoteTile>(find.byType(BookNoteTile).first).layout,
            layout);
        expect(t.takeException(), isNull);
      }
    }
    await t.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);
}
