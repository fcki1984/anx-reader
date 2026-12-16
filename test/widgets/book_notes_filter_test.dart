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
