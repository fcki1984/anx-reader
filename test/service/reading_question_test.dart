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

  test('automatic marking preserves the existing annotation and sync revision',
      () async {
    final notes = await Future.wait([
      editSelectionNote(_quote, (n) => n.readerNote),
      editSelectionNote(_quote, (n) => n.readerNote),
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
    expect(saved.readerNote, isNull);
  });

  test('editing existing questions preserves their text and metadata',
      () async {
    for (final marker in ['[?] Anx', '[✓] Anx']) {
      final original =
          await editSelectionNote(_quote, (_) => '$marker\nA thought');
      expect(ReadingQuestion.isResolved(original), marker.contains('✓'));
      expect(ReadingQuestion.text(original), 'A thought');
      final edited = await editSelectionNote(
          _quote, (latest) => ReadingQuestion.withText(latest, 'new text'));
      expect(edited.id, original.id);
      expect(edited.readerNote, '$marker\nnew text');
      final reopened =
          await editSelectionNote(_quote, (latest) => latest.readerNote);
      expect(reopened.readerNote, edited.readerNote);
    }
    final plain = await editSelectionNote(_quote, (_) => '[?] Anx reader');
    expect(ReadingQuestion.isQuestion(plain), isFalse);
    expect(ReadingQuestion.text(plain), '[?] Anx reader');
    expect(ReadingQuestion.withText(plain, 'ordinary'), 'ordinary');
  });
}
