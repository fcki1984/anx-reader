import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/models/thought_thread.dart';
import 'dart:io';

import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/inline_companion.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const quote = AiReadingQuoteContext(
  bookId: 1,
  bookTitle: 'Mock Book',
  chapterTitle: 'Chapter A',
  selectedText: 'An idea',
  cfi: 'epubcfi(/6/2!/4/2:5)',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('anx_comments_');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
  });
  tearDownAll(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  Future<BookNote> post(String text, {bool ai = false, String? replyTo}) =>
      bookNoteDao.addThought(
          bookId: 1,
          cfi: quote.cfi!,
          content: quote.selectedText!,
          chapter: 'A',
          text: text,
          ai: ai,
          replyTo: replyTo);
  Future<List<BookNote>> all() =>
      bookNoteDao.selectBookNotesByBookId(1, includeThoughts: true);

  test(
      'nested branches collapse, remove only confirmed descendants and reject late replies',
      () async {
    addTearDown(() async {
      for (final note in await all()) {
        await bookNoteDao.changeThought(note, null);
      }
    });
    final a = await post('a');
    final b = await post('b');
    final c = await post('c', replyTo: a.thoughtId);
    final d = await post('d', replyTo: c.thoughtId);
    final sibling = await post('sibling', replyTo: a.thoughtId);
    final thread = ThoughtThread([a, b, c, d, sibling]);
    expect(thread.visible({}).map((row) => row.post), [a, c, d, sibling, b]);
    expect(thread.visible({c.thoughtId!}).map((row) => row.post),
        [a, c, sibling, b]);
    await expectLater(bookNoteDao.changeThought(c, 'edit', removeReplies: []),
        throwsStateError);
    await bookNoteDao.changeThought(c, 'edit', removeReplies: [d]);
    expect((await all()).map((n) => n.readerNote),
        unorderedEquals(['a', 'b', 'edit', 'sibling']));
    await expectLater(
        bookNoteDao.addThought(
            bookId: 1,
            cfi: c.cfi,
            content: c.content,
            chapter: c.chapter,
            text: 'late',
            ai: true,
            replyTo: c.thoughtId,
            expectedParent: c),
        throwsStateError);
  });
  test('Separate entries preserve legacy highlights, visibility and identity',
      () async {
    final old = await saveInlineReply(quote, 'old');
    final first = await post('private text');
    final second =
        await post('retained answer', ai: true, replyTo: first.thoughtId);
    expect(first.thoughtId, isNotNull);
    expect(second.thoughtId, isNot(first.thoughtId));
    expect((await all()).length, 3);
    final answer = (await all()).singleWhere((n) => n.isAiThought);
    expect(answer.replyTo, first.thoughtId);
    expect((await bookNoteDao.selectBookNotesByBookId(1)).single.id, old.id);
    expect(
        await bookNoteDao.searchBookNotesAdvanced(keyword: 'private'), isEmpty);
    expect(
        (await bookNoteDao.searchBookNotesAdvanced(
                keyword: 'private', includeThoughts: true))
            .single
            .id,
        first.id);
    await applyNotesJsonImport(Book.mock(), [first, second]);
    expect((await all()).length, 3);
    await bookNoteDao.changeThought(first, 'new');
    await expectLater(
        bookNoteDao.changeThought(first, 'stale'), throwsStateError);
    await expectLater(bookNoteDao.changeThought(first, null), throwsStateError);
    await bookNoteDao.changeThought(old, null);
    expect((await bookNoteDao.selectBookNoteById(old.id!)).readerNote, isNull);
    await bookNoteDao.changeThought(second, null);
    expect((await all()).where((n) => n.hasThought).single.readerNote, 'new');
  });

  test('Removing a mark preserves a question and its history independently',
      () async {
    const other = AiReadingQuoteContext(
        bookId: 2, selectedText: 'Other', cfi: 'epubcfi(/6/4!/4/2:5)');
    final old = await saveInlineReply(other, 'What changes?');
    final q = await ReadingQuestion.remember(other);
    await bookNoteDao.removeEpubMark(2, q.id!, q.cfi);
    expect(await bookNoteDao.selectBookNotesByBookId(2), isEmpty);
    final detached = (await ReadingQuestion.list(2)).single;
    expect(detached.isThought, isTrue);
    expect(detached.createTime, old.createTime);
    expect(ReadingQuestion.text(detached), 'What changes?');
    final resolved = await ReadingQuestion.resolve(detached, true);
    expect(ReadingQuestion.isResolved(resolved), isTrue);
    await expectLater(
        bookNoteDao.removeEpubMark(2, q.id!, q.cfi), throwsStateError);
    await bookNoteDao.changeThought(resolved, null);
    expect(await ReadingQuestion.list(2), isEmpty);
  });

  testWidgets(
      'Adjusting while writing keeps the draft and saves the displayed range',
      (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const expanded = 'epubcfi(/6/2!/4/2:12)';
    const paragraph = 'An idea in a longer paragraph.';
    final selection = ReadingSelection(quote, (cfi, action) async {
      expect(cfi, quote.cfi);
      if (action == 'restore') return {'text': 'An idea', 'cfi': quote.cfi};
      expect(action, 'paragraph');
      return {
        'text': paragraph,
        'cfi': expanded,
        'anchors': [expanded]
      };
    });
    final book = Book.mock();
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
                body: ReaderPanel(
                    child: ThoughtSheet(
                        book: book,
                        quote: quote,
                        write: true,
                        selection: selection))))));
    for (int i = 0; i < 10 && find.byType(TextField).evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)));
      await tester.pump(const Duration(milliseconds: 80));
    }
    await tester.enterText(find.byType(TextField), 'Draft for the paragraph');
    for (final name in ['Paragraph', 'undo', 'Paragraph']) {
      final button =
          name == 'undo' ? find.byIcon(Icons.undo_rounded) : find.text(name);
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pump();
      expect(find.text('Draft for the paragraph'), findsOneWidget);
      expect(find.text(name == 'undo' ? quote.selectedText! : paragraph),
          findsOneWidget);
    }
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    final saved = await tester.runAsync(() async {
      for (int i = 0; i < 30; i++) {
        final rows = await bookNoteDao.selectBookNotesByBookId(book.id,
            includeThoughts: true);
        final post = rows
            .where((n) => n.readerNote == 'Draft for the paragraph')
            .firstOrNull;
        if (post != null) return post;
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      return null;
    });
    expect(saved?.cfi, expanded);
    expect(saved?.content, paragraph);
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await bookNoteDao.changeThought(saved!, null);
    });
  });

  testWidgets(
      'A short panel expands, restores a local draft and avoids the keyboard',
      (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
                body: Builder(
                    builder: (context) => TextButton(
                        onPressed: () => showThoughts(
                            context, Book.mock(), quote,
                            allowAI: true),
                        child: const Text('open'))))));
    await tester.pumpWidget(app);
    await tester.pumpAndSettle();
    Future<void> open() async {
      await tester.tap(find.text('open'));
      await tester.pump(const Duration(milliseconds: 320));
      for (int i = 0;
          i < 10 &&
              find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pumpAndSettle();
    }

    await open();
    expect(find.byType(ReaderPanel), findsOneWidget);
    expect(tester.getSize(find.byType(ThoughtSheet)).height, lessThan(390));
    await tester.tap(find.byIcon(Icons.open_in_full));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
        find.byWidgetPredicate(
            (w) => w is SelectableText && w.data == quote.selectedText),
        findsOneWidget);
    await tester.tap(find.byType(CloseButton).last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(ThoughtSheet)).height, greaterThan(650));
    await tester.enterText(find.byType(TextField), 'local draft');
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('local draft')));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    await open();
    expect(find.text('local draft'), findsOneWidget);
    tester.view.physicalSize = const Size(640, 320);
    tester.view.viewInsets = const FakeViewPadding(bottom: 218);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(102));
    expect(find.text('local draft'), findsOneWidget);
    tester.view.physicalSize = const Size(360, 780);
    tester.view.viewInsets = const FakeViewPadding(bottom: 390);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(390));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(FilledButton).last);
    for (int i = 0; i < 12; i++) {
      await tester.pump();
      await tester.runAsync(all);
      if (tester
              .widget<TextField>(find.byType(TextField))
              .controller!
              .text
              .isEmpty &&
          find.text('local draft', findRichText: true).evaluate().isNotEmpty) {
        break;
      }
    }
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
    expect(
        Prefs()
            .prefs
            .getKeys()
            .where((k) => k.startsWith('localThoughtDraft.')),
        isEmpty);
    expect(find.text('local draft', findRichText: true), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
  });
  testWidgets('A short AI answer stays transient until explicitly kept',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    final handwritten = await tester.runAsync(() => post('private diary'));
    var requests = 0;
    BookNote? kept;
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: InlineCompanion(
              book: Book.mock(),
              quote: quote,
              separateReply: true,
              loadNearby: () async => [],
              onExpand: (_) {},
              onClose: () {},
              onNoteSaved: (note) => kept = note,
              generate: (messages) {
                requests++;
                final payload =
                    messages.map((m) => m.contentAsString).join(' ');
                expect(payload, contains(quote.selectedText!));
                expect(payload, isNot(contains('private diary')));
                return Stream.value('Only this answer.');
              })),
    )));
    await tester.pumpAndSettle();
    expect(requests, 0);
    await tester.tap(find.text('Explain'));
    await tester.pumpAndSettle();
    expect(requests, 1);
    expect(kept, isNull);
    expect((await tester.runAsync(all))!.where((n) => n.isAiThought), isEmpty);
    await tester.tap(find.text('Keep in thoughts'));
    for (int i = 0; i < 10 && kept == null; i++) {
      await tester.pump();
      await tester.runAsync(all);
    }
    await tester.pumpAndSettle();
    expect(kept?.isAiThought, isTrue);
    expect(kept?.readerNote, 'Only this answer.');
    final rows = (await tester.runAsync(all))!;
    expect(rows.singleWhere((n) => n.id == handwritten!.id).readerNote,
        'private diary');
    expect(rows.where((n) => n.isAiThought), hasLength(1));
  });
  test('Memory follows confirmed personal text, with local tags, no stale copy',
      () async {
    final book = Book.mock();
    final note = await post('my private interpretation');
    final ai = await post('answer', ai: true);
    expect(ReadingMemory.eligible(book, ai), isFalse);
    await ReadingMemory.save(book, note, 'plot  people plot');
    final memory = ReadingMemory.read(book, note)!;
    expect(memory.tags, ['plot', 'people']);
    expect(ReadingMemory.read(book.copyWith(id: 3), note), isNull);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('plot')));
    expect(
        Prefs()
            .prefs
            .getKeys()
            .where((k) => k.startsWith('localReadingMemory.'))
            .map((k) => Prefs().prefs.getString(k))
            .join(),
        isNot(contains('my private interpretation')));
    expect(await ReadingMemory.material(book, {memory.token}),
        ['my private interpretation']);
    await ReadingMemory.save(book, note, 'plot', paused: true);
    await expectLater(
        ReadingMemory.material(book, {memory.token}), throwsStateError);
    await ReadingMemory.save(book, note, 'plot');
    final active = ReadingMemory.read(book, note)!;
    await bookNoteDao.changeThought(note, 'changed after approval');
    await expectLater(
        ReadingMemory.material(book, {active.token}), throwsStateError);
    final edited = await bookNoteDao.selectBookNoteById(note.id!);
    expect(ReadingMemory.read(book, edited)!.confirmed, isFalse);
    await ReadingMemory.forget(book, edited);
    expect(await ReadingMemory.list(book), isEmpty);
    expect((await bookNoteDao.selectBookNoteById(note.id!)).readerNote,
        'changed after approval');
  });

  testWidgets(
      'Only a checked memory reaches one question, never translation or follow-up',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    final book = Book.mock();
    final note = await tester.runAsync(() => post('my secret reading'));
    final other = await tester.runAsync(() => post('unselected thought'));
    await ReadingMemory.save(book, note!, 'private_tag');
    await ReadingMemory.save(book, other!, 'test');
    final prompts = <String>[];
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: InlineCompanion(
              book: book,
              quote: quote,
              separateReply: true,
              allowMemory: true,
              loadNearby: () async => [],
              onExpand: (_) {},
              onClose: () {},
              generate: (messages) {
                prompts.add(messages.map((m) => m.contentAsString).join(' '));
                return Stream.value('generated ${prompts.length}');
              })),
    )));
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      final target = find.text(text);
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      for (int i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 80));
        await tester.runAsync(all);
      }
      await tester.pumpAndSettle();
    }

    await tap('Attach memories');
    await tap('my secret reading');
    await tap('Confirm');
    expect(prompts, isEmpty);
    await tap('Translate');
    expect(prompts.single, isNot(contains('my secret reading')));
    await tap('Explain');
    expect(prompts[1], contains('my secret reading'));
    expect(prompts[1], isNot(contains('private_tag')));
    expect(prompts[1], isNot(contains('unselected thought')));
    await tap('Explain');
    expect(prompts.last, isNot(contains('my secret reading')));
    expect(prompts.last, isNot(contains('generated 2')));
  });
}
