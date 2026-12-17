import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/ai/thought_discussion.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final mainBook = Book.mock().copyWith(
      id: -1,
      title: '赤壁赋',
      md5: 'a',
      filePath: 'file/first.epub',
      author: '苏轼');
  final other = Book.mock().copyWith(
      id: -1,
      title: '论语',
      md5: 'b',
      filePath: 'file/other.epub',
      author: '孔子弟子');
  const first = '逝者如斯，而未尝往也。';
  const second = '子在川上曰：“逝者如斯夫！不舍昼夜。”';
  const cfi = 'epubcfi(/6/2!/4/2:5)';
  const secondCfi = 'epubcfi(/6/6!/4/2:5)';
  const body = '同样是流水，孔子看见时间不息，苏轼却从变化里看见了恒常。';
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader_source_');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    mainBook.id = await bookDao.save(mainBook);
    other.id = await bookDao.save(other);
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test('edition and locator must match, even if a row ID is reused', () {
    final passage = notePassage(other, secondCfi, '子罕篇', second);
    final copy = NoteReference.fromJson(passage.toJson())!;
    expect(resolveNoteReference(copy, [other.copyWith(id: 99)])?.id, 99);
    expect(
        resolveNoteReference(copy, [other.copyWith(isDeleted: true)]), isNull);
    expect(
        resolveNoteReference(copy, [other.copyWith(md5: 'different')]), isNull);
    expect(resolveNoteReference(copy, [other, other.copyWith(id: 90)]), isNull);
    expect(
        resolveNoteReference(
            notePassage(other, 'invalid', '', second), [other]),
        isNull);
    expect(NoteReference.fromJson('bad JSON'), isNull);
  });

  test('a snapshot must match both PDF pages before showing a highlight',
      () async {
    final annotations = _ChangedPdf();
    addTearDown(annotations.dispose);
    final target = await annotations.resolveLocationForJump(
      'pdf-sel:v1:p=1&s=0&ep=2&e=3',
      expectedContent: 'first old',
    );
    expect(target.status, PdfAnnotationResolveStatus.notFound);
    expect(target.rects, isEmpty);
  });

  testWidgets(
      'EPUB references, including the primary book, use the reference pane',
      (tester) async {
    final opened = <(int, String)>[];
    for (final target in [mainBook, other]) {
      final file = File(target.fileFullPath);
      await tester.runAsync(() => file.create(recursive: true));
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh', 'CN'),
          home: _EpubHost(
              mainBook, notePassage(target, secondCfi, '', second), opened),
        ),
      ));
      await tester.pumpAndSettle();
      await _openReference(tester);
      await tester.pumpAndSettle();
      expect(opened.last, (target.id, secondCfi));
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(file.delete);
    }
    expect(opened, [(mainBook.id, secondCfi), (other.id, secondCfi)]);
  });

  testWidgets(
      'PDF references return to the quote without replacing the EPUB session',
      (tester) async {
    final pdf = other.copyWith(id: -1, md5: 'pdf', filePath: 'file/source.pdf');
    await tester.runAsync(() async {
      pdf.id = await bookDao.save(pdf);
      await File(pdf.fileFullPath).create(recursive: true);
    });
    final engine = PdfrxEntryFunctions.instance;
    final cache = Pdfrx.cacheDirectoryPath;
    final delayed = _DelayedPdf();
    Pdfrx.cacheDirectoryPath = root.path;
    PdfrxEntryFunctions.instance = delayed;
    addTearDown(() {
      PdfrxEntryFunctions.instance = engine;
      Pdfrx.cacheDirectoryPath = cache;
    });
    final passage = notePassage(pdf, 'pdf-sel:v1:p=3&s=1&e=9', '', second);
    final opened = <(int, String)>[];
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        home: _EpubHost(mainBook, passage, opened),
      ),
    ));
    await tester.pumpAndSettle();
    final scope =
        ProviderScope.containerOf(tester.element(find.byType(_EpubHost)));
    scope
        .read(currentReadingProvider.notifier)
        .start(CurrentReadingState(book: mainBook, cfi: cfi));
    final reading = scope.read(currentReadingProvider);
    scope.read(tocSearchProvider.notifier).start('流水');
    final bridge = ChapterContentHandlers(
      fetchCurrentChapter: ({int? maxCharacters}) async => first,
      fetchChapterByHref: (_, {int? maxCharacters}) async => second,
    );
    scope.read(chapterContentBridgeProvider.notifier).state = bridge;
    await scope.read(aiChatProvider.future);
    final chat = scope.read(aiChatProvider.notifier);
    await chat.sendMessage('是同一个意思吗？');
    final revision = chat.revision;
    void checkReading() {
      expect(scope.read(currentReadingProvider), same(reading));
      expect(scope.read(tocSearchProvider).query, '流水');
      expect(scope.read(chapterContentBridgeProvider), same(bridge));
      expect(chat.revision, revision);
      expect(scope.read(aiChatProvider).requireValue.single.contentAsString,
          '是同一个意思吗？');
      expect(opened, isEmpty);
    }

    await _openReference(tester);
    await tester.pump(const Duration(milliseconds: 450));
    expect(
        tester.widget<PdfViewer>(find.byType(PdfViewer)).initialPageNumber, 3);
    checkReading();
    await tester.tap(find.descendant(
        of: find.byType(AppBar), matching: find.byType(CloseButton)));
    await tester.pumpAndSettle();
    delayed.ready.complete();
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(PdfViewer), findsNothing);
    checkReading();
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.byType(NoteReferenceTile), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'quote a different chapter or book, reopen a draft and keep a snapshot after deletion',
      (tester) async {
    tester.view.physicalSize = const Size(412, 795);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final mark = await tester.runAsync(() async {
      final source = BookNote(
          bookId: other.id,
          cfi: secondCfi,
          chapter: '子罕篇',
          content: second,
          readerNote: 'Private handwriting',
          type: 'highlight',
          color: 'ff0099',
          updateTime: DateTime.now());
      source.id = await bookNoteDao.save(source);
      await bookNoteDao.addThought(
          bookId: mainBook.id,
          cfi: secondCfi,
          chapter: '后赤壁赋',
          content: '山高月小，水落石出。',
          text: 'Private discussion');
      return source;
    });
    final quote = AiReadingQuoteContext(
        bookId: mainBook.id,
        bookTitle: mainBook.title,
        chapterTitle: '前赤壁赋',
        cfi: cfi,
        selectedText: first);
    final app = ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: ThoughtSheet(book: mainBook, quote: quote)),
    ));
    Future<void> settle() async {
      await tester.pump(const Duration(milliseconds: 330));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(() async {
          await bookNoteDao.selectBookNotesByBookId(mainBook.id);
          await Future<void>.delayed(const Duration(milliseconds: 15));
        });
        await tester.pump(const Duration(milliseconds: 50));
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(app);
    await settle();
    final ctx = tester.element(find.byType(ThoughtSheet));
    final l = L10n.of(ctx);
    stageNoteReference(
        ctx,
        mainBook,
        AiReadingQuoteContext(
            bookId: mainBook.id,
            selectedText: '举酒属客，诵明月之诗。',
            cfi: 'epubcfi(/6/4!/4/1:2)'));
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.byTooltip(l.noteReferenceAdd));
    await settle();
    expect(find.text('山高月小，水落石出。'), findsOneWidget);
    expect(find.text('举酒属客，诵明月之诗。'), findsOneWidget);
    expect(find.textContaining('Private'), findsNothing);
    await tester.tap(find.text(second));
    await settle();
    await tester.enterText(find.byType(TextField), body);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(app);
    await settle();
    expect(find.text(second), findsOneWidget);
    expect(find.text(body), findsOneWidget);
    await tester.tap(find.byType(FilledButton));
    await settle();
    final saved = (await tester.runAsync(() async {
      await bookNoteDao.deleteBookNoteById(mark!.id!);
      return (await bookNoteDao.selectBookNotesByBookId(mainBook.id,
              includeThoughts: true))
          .singleWhere((n) => n.cfi == cfi);
    }))!;
    expect(saved.reference?.content, second);
    expect(saved.content, first);
    expect(saved.readerNote, body);
    expect(
        thoughtDiscussion(
                title: mainBook.title,
                target: saved,
                posts: [saved],
                inputTokens: 4000)
            .map((m) => m.contentAsString)
            .join(),
        isNot(contains(second)));
    await settle();
    await tester.tap(find.text(second));
    await settle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text(l.notesOpenSource));
    await settle();
    expect(find.text(l.noteReferenceUnavailable), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await bookNoteDao.changeThought(saved, body, clearReference: true);
      await expectLater(
          bookNoteDao.changeThought(saved, null), throwsStateError);
      expect(
          (await bookNoteDao.selectBookNoteById(saved.id!)).reference, isNull);
    });
  });
}

// Exercise the actual dialog and reader key without starting a platform WebView.
class _EpubHost extends ReadingPage {
  _EpubHost(Book book, this.passage, this.opened)
      : super(key: readingPageKey, book: book, initialThemes: const []);
  final NoteReference passage;
  final List<(int, String)> opened;

  @override
  ConsumerState<ReadingPage> createState() => _EpubHostState();
}

class _EpubHostState extends ConsumerState<ReadingPage>
    implements ReadingPageState {
  @override
  void openNoteReference(Book book, String cfi) =>
      (widget as _EpubHost).opened.add((book.id, cfi));

  @override
  Widget build(BuildContext context) => Scaffold(
        body: NoteReferenceTile((widget as _EpubHost).passage),
      );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ChangedPdf extends PdfAnnotationManager {
  @override
  Future<PdfPageText> loadPageStructuredText(int pageNumber) async =>
      PdfPageText(
        pageNumber: pageNumber,
        fullText: pageNumber == 1 ? 'first' : 'new',
        charRects: const [],
        fragments: const [],
      );
}

class _DelayedPdf extends Fake implements PdfrxEntryFunctions {
  final ready = Completer<void>();
  @override
  Future<void> init() => ready.future;
}

Future<void> _openReference(WidgetTester tester) async {
  final l = L10n.of(tester.element(find.byType(NoteReferenceTile)));
  await tester.tap(find.byType(NoteReferenceTile));
  await tester.pumpAndSettle();
  await tester.tap(find.text(l.notesOpenSource));
  for (var i = 0; i < 50; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 50));
    if (find.byType(PdfViewer).evaluate().isNotEmpty ||
        find.byType(AlertDialog).evaluate().isEmpty) {
      return;
    }
  }
  fail('Reference did not open');
}
