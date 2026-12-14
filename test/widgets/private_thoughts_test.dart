import 'package:anx_reader/enums/hint_key.dart';
import 'dart:io';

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
                            expand: (_) {}),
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
    tester.view.viewInsets = const FakeViewPadding(bottom: 390);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(390));
    expect(tester.takeException(), isNull);
    await tester.tap(find.byType(FilledButton).last);
    for (int i = 0;
        i < 10 && find.text('local draft').evaluate().isNotEmpty;
        i++) {
      await tester.pump();
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)));
      if (tester
          .widget<TextField>(find.byType(TextField))
          .controller!
          .text
          .isEmpty) {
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
}
