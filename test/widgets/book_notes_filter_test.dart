import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late ProviderContainer container;
  final book = Book.mock();

  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    root = await Directory.systemTemp.createTemp('anx_notes_filter_');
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
    container = ProviderContainer();
  });
  tearDown(() => container.dispose());

  Future<BookNote> addMark(Book book, String label,
      {String type = 'highlight', String color = '66CCFF'}) async {
    final note = BookNote(
      bookId: book.id,
      content: label,
      cfi: 'pdf-page:$label',
      chapter: 'Chapter A',
      type: type,
      color: color,
      updateTime: DateTime.now(),
    );
    note.id = await bookNoteDao.save(note);
    return note;
  }

  test('reader invalidation keeps the view and only still visible selections',
      () async {
    final pdf = book.copyWith(id: 12, filePath: 'selected.pdf');
    final shown = await addMark(pdf, 'kept');
    final deleted = await addMark(pdf, 'deleted');
    final recolored = await addMark(pdf, 'recolored');
    await addMark(pdf, 'bookmark', type: 'bookmark');
    await addMark(pdf, 'hidden', color: 'FFD700');
    await bookNoteDao.addThought(
        bookId: pdf.id,
        cfi: shown.cfi,
        content: shown.content,
        chapter: shown.chapter,
        text: 'Not an annotation');

    final provider = bookNotesControllerProvider(pdf);
    final sub = container.listen(provider, (_, __) {});
    await container.read(provider.future);
    final controller = container.read(provider.notifier)
      ..setContentFilter(NotesContentFilter.annotations)
      ..toggleShowBookmarks()
      ..toggleTypeColor('highlight', 'FFD700')
      ..toggleViewSort(NotesSortField.cfi)
      ..selectAllVisible();
    final before = container.read(provider).requireValue;
    expect(before.selectedNoteIds, {shown.id, deleted.id, recolored.id});

    // Match the native PDF selection overlay after annotation changes.
    await bookNoteDao.deleteBookNoteById(deleted.id!);
    await bookNoteDao.updateBookNoteById(recolored..color = 'FFD700');
    final added = await addMark(pdf, 'new');
    container.invalidate(provider);
    final changed = await container.read(provider.future);
    expect(changed.showBookmarks, isFalse);
    expect(changed.enabledTypeColors, before.enabledTypeColors);
    expect(changed.viewSortMode, before.viewSortMode);
    expect(controller.contentFilter, NotesContentFilter.annotations);
    expect(changed.visibleNotes.map((n) => n.id),
        unorderedEquals([shown.id, added.id]));
    expect(changed.selectedNoteIds, {shown.id});
    expect(changed.selectedNotes.single.content, 'kept');

    // A family-wide refresh can follow a conflict review in a different book
    // while a new copy of this book is still loading in the by-book pane.
    final updated =
        bookNotesControllerProvider(pdf.copyWith(title: 'New title'));
    container.listen(updated, (_, __) {});
    container.read(updated.notifier).continueViewFrom(controller);
    container.invalidate(bookNotesControllerProvider);
    final next = await container.read(updated.future);
    expect(next.showBookmarks, isFalse);
    expect(next.selectedNoteIds, {shown.id});
    final reloaded = await container.read(provider.future);
    expect(reloaded.selectedNoteIds, {shown.id});
    expect(reloaded.showBookmarks, isFalse);
    await bookNoteDao.deleteBookNoteById(shown.id!);
    await bookNoteDao.deleteBookNoteById(added.id!);
    await controller.refresh();
    final empty = container.read(provider).requireValue;
    expect(empty.visibleNotes, isEmpty);
    expect(empty.isSelecting, isFalse);
    expect(controller.hasActiveFilters, isTrue);

    // Closing the actual view should not turn its choices into global prefs.
    sub.close();
    await container.pump();
    expect(container.exists(provider), isFalse);
    container.listen(provider, (_, __) {});
    final fresh = await container.read(provider.future);
    expect(fresh.showBookmarks, isTrue);
    expect(fresh.visibleNotes, hasLength(4));
    expect(fresh.selectedNoteIds, isEmpty);
  });

  test('refresh respects filter and selection changes made during the read',
      () async {
    final pdf = book.copyWith(id: 13, filePath: 'active.pdf');
    final shown = await addMark(pdf, 'kept');
    await addMark(pdf, 'bookmark', type: 'bookmark');
    await addMark(pdf, 'hidden', color: 'FFD700');
    final provider = bookNotesControllerProvider(pdf);
    container.listen(provider, (_, __) {});
    await container.read(provider.future);
    final controller = container.read(provider.notifier);
    final pending = controller.refresh();
    controller
      ..toggleShowBookmarks()
      ..toggleTypeColor('highlight', 'FFD700')
      ..toggleSelection(shown);
    await pending;
    final after = container.read(provider).requireValue;
    expect(after.visibleNotes.single.id, shown.id);
    expect(after.selectedNoteIds, {shown.id});
    expect(after.showBookmarks, isFalse);
    controller.resetFilters();
    expect(container.read(provider).requireValue.visibleNotes, hasLength(3));
  });

  test(
      'latest activity leads, replies fold into the root, and filters spare colors',
      () async {
    BookNote? rootComment;
    BookNote? reply;
    BookNote? mark;
    addTearDown(() async {
      if (rootComment?.id != null && reply?.id != null) {
        await bookNoteDao
            .changeThought(rootComment!, null, removeReplies: [reply!]);
      }
      if (mark?.id != null) await bookNoteDao.deleteBookNoteById(mark!.id!);
    });
    rootComment = await bookNoteDao.addThought(
      bookId: book.id,
      cfi: 'epubcfi(/6/2!/4/2:5)',
      content: 'Quoted passage',
      chapter: 'Chapter A',
      text: 'My thought',
    );
    reply = await bookNoteDao.addThought(
      bookId: book.id,
      cfi: rootComment.cfi,
      content: rootComment.content,
      chapter: rootComment.chapter,
      text: 'A reply',
      replyTo: rootComment.thoughtId,
    );
    mark = BookNote(
      bookId: book.id,
      content: 'Marked passage',
      cfi: 'epubcfi(/6/4!/4/2:5)',
      chapter: 'Chapter B',
      type: 'highlight',
      color: '66CCFF',
      updateTime: DateTime.now(),
    );
    mark.id = await bookNoteDao.save(mark);

    container.listen(bookNotesControllerProvider(book), (_, __) {});
    final controller =
        container.read(bookNotesControllerProvider(book).notifier);
    await container.read(bookNotesControllerProvider(book).future);
    var state = container.read(bookNotesControllerProvider(book)).requireValue;
    expect(
        state.visibleNotes.map((note) => note.id), [mark.id, rootComment.id]);

    controller.setContentFilter(NotesContentFilter.comments);
    state = container.read(bookNotesControllerProvider(book)).requireValue;
    expect(state.visibleNotes.map((note) => note.id), [rootComment.id]);

    controller.setContentFilter(NotesContentFilter.annotations);
    state = container.read(bookNotesControllerProvider(book)).requireValue;
    expect(state.visibleNotes.map((note) => note.id), [mark.id]);
    expect(reply.id, isNot(rootComment.id));
  });
}
