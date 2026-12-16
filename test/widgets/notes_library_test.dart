import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/notes_library.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book a, b;
  late BookNote first, reply;
  final library = NotesLibrary();
  const loc = 'epubcfi(/6/2!/4/2:5)';
  Future<Book> add(String title, String author) async {
    final book = Book.mock().copyWith(
        id: -1,
        title: title,
        author: author,
        filePath: '$title.epub',
        coverPath: '$title.jpg');
    book.id = await bookDao.save(book);
    return book;
  }

  Future<BookNote> post(Book book, String thought,
          {String cfi = loc, BookNote? parent}) =>
      bookNoteDao.addThought(
          bookId: book.id,
          cfi: cfi,
          content: '然而，我现在想谈的却是我自己。',
          chapter: '第一部 · 一',
          text: thought,
          replyTo: parent?.thoughtId,
          ai: parent != null);
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.bookNotesOperations, false);
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('anx-library');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    a = await add('地下室手记', '陀思妥耶夫斯基');
    b = await add('小王子', '圣埃克苏佩里');
    first = await post(a, '我觉得他在试探读者。越说不在乎，越想有人听他解释。');
    await post(a, '他一直在和想象中的听众争辩。');
    await bookNoteDao.save(BookNote(
        bookId: a.id,
        content: '有的时候，一个人偏偏想自己作主。',
        chapter: '第一部 · 八',
        cfi: loc,
        type: 'highlight',
        color: 'FFD700',
        updateTime: DateTime.now()));
    await post(b, '第一次读时我注意的是画。现在才发现，大人连问题都没问。');
    reply = await post(a, '再看这里的自由意志，能说他 100% 自信吗？', parent: first);
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test('one row per book and range, literal reply matches and stable paging',
      () async {
    final rows = await library.page();
    expect(rows, hasLength(3));
    expect(rows.first.post!.id, reply.id);
    expect((await library.page(query: '试探读者')).single.post!.id, first.id);
    expect(rows.first.entries, 3);
    expect((await library.page(query: '%')).single.post!.id, reply.id);
    expect((await library.page(query: '自由意志')).single.entries, 3);
    expect((await library.page(query: '陀思妥耶夫斯基')), hasLength(2));
    expect(
        (await library.page(query: '第一部 · 八')).single.post!.isThought, isFalse);
    expect((await library.page(query: '谈的却是')), hasLength(2));
    expect((await library.page(query: '地下室', byBook: true)).single.marks, 1);
    expect((await library.page(filter: NotesContentFilter.comments)),
        hasLength(2));
    expect((await library.page(filter: NotesContentFilter.annotations)),
        hasLength(1));
    expect((await library.page(byBook: true)).first.thoughts, 1);
    expect((await library.page(byBook: true)).first.entries, 4);
    for (int i = 0; i < 45; i++) {
      await post(b, '另一处想法', cfi: 'loc-$i');
    }
    final page1 = await library.page();
    final page2 = await library.page(offset: 40);
    expect(page1, hasLength(40));
    expect(page2, hasLength(8));
    expect([...page1, ...page2].map((e) => e.post!.id).toSet(), hasLength(48));
    await bookDao.updateBook(b.copyWith(isDeleted: true));
    expect(await library.page(), hasLength(2));
  });

  test('selecting a discussion exports all posts and spares the mark',
      () async {
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final provider = bookNotesControllerProvider(a);
    c.listen(provider, (_, __) {});
    final state = await c.read(provider.future);
    expect(state.visibleNotes, hasLength(2));
    final ctrl = c.read(provider.notifier);
    ctrl.toggleSelection(state.visibleNotes.firstWhere((n) => n.isThought));
    final selection = ctrl.notesForExport(selectedOnly: true);
    expect(selection, hasLength(3));
    expect(selection.every((n) => n.isThought), isTrue);
    await ctrl.deleteNotes(selection);
    expect((await library.page(query: '地下室')).single.post!.type, 'highlight');
  });

  testWidgets('recent, book list, search and persistent book layouts',
      (t) async {
    await t.binding.setSurfaceSize(const Size(390, 820));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> wait([int n = 9]) async {
      for (int i = 0; i < n; i++) {
        await t.pump(const Duration(milliseconds: 90));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
      }
    }

    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('zh', 'CN'),
            home: Scaffold(body: NotesPage()))));
    await wait();
    expect(find.byType(BookNoteTile), findsNWidgets(3));
    void checkReply() {
      expect(find.text('AI 回复'), findsOneWidget);
      final replyText = t.widget<Text>(find.text(reply.readerNote!));
      final quote = t.widgetList<Text>(find.text(reply.content)).first;
      expect(replyText.style!.fontSize, greaterThan(quote.style!.fontSize!));
      expect(quote.maxLines, lessThanOrEqualTo(2));
      expect(t.getTopLeft(find.text(reply.readerNote!)).dy,
          lessThan(t.getTopLeft(find.text(reply.content).first).dy));
    }

    checkReply();
    await t.enterText(find.byType(TextField), '自由意志');
    await wait();
    expect(find.textContaining('自由意志'), findsWidgets);
    expect(find.byType(BookNoteTile), findsOneWidget);
    expect(t.widget<BookNoteTile>(find.byType(BookNoteTile)).note.isAiThought,
        isTrue);
    await t.enterText(find.byType(TextField), '');
    await wait();
    await t.tap(find.text('按书'));
    await wait();
    expect(find.text('1 条想法 · 1 处标注'), findsOneWidget);
    await t.tap(find.text('地下室手记').first);
    await wait();
    expect(find.byType(BookNoteTile), findsNWidgets(2));
    for (final entry in {
      '紧凑': NoteLayout.compact,
      '手记': NoteLayout.journal,
      '卡片': NoteLayout.cards
    }.entries) {
      await t.tap(find.byTooltip('笔记布局'));
      await wait();
      await t.tap(
          find.widgetWithText(CheckedPopupMenuItem<NoteLayout>, entry.key));
      await wait();
      expect(t.widget<BookNoteTile>(find.byType(BookNoteTile).first).layout,
          entry.value);
      expect(Prefs().noteLayout, entry.value);
      checkReply();
    }
    await t.binding.setSurfaceSize(const Size(680, 300));
    await wait();
    await t.tap(find.text('最新'));
    await wait();
    final apply = find.textContaining('查看所有');
    await t.ensureVisible(apply);
    await wait();
    await t.tap(apply);
    await wait();
    expect(apply, findsNothing);
    await t.binding.setSurfaceSize(const Size(320, 640));
    await wait();
    await t.tap(find.text('最新'));
    await wait();
    await t.ensureVisible(apply);
    await t.tap(apply);
    await wait();
    await t.tap(find.text('想法'));
    await wait();
    expect(find.byType(BookNoteTile), findsOneWidget);
    await t.tap(find.byType(BackButton));
    await wait();
    await t.binding.setSurfaceSize(const Size(960, 740));
    await wait();
    expect(find.byType(BookNoteTile), findsWidgets);
    await t.pumpWidget(const SizedBox.shrink());
    await wait();
  });
}
