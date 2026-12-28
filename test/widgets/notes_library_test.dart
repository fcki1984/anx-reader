import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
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
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:anx_reader/service/notes/notes_json.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/book_notes_list.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _NotesPicker extends FilePicker {
  _NotesPicker(this.json);
  final String json;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async {
    final bytes = Uint8List.fromList(utf8.encode(json));
    return FilePickerResult([
      PlatformFile(name: 'notes.json', size: bytes.length, bytes: bytes),
    ]);
  }
}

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

  testWidgets(
      'reopening the annotation editor discards cancelled text and focus',
      (t) async {
    await t.runAsync(() => bookNoteDao.save(BookNote(
        bookId: b.id,
        content: 'Editable passage',
        chapter: 'II',
        cfi: 'epubcfi(/6/4!/4/2:5)',
        type: 'highlight',
        color: 'FFD700',
        updateTime: DateTime.now())));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: Scaffold(body: BookNotesList(book: b, reading: false)),
    )));
    for (var i = 0;
        i < 12 && find.text('Editable passage').evaluate().isEmpty;
        i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await t.pump(const Duration(milliseconds: 100));
    }
    for (var i = 0; i < 3; i++) {
      await t.drag(find.text('Editable passage'), const Offset(-460, 0));
      await t.pumpAndSettle();
      await t.tap(find.byIcon(Icons.edit).hitTestable().first);
      await t.pumpAndSettle();
      await t.tap(find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('Editable passage')));
      await t.pumpAndSettle();
      final fields = find.descendant(
          of: find.byType(AlertDialog), matching: find.byType(TextField));
      await t.enterText(fields.first, 'unsaved');
      await t.enterText(fields.last, 'note');
      Navigator.pop(t.element(find.byType(AlertDialog)));
      await t.pumpAndSettle();
      expect(find.text('unsaved'), findsNothing);
      expect(t.takeException(), isNull);
    }
    await t.pumpWidget(const SizedBox());
  });

  test('Web and device posts are both discoverable only with thought access',
      () async {
    await bookNoteDao.save(BookNote(
        bookId: a.id,
        content: 'web selection',
        readerNote: 'from web',
        chapter: 'Part 1',
        cfi: loc,
        type: 'thought:v1:me:from-web',
        color: 'FFD700',
        updateTime: DateTime.now()));
    Future<List<String?>> page(String kind) async => (await bookNoteDao
            .searchNotePage(bookId: a.id, kind: kind, offset: 0, limit: 30))
        .rows
        .map((n) => n.readerNote)
        .toList();
    expect(await page('annotations'), [null]);
    expect(await page('thoughts'),
        unorderedEquals([first.readerNote, '他一直在和想象中的听众争辩。', 'from web']));
    expect(
        await page('discussion'), containsAll(['from web', reply.readerNote]));
    expect(await page('all'), isNot(contains(reply.readerNote)));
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

  test('standalone bookmarks appear in All and Annotations, never Thoughts',
      () async {
    await bookNoteDao.save(BookNote(
        bookId: a.id,
        content: '书签内容',
        chapter: '第一部',
        cfi: 'epubcfi(/6/12)',
        type: 'bookmark',
        color: '0.5',
        updateTime: DateTime.now()));
    for (final filter in NotesContentFilter.values) {
      final results = await library.page(query: '书签内容', filter: filter);
      if (filter == NotesContentFilter.comments) {
        expect(results, isEmpty);
      } else {
        expect(results.single.post!.type, 'bookmark');
      }
    }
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

  test('pending nested reply blocks deletion of the entire selection',
      () async {
    final nested = await post(a, '继续讨论', parent: reply);
    await ThoughtConflicts.put(
        await bookNoteDao.database, nested.id!, a.id, nested.type, '{}');
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final provider = bookNotesControllerProvider(a);
    c.listen(provider, (_, __) {});
    await c.read(provider.future);
    final ctrl = c.read(provider.notifier);
    ctrl.selectAllVisible();
    final selected = c.read(provider).requireValue.selectedNotes;
    expect(selected, hasLength(5));
    expect(selected.where((n) => n.replyTo != null), hasLength(2));
    await expectLater(ctrl.deleteNotes(selected.reversed.toList()),
        throwsA(isA<PendingThoughtReview>()));
    expect(
        await bookNoteDao.selectBookNotesByBookId(a.id, includeThoughts: true),
        hasLength(5));
  });

  testWidgets(
      'empty filtered list keeps conditions, reset and thread deletion counts',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final c = ProviderContainer();
    addTearDown(c.dispose);
    final provider = bookNotesControllerProvider(a);
    await t.runAsync(() {
      c.listen(provider, (_, __) {});
      return c.read(provider.future);
    });
    await t.pumpWidget(UncontrolledProviderScope(
        container: c,
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('zh', 'CN'),
            home: Scaffold(body: BookNotesList(book: a, reading: false)))));
    await t.pumpAndSettle();
    final ctrl = c.read(provider.notifier);
    ctrl.setContentFilter(NotesContentFilter.annotations);
    ctrl.toggleShowBookmarks();
    ctrl.toggleTypeColor('highlight', 'FFD700');
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(BookNotesList)));
    expect(find.text(l.notesNoMatch), findsOneWidget);
    expect(find.byTooltip(l.notesBookmarksHidden), findsOneWidget);
    expect(find.byIcon(Icons.format_underline), findsOneWidget);
    await t.tap(find.text(l.notesPageFilterReset));
    await t.pumpAndSettle();
    expect(find.byType(BookNoteTile), findsNWidgets(2));
    expect(find.byTooltip(l.notesBookmarksHidden), findsNothing);
    await t.longPress(find.text(reply.readerNote!));
    await t.pumpAndSettle();
    await t.tap(find.byTooltip(l.commonDelete));
    await t.pumpAndSettle();
    expect(find.text(l.notesDeleteSelection(3, 1)), findsOneWidget);
    await t.tap(find.text(l.commonCancel));
    await t.pumpAndSettle();
    expect(c.read(provider).requireValue.selectedNotes, hasLength(3));
    expect(c.read(provider).requireValue.allNotes, hasLength(4));
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'JSON picker warns about another edition and reports committed results',
      (t) async {
    final bad = BookNote.fromDb(first.toMap())..cfi = '';
    final incoming = BookNote.fromDb(first.toMap())
      ..type = 'thought:v1:user:new'
      ..readerNote = '新想法';
    final payload =
        buildNotesJsonExport(a.copyWith(md5: 'old'), [first, bad, incoming]);
    FilePicker.platform = _NotesPicker(payload.encodePretty());
    int? changed;
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                      onPressed: () async {
                        changed = await importNotesJsonForBook(
                            context, a.copyWith(md5: 'new'));
                      },
                      child: const Text('JSON'),
                    )))));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.text('JSON')));
    for (final attempt in [0, 1, 2]) {
      await t.tap(find.text('JSON'));
      await t.pumpAndSettle();
      await t.tap(find.text(l.commonConfirm));
      await t.pumpAndSettle();
      expect(find.text(l.notesJsonImportFuzzyWarn), findsOneWidget);
      if (attempt == 0) {
        await t.tap(find.text(l.commonCancel));
        await t.pumpAndSettle();
        expect(changed, isNull);
        continue;
      }
      await t.tap(find.text(l.commonConfirm));
      for (var i = 0; i < 20; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
        await t.pump(const Duration(milliseconds: 100));
        if (find.text(l.commonOk).evaluate().isNotEmpty) break;
      }
      await t.pumpAndSettle();
      final added = attempt == 1 ? 1 : 0;
      expect(find.textContaining(l.notesImportSummary(added, 0, attempt, 1)),
          findsOneWidget);
      expect(find.textContaining(l.notesImportLocatorHint), findsOneWidget);
      await t.tap(find.text(l.commonOk));
      await t.pumpAndSettle();
      expect(changed, added);
    }
  });

  testWidgets('wide notes retain the current view only for the same edition',
      (t) async {
    await t.binding.setSurfaceSize(const Size(1120, 850));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final list = find.byType(BookNotesList);
    Book displayed() => t.widget<BookNotesList>(list).book;
    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 80; i++) {
        await t.pump(const Duration(milliseconds: 50));
        if (ready()) return;
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
      }
      fail('The notes page did not finish loading');
    }

    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('zh', 'CN'),
            home: Scaffold(body: NotesPage()))));
    await waitFor(() => find.byType(BookNoteTile).evaluate().isNotEmpty);
    final l = L10n.of(t.element(find.byType(NotesPage)));
    await t.tap(find.text(l.notesByBook));
    await waitFor(() => list.evaluate().isNotEmpty);
    expect(displayed().id, a.id);
    final c = ProviderScope.containerOf(t.element(list), listen: false);
    BookNotesController controller() =>
        c.read(bookNotesControllerProvider(displayed()).notifier);
    BookNotesState view() =>
        c.read(bookNotesControllerProvider(displayed())).requireValue;
    controller()
      ..setContentFilter(NotesContentFilter.annotations)
      ..toggleShowBookmarks()
      ..toggleTypeColor('highlight', 'FF0000');
    await t.pumpAndSettle();
    final selected = view().visibleNotes.single;
    await t.longPress(find.text(selected.content));
    await t.pumpAndSettle();
    expect(view().selectedNoteIds, {selected.id});

    // An update from another view returns fresh Book instances from SQLite.
    final previous = displayed();
    await t.runAsync(() async {
      await bookDao.updateBook(a.copyWith(title: 'New title'));
      await post(a, 'A new comment');
    });
    await waitFor(() => displayed().title == 'New title');
    expect(displayed(), isNot(same(previous)));
    expect(view().allNotes, hasLength(5));
    expect(view().visibleNotes.single.id, selected.id);
    expect(view().selectedNoteIds, {selected.id});
    expect(view().showBookmarks, isFalse);
    expect(view().enabledTypeColors, isNot(contains('highlight#FF0000')));
    expect(controller().contentFilter, NotesContentFilter.annotations);
    expect(find.byTooltip(l.commonDelete), findsOneWidget);

    await t.runAsync(() async {
      await bookDao.updateBook(a.copyWith(md5: 'replacement'));
      await post(a, 'After replacement');
    });
    await waitFor(() => displayed().md5 == 'replacement');
    expect(view().selectedNoteIds, isEmpty);
    expect(controller().contentFilter, NotesContentFilter.all);
    expect(controller().hasActiveFilters, isFalse);
    controller()
      ..toggleShowBookmarks()
      ..selectAllVisible();
    await t.pumpAndSettle();
    await t.tap(find.text(b.title).first);
    await waitFor(() => displayed().id == b.id);
    expect(view().selectedNoteIds, isEmpty);
    expect(view().showBookmarks, isTrue);
    expect(view().visibleNotes.single.bookId, b.id);
    expect(t.takeException(), isNull);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'wide notes retain the last book until the current filter and book are ready',
      (t) async {
    await t.binding.setSurfaceSize(const Size(960, 820));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> wait() async {
      for (var i = 0; i < 10; i++) {
        await t.pump(const Duration(milliseconds: 60));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
      }
    }

    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('zh', 'CN'),
            home: Scaffold(body: NotesPage()))));
    await wait();
    final t9n = L10n.of(t.element(find.byType(NotesPage)));
    final rows = find.byType(BookNoteTile);
    await t.tap(find.text(t9n.notesByBook));
    await t.pump();
    expect(rows, findsNWidgets(3));
    await wait();
    expect(t.widget<BookNotesList>(find.byType(BookNotesList)).book.id, a.id);
    await t.tap(find.text(b.title).first);
    await t.pump();
    expect(t.widget<BookNotesList>(find.byType(BookNotesList)).book.id, a.id);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(rows.hitTestable(), findsNothing);
    await wait();
    expect(t.widget<BookNotesList>(find.byType(BookNotesList)).book.id, b.id);
    await t.tap(find.text(t9n.notesFilterAnnotations).first);
    await t.pump();
    expect(rows.hitTestable(), findsNothing);
    await wait();
    expect(t.widget<BookNotesList>(find.byType(BookNotesList)).book.id, a.id);
    await t.tap(find.text(t9n.notesRecent));
    await t.pump();
    expect(find.byType(BookNotesList), findsOneWidget);
    await wait();
    expect(rows, findsOneWidget);
    final db = (await t.runAsync(() => bookNoteDao.database))!;
    await t.runAsync(
        () => db.execute('ALTER TABLE tb_notes RENAME TO unavailable_notes'));
    await t.enterText(find.byType(TextField), 'no results');
    await wait();
    expect(find.text(t9n.commonRetry), findsOneWidget);
    expect(rows.hitTestable(), findsNothing);
    expect(find.text(t9n.notesNoMatch), findsNothing);
    await t.runAsync(
        () => db.execute('ALTER TABLE unavailable_notes RENAME TO tb_notes'));
    await t.tap(find.text(t9n.commonRetry));
    await wait();
    expect(find.text(t9n.commonRetry), findsNothing);
    expect(find.text(t9n.notesNoMatch), findsOneWidget);
    await t.pumpWidget(const SizedBox());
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
    expect(find.text('「全部」和「标注」均含独立书签。'), findsOneWidget);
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
    for (final query in ['自', '自由', '自由意志']) {
      await t.enterText(find.byType(TextField), query);
      await t.pump(const Duration(milliseconds: 90));
      expect(find.byType(BookNoteTile), findsNWidgets(3));
      expect(find.byType(BookNoteTile).hitTestable(), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    }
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
      if (entry.value == NoteLayout.journal) {
        expect(find.text(first.readerNote!), findsOneWidget);
        expect(find.text('他一直在和想象中的听众争辩。'), findsOneWidget);
        expect(find.text(reply.content), findsOneWidget);
        expect(t.widget<Text>(find.text(reply.content)).maxLines, isNull);
        expect(t.widget<Text>(find.text(reply.readerNote!)).maxLines, isNull);
        expect(find.text('1-1 · AI 回复'), findsOneWidget);
        expect(t.getTopLeft(find.text(first.readerNote!)).dy,
            lessThan(t.getTopLeft(find.text(reply.readerNote!)).dy));
        expect(t.getTopLeft(find.text(reply.readerNote!)).dy,
            lessThan(t.getTopLeft(find.text('他一直在和想象中的听众争辩。')).dy));
      } else {
        checkReply();
      }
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
