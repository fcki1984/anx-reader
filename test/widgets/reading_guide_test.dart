import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:anx_reader/widgets/ai/chapter_summary.dart';
import 'dart:io';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/reading_guide.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/book_answer.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/reading_guide.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  late BookPassage before, later;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-guide-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(filePath: 'letters.epub');
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
      'a.xhtml':
          '<html><head><title>Preface</title></head><body><p>The old letter was still sealed.</p></body></html>',
      'b.xhtml':
          '<html><head><title>Conclusion</title></head><body><p>The letter was opened at midnight.</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    final index = BookIndex.instance;
    before = (await index.search(book, 'sealed')).single;
    later = (await index.search(book, 'midnight')).single;
  });
  tearDown(() async {
    await BookIndex.instance.remove(book.id);
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test('saved retellings stay separate from the prompt and survive reindexing',
      () async {
    final old = await ReadingQuestion.remember(AiReadingQuoteContext(
        bookId: book.id,
        cfi: before.locator,
        selectedText: before.text,
        chapterTitle: before.chapter));
    await saveRetelling(book, before, old, 'My private thought');
    await saveRetelling(book, later, null, 'Later note');
    await BookIndex.instance.remove(book.id);
    final material = await loadGuide(book, later.locator, PassageScope.read);
    expect(material.notes.keys.single.id, old.id);
    expect(ReadingQuestion.isResolved(material.notes.keys.single), isFalse);
    expect(
        ReadingQuestion.text(material.notes.keys.single), 'My private thought');
    final request = (
      task: ReadingTask.retell,
      scope: PassageScope.read,
      input: 'midnight',
      question: 'Check midnight',
      passages: material.passages,
      highlight: null
    );
    final matches = await guideSources(book, later.locator, request);
    expect(matches.single.locator, before.locator);
    final prompt =
        bookQuestion(request.question, matches, 'en', task: request.task);
    expect(prompt, contains('retelling'));
    expect(prompt, isNot(contains('My private thought')));
    expect(prompt, isNot(contains('opened at midnight')));
    expect(prompt, isNot(contains('Later note')));
    expect((await loadGuide(book, 'unsupported', PassageScope.read)).notes,
        isEmpty);
  });

  test('page scope stays on this PDF page and read scope excludes it', () {
    final store = PassageStore(':memory:');
    addTearDown(store.close);
    final a = splitPdfText('Page one text', 1).single;
    final b = splitPdfText('Page two text', 2).single;
    store.replace('7:pdf', [a, b]);
    expect(
        store
            .guideContext('7:pdf', b.locator, PassageScope.chapter, [])
            .passages
            .single
            .text,
        b.text);
    expect(
        store
            .guideContext('7:pdf', b.locator, PassageScope.read, [])
            .passages
            .single
            .text,
        a.text);
  });

  test('guide sampling is bounded and retains a preface after front matter',
      () {
    final store = PassageStore(':memory:');
    addTearDown(store.close);
    store.replace('3:long', [
      for (int i = 0; i < 32; i++)
        BookPassage(
            chapter: i == 0
                ? 'Copyright'
                : i == 14
                    ? 'Preface'
                    : 'Part $i',
            chapterId: '$i',
            locator: 'L$i',
            text: 'Excerpt $i')
    ]);
    final openings = store.openings('3:long');
    expect(openings, hasLength(6));
    expect(openings.map((p) => p.chapter), contains('Preface'));
    expect(openings.map((p) => p.chapter), isNot(contains('Copyright')));
  });

  Future<void> wait(WidgetTester t) async {
    for (int i = 0; i < 80; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      if (i >= 3 && find.byType(LinearProgressIndicator).evaluate().isEmpty)
        break;
    }
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label);
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await wait(t);
  }

  test('a highlighted excerpt must match this location with no fallback',
      () async {
    final missing = await loadGuide(book, before.locator, PassageScope.chapter,
        selection: later.text);
    expect(missing.passages, isEmpty);
    final data = await loadGuide(book, before.locator, PassageScope.chapter,
        selection: 'old letter');
    expect(data.passages.single.locator, before.locator);
    expect(data.notes, isEmpty);
    final result = await guideSources(book, before.locator, (
      task: ReadingTask.argument,
      scope: PassageScope.chapter,
      question: 'Midnight?',
      input: 'midnight',
      passages: data.passages,
      highlight: 'old letter'
    ));
    expect(result.single.text, isNot(contains('midnight')));
  });

  testWidgets(
      'close reading offers editable templates, no tools and distinct drafts',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final now = DateTime.now();
    Prefs().userPrompts = [
      for (final enabled in [true, false])
        UserPrompt(
            id: enabled.toString(),
            name: enabled ? 'Find a limit' : 'Disabled action',
            content: 'Which condition matters?',
            enabled: enabled,
            allowTool: true,
            order: 0,
            createdAt: now,
            updatedAt: now)
    ];
    final calls = <GuideRequest>[];
    final selection = AiReadingQuoteContext(
        bookId: book.id, cfi: before.locator, selectedText: 'old letter');
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
                body: SingleChildScrollView(
                    child: ReadingGuidePanel(
                        book: book,
                        locator: before.locator,
                        selection: selection,
                        busy: false,
                        onAsk: calls.add,
                        onReset: () {}))))));
    await wait(t);
    expect(find.text('old letter'), findsOneWidget);
    expect(find.text('Before reading'), findsNothing);
    await tap(t, 'Trace the argument');
    await t.enterText(find.byType(TextField), 'How?');
    await tap(t, 'Insert a template');
    expect(find.text('Disabled action'), findsNothing);
    await tap(t, 'Find a limit');
    await tap(t, 'Explain a concept');
    expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    await tap(t, 'Trace the argument');
    expect(calls, isEmpty);
    final run = find.widgetWithText(FilledButton, 'Trace the argument');
    await t.ensureVisible(run);
    await t.pumpAndSettle();
    await t.tap(run);
    expect(calls.single.input, 'How?\nWhich condition matters?');
    expect(calls.single.task, ReadingTask.argument);
    expect(calls.single.highlight, 'old letter');
    expect(calls.single.passages.single.locator, before.locator);
    await tap(t, 'Retell');
    expect(
        t.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
  });
  testWidgets(
      'a cached chapter summary can be read offline without creating a chat',
      (t) async {
    final memory = BookMemory(dbPathOverride: '${root.path}/archive.db');
    await t.runAsync(() async {
      final key = await BookIndex.instance.ensure(book);
      await memory.write(
          key.split(':').last, summaryKey(before, 'en'), 'A saved summary');
    });
    bool? shown;
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: Builder(
                builder: (ctx) => TextButton(
                    onPressed: () async {
                      shown = await reviewSavedSummary(
                          ctx, book, before.locator,
                          memory: memory);
                    },
                    child: const Text('Summary'))))));
    await t.pumpAndSettle();
    await t.tap(find.text('Summary'));
    for (var i = 0;
        i < 80 && find.text('A saved summary').evaluate().isEmpty;
        i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pumpAndSettle();
    expect(find.text('A saved summary'), findsOneWidget);
    await t.tap(find.text('Cancel'));
    await t.pumpAndSettle();
    expect(shown, isTrue);
    await t.runAsync(memory.close);
  });
  testWidgets('lookup shows only the two local search modes', (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: BookLookup(
                book: book, onOpen: (_) => fail('unexpected jump')))));
    await t.pumpAndSettle();
    expect(find.text('Keyword'), findsOneWidget);
    expect(find.text('Reading guide'), findsNothing);
    expect(find.text('Ask this book'), findsNothing);
    await t.enterText(find.byType(TextField), 'sealed');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await wait(t);
    expect(find.byType(ListTile), findsOneWidget);
    await t.tap(find.byType(ListTile));
    await wait(t);
    await tap(t, 'View chapter');
    expect(find.text('The old letter was still sealed.'), findsOneWidget);
    expect(find.textContaining('opened at midnight'), findsNothing);
    await t.pageBack();
    await wait(t);
    expect(find.text('View chapter'), findsOneWidget);
    Navigator.of(t.element(find.text('View chapter'))).pop();
    await wait(t);
    expect(find.text('sealed'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets(
      'opening a task never asks AI and only explicit submission carries the draft',
      (t) async {
    final calls = <GuideRequest>[];
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: SingleChildScrollView(
              child: ReadingGuidePanel(
                  book: book,
                  locator: later.locator,
                  busy: false,
                  onAsk: calls.add,
                  onReset: () {}))),
    )));
    await wait(t);
    await tap(t, 'Before reading');
    await tap(t, 'Pick up here');
    await tap(t, 'Retell');
    await t.enterText(find.byType(TextField), 'It is an unopened letter.');
    await t.pumpAndSettle();
    expect(calls, isEmpty);
    await tap(t, 'Check my understanding');
    expect(calls.single.task, ReadingTask.retell);
    expect(calls.single.passages.single.locator, before.locator);
    expect(calls.single.scope, PassageScope.read);
    expect(calls.single.question, contains('It is an unopened letter.'));
  });
}
