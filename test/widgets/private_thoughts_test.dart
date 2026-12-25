import 'package:anx_reader/widgets/context_menu/selection_scope.dart';
import 'package:anx_reader/models/thought_thread.dart';
import 'dart:io';
import 'dart:convert';

import 'package:anx_reader/service/ai/thought_discussion.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/context_window.dart';

import 'package:anx_reader/service/ai/personal_memory.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/reading_memory_dialog.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/widgets/book_notes/thought_undo.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/excerpt_menu.dart';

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
    // Load the deferred Chinese library before entering the fake clock.
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh', 'CN'));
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

  testWidgets('sync report numbers a reply against the entire local discussion',
      (tester) async {
    const anchor = 'test:review';
    Future<BookNote> add(String body, {String? replyTo}) =>
        bookNoteDao.addThought(
            bookId: 1,
            cfi: anchor,
            content: quote.selectedText!,
            chapter: 'A',
            text: body,
            replyTo: replyTo);
    final review = await tester.runAsync(() async {
      await add('Earlier post');
      final parent = await add('Parent');
      final reply = await add('My reply', replyTo: parent.thoughtId);
      final local = await Sync().getLocalDeviceId();
      final versions = ThoughtVersions.initial(
              HlcTimestamp(wallTimeMs: 1000, counter: 0, nodeId: local),
              reply.readerNote)
          .merge(ThoughtVersions.initial(
              const HlcTimestamp(wallTimeMs: 2000, counter: 0, nodeId: 'peer'),
              null));
      return ThoughtConflict(reply, 'My book', versions);
    });
    addTearDown(() async {
      await Sync().closeSyncV2StoreForTesting();
      for (final n in (await all()).where((n) => n.cfi == anchor)) {
        await bookNoteDao.changeThought(n, null);
      }
    });
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('zh', 'CN'),
            home: Scaffold(body: ThoughtReviewList(reviews: [review!])))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('My book'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(quote.selectedText!));
    await tester.pumpAndSettle();
    final t = L10n.of(tester.element(find.byType(ThoughtReviewDialog)));
    final label = '2-1 · ${t.readerSelf}';
    final localChoice = find.text('$label · ${t.thoughtThisDevice}');
    for (var i = 0; i < 20 && localChoice.evaluate().isEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 60));
    }
    expect(localChoice, findsOneWidget);
    expect(find.text(label), findsNWidgets(2));
    expect(find.text('My reply'), findsOneWidget);
    expect(find.text(t.thoughtDeleted), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  test('thought lookup is limited to the requested anchors and their aliases',
      () async {
    final a = await post('original');
    final b = await bookNoteDao.addThought(
        bookId: 1,
        cfi: "alias'1",
        content: 'Other range',
        chapter: 'A',
        text: 'alias');
    addTearDown(() async {
      await bookNoteDao.changeThought(a, null);
      await bookNoteDao.changeThought(b, null);
    });
    Future<Set<int?>> ids(Set<String> locations) async =>
        (await bookNoteDao.selectBookNotesByBookId(1,
                includeThoughts: true, anchors: locations))
            .map((row) => row.id)
            .toSet();
    expect(await ids({}), isEmpty);
    expect(await ids({b.cfi}), {b.id});
    expect(await ids({a.cfi, b.cfi}), containsAll([a.id, b.id]));
  });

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
    final sibling = await post('sibling', replyTo: a.thoughtId);
    final d = await post('d', replyTo: c.thoughtId);
    final thread = ThoughtThread([a, b, c, d, sibling]);
    expect(thread.visible({}).map((row) => row.post), [a, c, sibling, d, b]);
    expect(thread.visible({}).map((row) => row.number),
        ['1', '1-1', '1-2', '1-3', '2']);
    expect(thread.visible({a.thoughtId!}).map((row) => row.post), [a, b]);
    expect(thread.ancestors(d), [a, c, d]);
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
  test(
      'Undoing a nested edit restores its attachment and replies without overwriting later posts',
      () async {
    addTearDown(() async {
      for (final n in await all()) {
        await bookNoteDao.changeThought(n, null);
      }
    });
    final parent = await post('parent');
    const reference = NoteReference(
        bookKey: 'book',
        bookTitle: 'Another book',
        chapter: 'Two',
        cfi: 'second',
        content: 'Another quote');
    final edited = await bookNoteDao.addThought(
        bookId: 1,
        cfi: quote.cfi!,
        content: quote.selectedText!,
        chapter: 'A',
        text: '@AI an idea',
        reference: reference,
        replyTo: parent.thoughtId);
    final sibling = await post('sibling', replyTo: parent.thoughtId);
    final child =
        await post('existing AI reply', ai: true, replyTo: edited.thoughtId);
    await expectLater(
        bookNoteDao.changeThought(child, 'changed AI'), throwsArgumentError);
    final change = await bookNoteDao.changeThought(edited, 'edited',
        clearReference: true, removeReplies: [child]);
    final later = await post('later', replyTo: edited.thoughtId);
    await bookNoteDao.changeThought(sibling, 'new sibling');
    await bookNoteDao.undoThought(change);
    final rows = await all();
    expect(rows, hasLength(5));
    final tree = ThoughtThread(rows);
    final restored = rows.singleWhere((n) => n.id == edited.id);
    expect(restored.readerNote, edited.readerNote);
    expect(restored.referenceJson, edited.referenceJson);
    expect(restored.replyTo, parent.thoughtId);
    expect(tree.branch(restored).map((n) => n.id),
        unorderedEquals([edited.id, later.id, child.id]));
    expect(
        rows.singleWhere((n) => n.id == sibling.id).readerNote, 'new sibling');
    expect(rows.singleWhere((n) => n.isAiThought).readerNote, child.readerNote);
    await expectLater(bookNoteDao.undoThought(change), throwsStateError);
    final changed = await bookNoteDao.changeThought(restored, 'edited again',
        removeReplies: tree.branch(restored).skip(1).toList());
    final latest = await bookNoteDao.selectBookNoteById(restored.id!);
    await bookNoteDao.changeThought(latest, 'newer edit');
    await expectLater(bookNoteDao.undoThought(changed), throwsStateError);
    expect((await all()).map((n) => n.readerNote),
        unorderedEquals(['parent', 'new sibling', 'newer edit']));
  });

  test('Undo on an old annotation restores only its text and reference',
      () async {
    final old = await editSelectionNote(quote, (_) => 'original text');
    final change = await bookNoteDao.changeThought(old, null);
    expect((await bookNoteDao.selectBookNoteById(old.id!)).readerNote, isNull);
    await bookNoteDao.undoThought(change);
    final restored = await bookNoteDao.selectBookNoteById(old.id!);
    expect(restored.readerNote, old.readerNote);
    expect(restored.type, old.type);
    expect(restored.content, old.content);
    await bookNoteDao.deleteBookNoteById(old.id!);
  });

  test(
      'AI sees other floors and replies, keeping the target when context is limited',
      () async {
    addTearDown(() async {
      for (final note in await all()) {
        await bookNoteDao.changeThought(note, null);
      }
    });
    final first = await post('First');
    final second = await post('Second');
    final ai = await post('Context', ai: true, replyTo: first.thoughtId);
    final target = await post('@AI Check this', replyTo: ai.thoughtId);
    final other = await post('detail' * 400, replyTo: second.thoughtId);
    final note = await editSelectionNote(quote, (_) => 'Private note');
    final elsewhere = await bookNoteDao.addThought(
        bookId: 1,
        cfi: 'different-selection',
        content: target.content,
        chapter: target.chapter,
        text: 'Same phrase elsewhere');
    final posts = ThoughtThread.atSelection(
        [other, second, first, ai, target, note, elsewhere], {target.cfi});
    expect(posts, isNot(contains(elsewhere)));
    List<String>? omitted;
    List<dynamic> prompt(int budget) {
      final messages = thoughtDiscussion(
          onOmitted: (numbers) => omitted = numbers,
          title: 'Mock Book',
          target: target,
          posts: posts,
          inputTokens: budget);
      expect(messages.map(AiContextWindow.messageCost).reduce((a, b) => a + b),
          lessThanOrEqualTo(budget));
      expect(jsonDecode(messages.last.contentAsString), {'target': '1-2'});
      return messages
          .take(messages.length - 1)
          .map((m) => jsonDecode(m.contentAsString))
          .toList();
    }

    final latest = thoughtDiscussion(
        title: 'Mock Book',
        target: target,
        posts: [first, second, ai, target],
        inputTokens: 8000);
    final earlier = thoughtDiscussion(
        title: 'Mock Book', target: first, posts: [first], inputTokens: 8000);
    expect(latest.take(earlier.length).map((m) => m.contentAsString),
        earlier.map((m) => m.contentAsString));
    expect(jsonDecode(latest.last.contentAsString)['text'], '@AI Check this');
    expect(jsonDecode(latest.last.contentAsString)['replyTo'], '1-1');
    final full = prompt(8000);
    expect(omitted, isNull);
    expect(full.first,
        {'book': 'Mock Book', 'chapter': 'A', 'selection': 'An idea'});
    expect(full.skip(1).map((r) => r['text']),
        ['First', 'Second', 'Context', '@AI Check this', other.readerNote]);
    expect(full[3]['author'], 'AI');
    expect(full[4]['replyTo'], '1-1');
    expect(prompt(400).skip(1).map((r) => r['text']),
        ['First', 'Second', 'Context', '@AI Check this']);
    expect(omitted, ['2-1']);
    expect(() => prompt(50), throwsA(isA<AiContextTooLong>()));
  });

  test('Only the final answer is saved, with no tool observations or reasoning',
      () {
    expect(
        thoughtAnswer(
            "<think>private</think>Answer<followups>why?</followups>"),
        'Answer');
    expect(
        thoughtAnswer(
            "<reply text='looking'/><tool-step name='lookup' output='secret'/><think-block text='private'/><reply text='done'/>"),
        'done');
    expect(
        thoughtAnswer(
            "<reply text='looking'/><tool-step name='lookup' output='secret'/>"),
        isEmpty);
    expect(thoughtAnswer("<think>unfinished"), isEmpty);
  });

  test('Separate entries preserve legacy highlights, visibility and identity',
      () async {
    final old = await editSelectionNote(quote, (_) => 'old');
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
    final q = await editSelectionNote(other, (_) => '[?] Anx\nWhat changes?');
    await bookNoteDao.removeEpubMark(2, q.id!, q.cfi);
    expect(await bookNoteDao.selectBookNotesByBookId(2), isEmpty);
    final detached =
        (await bookNoteDao.selectBookNotesByBookId(2, includeThoughts: true))
            .single;
    expect(detached.isThought, isTrue);
    expect(detached.createTime, q.createTime);
    expect(ReadingQuestion.text(detached), 'What changes?');
    await expectLater(
        bookNoteDao.removeEpubMark(2, q.id!, q.cfi), throwsStateError);
    await bookNoteDao.changeThought(detached, null);
    expect(await bookNoteDao.selectBookNotesByBookId(2, includeThoughts: true),
        isEmpty);
  });

  testWidgets(
      'Adjusting while writing keeps the draft and saves the displayed range',
      (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const expanded = 'epubcfi(/6/2!/4/2:12)';
    const manual = 'epubcfi(/6/2!/4/2:11)';
    final source = quote.copyWith(cfi: manual);
    const paragraph = 'An idea in a longer paragraph.';
    final selection = ReadingSelection(source, (cfi, action) async {
      expect(cfi, manual);
      if (action == 'restore') return {'text': 'An idea', 'cfi': manual};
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
                        quote: source,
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
      for (int i = 0; i < 20 && button.evaluate().isEmpty; i++) {
        await tester.runAsync(all);
        await tester.pump(const Duration(milliseconds: 50));
      }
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
    for (int i = 0;
        i < 20 && find.text('Passage locked').evaluate().isEmpty;
        i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(SelectionScopeBar), findsNothing);
    expect(find.text('Passage locked'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await bookNoteDao.changeThought(saved!, null);
    });
  });

  testWidgets(
      '216 sending and opening a comment menu keep the input connected and the next draft intact',
      (tester) async {
    tester.view.physicalSize = const Size(390, 840);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
                body: Builder(
                    builder: (ctx) => TextButton(
                        onPressed: () =>
                            showThoughts(ctx, Book.mock(), quote, write: true),
                        child: const Text('Write')))))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Write'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.testTextInput.isVisible, isTrue);
    expect(ModalRoute.of(tester.element(find.byType(ThoughtSheet)))!
        .animation!.isCompleted, isFalse);
    tester.testTextInput.log.clear();
    tester.testTextInput.enterText('Early draft');
    for (final (ms, inset) in [
      (16, 8.0), (8, 24.0), (32, 90.0), (33, 180.0),
      (16, 235.0), (32, 275.0), (52, 296.0), (80, 300.0),
    ]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump(Duration(milliseconds: ms));
      final gap = 840 - inset - tester.getBottomLeft(find.byType(TextField)).dy;
      expect(gap, inInclusiveRange(0, 12), reason: 'IME height $inset');
      expect(tester.testTextInput.isVisible, isTrue);
      expect(find.text('Early draft'), findsOneWidget);
    }
    expect(tester.testTextInput.log.map((e) => e.method),
        isNot(contains('TextInput.clearClient')));
    for (int i = 0; i < 5; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    final sheet = find.byType(ThoughtSheet);
    expect(tester.getTopLeft(sheet).dy, 28);
    await tester.enterText(field, '216 test message');
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pumpAndSettle();
    tester.testTextInput.log.clear();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    tester.testTextInput.enterText('next draft');
    for (int i = 0; i < 8; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 25));
    }
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(field).controller!.text, 'next draft');
    expect(tester.testTextInput.log.map((e) => e.method),
        isNot(contains('TextInput.clearClient')));
    final more = find.byIcon(Icons.more_horiz).hitTestable();
    expect(more, findsWidgets);
    await tester.tap(more.first);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(tester.testTextInput.log.map((e) => e.method),
        isNot(contains('TextInput.hide')));
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(sheet).dy, 28);
    expect(tester.widget<TextField>(field).controller!.text, 'next draft');
    await tester.pumpWidget(const SizedBox.shrink());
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
    expect(tester.testTextInput.isVisible, isFalse);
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
    const draft = '**local draft**';
    await tester.enterText(find.byType(TextField), draft);
    await tester.pump();
    await tester.tap(find.byTooltip('Show Markdown source'));
    await tester.pump();
    expect(find.byTooltip('Show Markdown formatting'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        draft);
    expect((await Prefs().buildPrefsBackupMap()).toString(),
        isNot(contains('local draft')));
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    await open();
    expect(find.text(draft), findsOneWidget);
    tester.view.physicalSize = const Size(640, 320);
    tester.view.viewInsets = const FakeViewPadding(bottom: 218);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(102));
    expect(find.text(draft), findsOneWidget);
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
    expect((await tester.runAsync(all))!.any((n) => n.readerNote == draft),
        isTrue);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
  });
  testWidgets('Scrolling during save cancels the pending jump to a new post',
      (tester) async {
    const anchor = 'test:manual-scroll';
    final passage = quote.copyWith(cfi: anchor);
    final book = Book.mock();
    await tester.runAsync(() async {
      for (int i = 0; i < 16; i++) {
        await bookNoteDao.addThought(
            bookId: book.id, cfi: anchor, content: 'An idea',
            chapter: 'A', text: 'Old thought $i');
      }
    });
    addTearDown(() async {
      for (final n in (await all()).where((n) => n.cfi == anchor)) {
        await bookNoteDao.changeThought(n, null);
      }
    });
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(body: ThoughtSheet(book: book, quote: passage)))));
    for (var i = 0; i < 20 && find.text('Post 1').evaluate().isEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    final list = find.text('Post 3');
    await tester.enterText(find.byType(TextField), 'Read earlier posts');
    await tester.pump();
    await tester.tap(find.byType(FilledButton));
    await tester.drag(list, const Offset(0, -180));
    await tester.pump();
    final before = tester.getTopLeft(list).dy;
    for (var i = 0; i < 15; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.byType(CircularProgressIndicator), findsNothing);
    }
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text, isEmpty);
    expect(list.hitTestable(), findsOneWidget);
    expect(tester.getTopLeft(list).dy, closeTo(before, 1));
    expect((await tester.runAsync(all))!.any((n) =>
        n.cfi == anchor && n.readerNote == 'Read earlier posts'), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'A flat reply stays in its branch, with separate drafts and explicit AI opt-in',
      (tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    const anchor = 'test:discussion';
    final passage = quote.copyWith(cfi: anchor);
    final root = await tester.runAsync(() async {
      final original = await bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: '**My first interpretation**');
      await bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: '**A different reading**',
          replyTo: original.thoughtId,
          ai: true);
      for (int i = 0; i < 7; i++) {
        await bookNoteDao.addThought(
            bookId: 1,
            cfi: anchor,
            content: 'An idea',
            chapter: 'A',
            text: 'Later post $i');
      }
      return original;
    });
    final first = root!.thoughtId!;
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        theme: ThemeData.dark(),
        home: Scaffold(
            body:
                ThoughtSheet(book: Book.mock(), quote: passage, allowAI: true)),
      ),
    ));
    Future<void> waitFor(Finder finder) async {
      for (int i = 0; i < 20 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(all);
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(finder, findsOneWidget);
      await tester.pumpAndSettle();
    }

    await waitFor(find.text('Post 1'));
    expect(find.text('Passage locked'), findsOneWidget);
    expect(find.text('AI reply'), findsOneWidget);
    expect(find.text('My first interpretation', findRichText: true),
        findsOneWidget);
    expect(
        find.text('A different reading', findRichText: true), findsOneWidget);
    expect(find.text('Post 2'), findsOneWidget);
    final branch = find.byKey(ValueKey('thought-branch-$first'));
    await tester.tap(branch);
    await tester.pumpAndSettle();
    expect(find.text('AI reply'), findsNothing);
    await tester.tap(branch);
    await tester.pumpAndSettle();
    final ai = (await tester.runAsync(all))!
        .singleWhere((post) => post.isAiThought && post.cfi == anchor);
    expect(ai.readerNote, '**A different reading**');
    expect(find.byKey(ValueKey('thought-quote-${ai.thoughtId}')), findsNothing);
    expect(find.text('1-1'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Top-level draft');
    await tester.tap(find.byKey(ValueKey('thought-reply-$first')));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(find.byType(TextField)).controller!.text,
        isEmpty);
    await tester.tap(find.text('@AI'));
    await tester.pumpAndSettle();
    expect(
        find.text('Send the passage and its discussion to AI'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Personal reply');
    await tester.pump();
    expect(
        find.text('Send the passage and its discussion to AI'), findsNothing);
    await tester.tap(find.byType(FilledButton));
    await waitFor(find.text('Top-level draft'));
    final saved = (await tester.runAsync(all))!.where((n) => n.cfi == anchor);
    expect(saved.where((post) => post.isAiThought), hasLength(1));
    expect(
        saved
            .singleWhere((post) => post.readerNote == 'Personal reply')
            .replyTo,
        first);
    final newPost =
        saved.singleWhere((post) => post.readerNote == 'Personal reply');
    final visible = find.byKey(ValueKey('thought-post-${newPost.id}'));
    await waitFor(visible);
    final rect = tester.getRect(visible);
    expect(rect.top,
        greaterThan(tester.getBottomLeft(find.byIcon(Icons.open_in_full)).dy));
    expect(rect.bottom, lessThan(tester.getTopLeft(find.byType(TextField)).dy));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      for (final n in saved) {
        await bookNoteDao.changeThought(n, null);
      }
    });
  });

  testWidgets(
      'disabled @AI opens its setting without sending or losing the draft',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    await setAiScenarioEnabled(AiScenario.inline, false);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        thoughtReplyProvider
            .overrideWithValue((ref, book, target, posts, onOmitted) async {
          fail('Disabled scene made a request');
        }),
      ],
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: ThoughtSheet(
                book: Book.mock(),
                quote: quote.copyWith(cfi: 'test:off'),
                allowAI: true)),
      ),
    ));
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 60));
      if (find.byType(ThoughtSheet).evaluate().isNotEmpty &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty) {
        break;
      }
    }
    final l = L10n.of(tester.element(find.byType(ThoughtSheet)));
    expect(find.text(l.thoughtHint), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Draft');
    await tester.tap(find.text('@AI'));
    await tester.pumpAndSettle();
    expect(find.textContaining(l.aiSceneOff), findsOneWidget);
    await tester.tap(find.text(l.aiSceneRoutingTitle));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey(AiScenario.inline)), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Draft'), findsOneWidget);
    expect(isAiScenarioEnabled(AiScenario.inline), isFalse);
  });

  testWidgets(
      'A failed @AI reply retries just the request and identifies omitted floors',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    const anchor = 'test:retry';
    final passage = quote.copyWith(cfi: anchor);
    final calls = <String>[];
    final other = await tester.runAsync(() => bookNoteDao.addThought(
        bookId: 1,
        cfi: anchor,
        content: 'An idea',
        chapter: 'A',
        text: 'Context'));
    await tester.pumpWidget(ProviderScope(
      overrides: [
        thoughtReplyProvider
            .overrideWithValue((ref, book, target, posts, onOmitted) async {
          calls.add(target.thoughtId!);
          expect(posts.map((n) => n.thoughtId),
              unorderedEquals([other!.thoughtId, target.thoughtId]));
          onOmitted(['1']);
          if (calls.length == 1) throw StateError('Error: Network error');
          return '<think>private</think>Answer';
        }),
      ],
      child: MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body:
                ThoughtSheet(book: Book.mock(), quote: passage, allowAI: true)),
      ),
    ));
    Future<void> waitFor(Finder finder) async {
      for (int i = 0; i < 30 && finder.evaluate().isEmpty; i++) {
        await tester.runAsync(all);
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(finder, findsOneWidget);
      await tester.pumpAndSettle();
    }

    await waitFor(find.text('Post 1'));
    final l = L10n.of(tester.element(find.byType(ThoughtSheet)));
    await tester.tap(find.byTooltip(l.thoughtHelp));
    await tester.pumpAndSettle();
    expect(find.textContaining(l.thoughtDraftHelp), findsOneWidget);
    expect(find.textContaining(l.thoughtReplyHelp), findsOneWidget);
    expect(find.textContaining(l.thoughtEvidenceHelp), findsOneWidget);
    await tester.tap(find.text(l.commonOk));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '@AI can you explain?');
    await tester.pump();
    await tester.tap(find.byType(FilledButton));
    await waitFor(find.text(l.thoughtFailedNetwork));
    expect(find.text('${l.thoughtOmitted} · 1'), findsOneWidget);
    await tester.tap(find.text(l.commonRetry));
    await waitFor(find.text('Answer', findRichText: true));
    expect(find.text(l.thoughtFailedNetwork), findsNothing);
    expect(calls, hasLength(2));
    expect(calls.toSet(), hasLength(1));
    final saved = (await tester.runAsync(all))!.where((n) => n.cfi == anchor);
    expect(saved, hasLength(3));
    expect(saved.singleWhere((n) => n.isAiThought).replyTo, calls.first);
    expect(saved.singleWhere((n) => n.isAiThought).readerNote, 'Answer');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      for (final n in saved) {
        await bookNoteDao.changeThought(n, null);
      }
    });
  });
  testWidgets('same-text posts keep separate note actions across locales',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await verifyExcerptMenu(tester, Book.mock());
  });

  for (final skipWarning in [false, true]) {
    testWidgets(
        'Before/after and descendant counts when editing with skipWarning=$skipWarning',
        (tester) async {
      await Prefs().prefs.setBool('skipThoughtReplyWarning', skipWarning);
      final anchor = 'test:compare-$skipWarning';
      final passage = quote.copyWith(cfi: anchor);
      final parent = await tester.runAsync(() async {
        Future<BookNote> add(String text,
                {BookNote? parent, bool ai = false}) =>
            bookNoteDao.addThought(
                bookId: 1,
                cfi: anchor,
                content: 'An idea',
                chapter: 'One',
                text: text,
                ai: ai,
                replyTo: parent?.thoughtId);
        final parent = await add('@AI original');
        final child = await add('AI answer', parent: parent, ai: true);
        await add('follow-up', parent: child);
        return parent;
      });
      var calls = 0;
      await tester.pumpWidget(ProviderScope(
          overrides: [
            thoughtReplyProvider
                .overrideWithValue((_, book, target, posts, onOmitted) async {
              calls++;
              return 'unwanted AI answer';
            }),
          ],
          child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
                body: ThoughtSheet(
                    book: Book.mock(), quote: passage, allowAI: true)),
          )));
      Future<void> waitFor(Finder finder) async {
        for (int i = 0; i < 30 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(all);
          await tester.pump(const Duration(milliseconds: 60));
        }
        expect(finder, findsOneWidget);
        await tester.pumpAndSettle();
      }

      await waitFor(find.text('Post 1'));
      final l = L10n.of(tester.element(find.byType(ThoughtSheet)));
      final count = find.text(l.thoughtDismissReplies(2));
      await tester.tap(find.byIcon(Icons.more_horiz).first);
      await tester.pumpAndSettle();
      expect(count, findsOneWidget);
      await tester.tap(find.text(l.commonEdit));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '@AI revised');
      await tester.pump();
      expect(count, findsOneWidget);
      await tester.tap(find.text(l.thoughtBeforeEdit));
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      void expectComparison() {
        for (final text in [
          l.thoughtBeforeEdit,
          l.thoughtAfterEdit,
          '@AI original',
          '@AI revised'
        ]) {
          expect(find.descendant(of: dialog, matching: find.text(text)),
              findsOneWidget);
        }
      }

      expectComparison();
      await tester.tap(find.text(l.commonOk));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(FilledButton));
      await tester.pumpAndSettle();
      if (!skipWarning) {
        expectComparison();
        expect(find.descendant(of: dialog, matching: count), findsOneWidget);
        await tester.tap(find.text(l.commonSave));
      } else {
        expect(dialog, findsNothing);
      }
      await waitFor(find.descendant(
          of: find.byKey(ValueKey('thought-post-${parent!.id}')),
          matching: find.text('@AI revised', findRichText: true)));
      expect((await tester.runAsync(all))!.where((n) => n.cfi == anchor),
          hasLength(1));
      expect(calls, 0);
      expect(find.textContaining(l.thoughtUndoEdit('1')), findsOneWidget);
      expect(find.textContaining(l.thoughtUndoReplies(2)), findsOneWidget);
      await tester.tap(find.textContaining('Undo ('));
      await waitFor(find.text('AI answer', findRichText: true));
      expect(find.text('follow-up', findRichText: true), findsOneWidget);
      expect(calls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        final saved = (await all()).where((n) => n.cfi == anchor);
        final original = saved.singleWhere((n) => n.id == parent.id);
        expect(original.readerNote, '@AI original');
        final ai = saved.singleWhere((n) => n.isAiThought);
        expect(ai.replyTo, parent.thoughtId);
        expect(saved.singleWhere((n) => n.readerNote == 'follow-up').replyTo,
            ai.thoughtId);
        await bookNoteDao.changeThought(original, null,
            removeReplies: saved.where((n) => n != original).toList());
      });
    });
  }

  testWidgets('Deleting a branch warns first and keeps the unfinished reply',
      (tester) async {
    const anchor = 'test:deleting';
    final passage = quote.copyWith(cfi: anchor);
    final target = await tester.runAsync(() async {
      final original = await bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: 'First post');
      return bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: 'Reply',
          replyTo: original.thoughtId);
    });
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(body: ThoughtSheet(book: Book.mock(), quote: passage)),
    )));
    final replyButton =
        find.byKey(ValueKey('thought-reply-${target!.thoughtId}'));
    for (int i = 0; i < 20 && replyButton.evaluate().isEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    await tester.tap(replyButton);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Unfinished reply');
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.textContaining('remove 1 reply'), findsOneWidget);
    expect(find.text('Do not ask again'), findsOneWidget);
    await tester.tap(find.text('Delete'));
    for (int i = 0; i < 20 && find.text('Post 1').evaluate().isNotEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 60));
    }
    await tester.pumpAndSettle();
    expect(find.text('Post 1'), findsNothing);
    expect(find.text('Unfinished reply'), findsOneWidget);
    expect(find.byTooltip('Cancel'), findsNothing);
    expect(
        (await tester.runAsync(all))!.where((n) => n.cfi == anchor), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'Deleting without a reminder can undo the branch after closing the sheet',
      (tester) async {
    await Prefs().prefs.setBool('skipThoughtReplyWarning', true);
    const anchor = 'test:close-after-delete';
    final passage = quote.copyWith(cfi: anchor);
    final original = await tester.runAsync(() async {
      final original = await bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: 'Root');
      await bookNoteDao.addThought(
          bookId: 1,
          cfi: anchor,
          content: 'An idea',
          chapter: 'A',
          text: 'AI reply',
          ai: true,
          replyTo: original.thoughtId);
      return original;
    });
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: Builder(
              builder: (ctx) => TextButton(
                  onPressed: () => showThoughts(ctx, Book.mock(), passage),
                  child: const Text('Open discussion')))),
    )));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open discussion'));
    await tester.pump(const Duration(milliseconds: 320));
    for (int i = 0; i < 30 && find.text('Post 1').evaluate().isEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    for (int i = 0; i < 30 && find.text('Post 1').evaluate().isNotEmpty; i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.textContaining('Deleted post 1'), findsOneWidget);
    expect(find.textContaining('1 reply removed'), findsOneWidget);
    await tester.tap(find.byType(CloseButton));
    await tester.pumpAndSettle();
    expect(find.byType(ThoughtSheet), findsNothing);
    await tester.tap(find.textContaining('Undo ('));
    for (int i = 0;
        i < 30 && find.textContaining('Undo (').evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    final saved =
        (await tester.runAsync(all))!.where((n) => n.cfi == anchor).toList();
    expect(saved, hasLength(2));
    expect(
        saved.singleWhere((n) => n.isAiThought).replyTo, original!.thoughtId);
    expect(saved.singleWhere((n) => !n.isAiThought).id, original.id);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'Each undo expires at exactly 10 seconds, with a stale edit protected',
      (tester) async {
    final changes = await tester.runAsync(() async {
      final one = await post('one');
      final two = await post('two');
      final three = await post('three');
      final edit = await bookNoteDao.changeThought(three, 'third edit');
      await bookNoteDao.changeThought(
          await bookNoteDao.selectBookNoteById(three.id!), 'other device');
      return [
        await bookNoteDao.changeThought(one, null),
        await bookNoteDao.changeThought(two, null),
        edit
      ];
    });
    await tester.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: const Scaffold()));
    await tester.pumpAndSettle();
    final overlay = Overlay.of(tester.element(find.byType(Scaffold)));
    offerThoughtUndo(overlay, changes![0], '1');
    await tester.pump();
    expect(find.text('Undo (10s)'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    offerThoughtUndo(overlay, changes[1], '2');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 8999));
    expect(find.text('Undo (1s)'), findsOneWidget);
    expect(find.text('Undo (2s)'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('Deleted post 1'), findsNothing);
    expect(find.text('Deleted post 2'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 999));
    await tester.tap(find.text('Undo (1s)'));
    for (int i = 0;
        i < 30 && find.text('Deleted post 2').evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    final rows = (await tester.runAsync(all))!;
    expect(rows.any((n) => n.readerNote == 'one'), isFalse);
    expect(rows.any((n) => n.readerNote == 'two'), isTrue);
    offerThoughtUndo(overlay, changes[2], '3');
    await tester.pump();
    await tester.tap(find.text('Undo (10s)'));
    final l = L10n.of(tester.element(find.byType(Scaffold)));
    for (int i = 0;
        i < 30 && find.text(l.thoughtUndoChanged).evaluate().isEmpty;
        i++) {
      await tester.runAsync(all);
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.text(l.thoughtUndoChanged), findsOneWidget);
    expect(
        (await tester.runAsync(all))!
            .any((n) => n.readerNote == 'other device'),
        isTrue);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text(l.thoughtUndoChanged), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('Memory follows confirmed personal text, with local tags, no stale copy',
      () async {
    final book = Book.mock();
    final note = await post('my private interpretation');
    final ai = await post('answer', ai: true);
    expect(ReadingMemory.eligible(book, ai), isFalse);
    expect(await ReadingMemory.hasEntriesFor(book), isFalse);
    await ReadingMemory.save(book, note, 'plot  people plot');
    expect(await ReadingMemory.hasEntriesFor(book), isTrue);
    expect(await ReadingMemory.hasEntriesFor(book.copyWith(id: 3)), isFalse);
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

  testWidgets('Choosing memories returns only the selected entry, without tags',
      (tester) async {
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    final book = Book.mock();
    final note = await tester.runAsync(() => post('my secret reading'));
    final other = await tester.runAsync(() => post('unselected thought'));
    await ReadingMemory.save(book, note!, 'private_tag');
    await ReadingMemory.save(book, other!, 'test', paused: true);
    final before = Prefs()
        .prefs
        .getKeys()
        .where((key) => key.startsWith('localReadingMemory.'))
        .map((key) => Prefs().prefs.getString(key))
        .toSet();
    Set<String>? selected;
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
          body: Builder(
              builder: (ctx) => TextButton(
                  onPressed: () async {
                    selected = await chooseReadingMemories(ctx, book, {});
                  },
                  child: const Text('Attach memories')))),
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
    expect(find.byType(TextFormField), findsNothing);
    expect(find.byIcon(Icons.edit_outlined), findsNothing);
    expect(find.textContaining('read-only'), findsOneWidget);
    expect(
        tester
            .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, 'unselected thought'))
            .onChanged,
        isNull);
    await tap('my secret reading');
    await tap('Confirm');
    expect(selected, hasLength(1));
    expect(await tester.runAsync(() => ReadingMemory.material(book, selected!)),
        ['my secret reading']);
    expect(PersonalMemory.all(), isEmpty);
    expect(
        Prefs()
            .prefs
            .getKeys()
            .where((key) => key.startsWith('localReadingMemory.'))
            .map((key) => Prefs().prefs.getString(key))
            .toSet(),
        before);
  });
}
