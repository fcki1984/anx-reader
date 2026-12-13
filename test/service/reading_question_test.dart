import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const _quote = AiReadingQuoteContext(
  bookId: 1,
  selectedText: 'A passage',
  chapterTitle: 'Introduction',
  cfi: 'epubcfi(/6/2!/4/2:5)',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('anx_question_');
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
  });

  setUp(() async {
    await bookNoteDao.delete(BookNoteDao.table);
    SyncDirtyTracker.instance.resetForTesting();
  });

  test('two taps create one ordinary synced annotation without a draft',
      () async {
    final notes = await Future.wait([
      ReadingQuestion.remember(_quote),
      ReadingQuestion.remember(_quote),
    ]);
    expect(notes.first.id, notes.last.id);
    expect(notes.first.updateTime, notes.last.updateTime);
    expect(SyncDirtyTracker.instance.localRevision, 1);
    expect(SyncDirtyTracker.instance.isCoreDirty, isTrue);
    expect(SyncDirtyTracker.instance.isAiHistoryDirty, isFalse);
    final saved = (await bookNoteDao.selectBookNotesByBookId(1)).single;
    expect(saved.content, _quote.selectedText);
    expect(saved.chapter, _quote.chapterTitle);
    expect(saved.cfi, _quote.cfi);
    expect(saved.readerNote, '[?] Anx');
    expect(ReadingQuestion.text(saved), isEmpty);
    expect(ReadingQuestion.isResolved(saved), isFalse);
  });

  test('same CFI and stale row ID cannot cross books or restyle a note',
      () async {
    final other = await ReadingQuestion.remember(_quote.copyWith(bookId: 2));
    final original = await editSelectionNote(_quote, (_) => 'My note\n');
    original.type = 'underline';
    original.color = 'ABCDEF';
    await bookNoteDao.updateBookNoteById(original);
    final selection = _quote.copyWith(
        selectedText: 'Different text',
        chapterTitle: 'New chapter',
        existingNoteId: other.id);
    await editSelectionNote(selection, (note) => note.readerNote);
    final saved = await ReadingQuestion.remember(selection);
    expect(saved.id, original.id);
    expect(saved.type, 'underline');
    expect(saved.color, 'ABCDEF');
    expect(saved.createTime, original.createTime);
    expect(saved.content, original.content);
    expect(saved.chapter, original.chapter);
    expect(ReadingQuestion.text(saved), 'My note\n');
    expect((await ReadingQuestion.list(1)).single.id, original.id);
    expect((await ReadingQuestion.list(2)).single.readerNote, '[?] Anx');
  });

  test(
      'changes use the latest note, preserve status and never restore a deleted marker',
      () async {
    final stale = await ReadingQuestion.remember(_quote);
    final edited = await bookNoteDao.selectBookNoteById(stale.id!);
    edited.readerNote = '[?] Anx\r\nHand edit';
    await bookNoteDao.updateBookNoteById(edited);
    await Future.wait([
      ReadingQuestion.resolve(stale, true),
      ReadingQuestion.reflect(stale, 'My understanding'),
    ]);
    await ReadingQuestion.reflect(stale, 'My understanding');
    final saved = await ReadingQuestion.remember(_quote);
    expect(saved.readerNote, '[✓] Anx\r\nHand edit\n\nMy understanding');
    expect(ReadingQuestion.isResolved(saved), isTrue);
    final reopened = await ReadingQuestion.resolve(stale, false);
    expect(ReadingQuestion.isResolved(reopened), isFalse);
    expect(ReadingQuestion.text(reopened), 'Hand edit\n\nMy understanding');
    reopened.readerNote = 'ordinary note\n[✓] Anx';
    await bookNoteDao.updateBookNoteById(reopened);
    expect(await ReadingQuestion.list(1), isEmpty);
    await expectLater(ReadingQuestion.resolve(stale, true), throwsStateError);
    await bookNoteDao.deleteBookNoteById(stale.id!);
    await expectLater(
        ReadingQuestion.reflect(stale, 'older'), throwsStateError);
    expect(await bookNoteDao.selectBookNotesByBookId(1), isEmpty);
  });

  test('keep a pending edit, refuse to overwrite a newer draft', () async {
    final base = await editSelectionNote(_quote, (_) => '[?] Anxious');
    expect(ReadingQuestion.isQuestion(base), isFalse);
    final saved = await ReadingQuestion.remember(_quote,
        draft: (note: base, text: 'Still typing'));
    expect(ReadingQuestion.text(saved), 'Still typing');
    await expectLater(
        ReadingQuestion.remember(_quote,
            draft: (note: base, text: 'Stale content')),
        throwsStateError);
    expect((await ReadingQuestion.list(1)).single.readerNote, saved.readerNote);
  });
}
