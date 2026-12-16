import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/thought_discussion.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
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
