import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_replacement.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../integration_test/pdf_fixture.dart';
import '../fixtures/embedding_bench/sample_book.dart';

class _DelayedRead extends Fake implements File {
  _DelayedRead(this.original);
  final File original;
  final started = Completer<void>();
  final finish = Completer<void>();

  @override
  String get path => original.path;
  @override
  Future<FileStat> stat() => original.stat();
  @override
  Future<bool> exists() => original.exists();
  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    final bytes = await original.readAsBytes();
    started.complete();
    await finish.future;
    yield bytes;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final index = BookIndex.instance;
  late Directory root;
  late Book book;
  late File original, replacement;
  const oldText = '码头有一盏红灯';
  const newText = '山顶有一座白塔';
  const cfi = 'epubcfi(/6/2!/4/2/1:2)';
  const model = 'local-test';
  const originalNote = '这是读者自己的想法';
  const paths = MethodChannel('plugins.flutter.io/path_provider');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('anx-replacement-');
    // PDF indexing also reads the edition's OCR edits in application support.
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(paths, (call) async {
      if (call.method != 'getApplicationSupportDirectory') {
        throw MissingPluginException(call.method);
      }
      return root.path;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(paths, null));
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    testTempDirOverride = await root.createTemp('tmp');
    Pdfrx.cacheDirectoryPath = root.path;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(
      id: -1,
      title: '修订版',
      filePath: 'file/old.epub',
      lastReadPosition: cfi,
      readingPercentage: .32,
    );
    original = File(book.fileFullPath);
    writeEpub(original.path, '<p>$oldText</p>');
    book.md5 = await MD5Service.calculateFileMd5(original.path);
    book.id = await bookDao.save(book);
    await bookNoteDao.save(BookNote(
        bookId: book.id,
        cfi: cfi,
        type: 'highlight',
        chapter: '章节',
        content: oldText,
        color: 'FFFF00',
        readerNote: originalNote,
        updateTime: DateTime.now()));
    replacement = File('${root.path}/other.epub');
    writeEpub(replacement.path, '<p>$newText</p>');
  });

  tearDown(() async {
    PdfPersistenceCoordinator.instance.resetForTesting();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> checkNote() async {
    final note = (await bookNoteDao.selectBookNotesByBookId(book.id)).single;
    expect(note.readerNote, originalNote);
    expect(note.content, oldText);
    expect(note.cfi, cfi);
  }

  test(
      'replacement preview checks bytes even at equal size and counts local marks',
      () async {
    final bytes = await original.readAsBytes();
    await replacement.writeAsBytes(bytes);
    expect(await sameReplacementFile(original, replacement), isTrue);
    bytes[bytes.length - 1] ^= 1;
    await replacement.writeAsBytes(bytes);
    expect(await sameReplacementFile(original, replacement), isFalse);
    expect(await bookNoteDao.annotationCount(book.id), 1);
    expect(await bookNoteDao.annotationCount(book.id + 1), 0);
    await original.delete();
    expect(await sameReplacementFile(original, replacement), isNull);
  });

  test(
      'replacement invalidates text, embeddings and citations, retains the latest compatible progress and notes',
      () async {
    final oldKey = await index.ensure(book);
    final oldPassage = (await index.search(book, oldText)).single;
    final oldCitation = BookCitation.match(1, oldPassage, oldText);
    final openResult = LibraryExcerpt(book, oldKey, oldText, oldPassage);
    expect(await openResult.currentBook(), isNotNull);
    await index.cacheVectors(oldKey, model, [
      oldPassage
    ], [
      [1, 0]
    ]);
    expect(
        (await index.semantic(oldKey, model, [1, 0], 1)).single.text, oldText);
    const latest = 'epubcfi(/6/2!/4/2/1:4)';
    await bookDao.updateBook(book.copyWith(
        title: '书名编辑', lastReadPosition: latest, readingPercentage: .47));
    await replaceBookFile(book, replacement, 'epub');
    final current = await bookDao.selectBookById(book.id);
    expect(current.title, '书名编辑');
    expect(current.lastReadPosition, latest);
    expect(current.readingPercentage, .47);
    expect(current.md5, await MD5Service.calculateFileMd5(replacement.path));
    expect(current.filePath, isNot(book.filePath));
    expect(await original.exists(), isFalse);
    expect(await replacement.exists(), isTrue);
    expect(await index.inventory(bookId: book.id), isEmpty);
    await checkNote();
    final newKey = await index.ensure(current);
    expect(newKey, isNot(oldKey));
    expect(await index.search(current, oldText), isEmpty);
    expect(await openResult.currentBook(), isNull);
    expect(
        await index.resolve(current, oldCitation.locator, oldCitation.digest),
        isNull);
    final hit = (await index.search(current, newText)).single;
    expect(hit.locator, oldPassage.locator);
    final citation = BookCitation.match(1, hit, newText);
    expect(
        citation.quote(
            (await index.resolve(current, citation.locator, citation.digest))!),
        newText);
    // An encoder batch that was already running at commit must be ignored.
    await index.cacheVectors(oldKey, model, [
      oldPassage
    ], [
      [1, 0]
    ]);
    expect((await index.stats(newKey, model)).done, 0);
    expect(await index.semantic(oldKey, model, [1, 0], 1), isEmpty);
    await index.cacheVectors(newKey, model, [
      hit
    ], [
      [0, 1]
    ]);
    expect(
        (await index.semantic(newKey, model, [0, 1], 1)).single.text, newText);
    expect(
        await bookDao.updateReadingProgress(
            bookId: book.id,
            expectedFilePath: book.filePath,
            expectedMd5: book.md5,
            lastReadPosition: cfi,
            readingPercentage: .99,
            updateTime: DateTime.now()),
        isFalse);
    expect((await bookDao.selectBookById(book.id)).toMap(), current.toMap());
  });

  final weights = Platform.environment['ANX_TEST_MODELS'];
  test('a delayed checksum backfill leaves the replacement digest intact',
      () async {
    book.md5 = null;
    await bookDao.updateBook(book);
    final delayed = _DelayedRead(original);
    final job = IOOverrides.runZoned(() => MD5Service.batchCalculateMd5([book]),
        createFile: (path) => delayed);
    await delayed.started.future;
    try {
      await replaceBookFile(book, replacement, 'epub');
    } finally {
      delayed.finish.complete();
    }
    final result = await job;
    expect(result.calculated, 0);
    expect(result.skipped, 1);
    expect((await bookDao.selectBookById(book.id)).md5,
        await MD5Service.calculateFileMd5(replacement.path));
  });

  test('local BGE searches only the current edition after replacement',
      () async {
    final installer = ModelInstall(supportDirectory: () async => root);
    const bge = LocalModel.bge;
    await installer.importFiles(bge, [
      File('$weights/bge/model.onnx'),
      File('$weights/bge/tokenizer.json'),
    ]);
    final builder = LocalIndex(installer: installer);
    expect(await builder.start(book, bge), isTrue);
    expect((await builder.search(book, bge, '港口的灯光')).single.text, oldText);
    await replaceBookFile(book, replacement, 'epub');
    final current = await bookDao.selectBookById(book.id);
    expect(builder.matches(current, bge), isFalse);
    expect(await builder.start(current, bge), isTrue);
    expect((await builder.search(current, bge, '山上的建筑')).single.text, newText);
    expect((await builder.search(current, bge, '港口的灯光')).map((p) => p.text),
        isNot(contains(oldText)));
  }, skip: weights == null ? 'Set ANX_TEST_MODELS' : false);

  for (final replace in [false, true]) {
    test(
        'a stalled old task cannot supply a new key or commit late (replace=$replace)',
        () async {
      final delayed = _DelayedRead(original);
      final old = IOOverrides.runZoned(() => index.rebuild(book),
          createFile: (path) => delayed);
      final stopped = expectLater(old, throwsStateError);
      await delayed.started.future;
      late Book current;
      try {
        if (replace) {
          await replaceBookFile(book, replacement, 'epub');
          current = await bookDao.selectBookById(book.id);
        } else {
          // A second edition is requested during extraction, before cleanup.
          current = book.copyWith(filePath: 'other.epub');
        }
        expect((await index.search(current, newText)).single.text, newText);
      } finally {
        delayed.finish.complete();
        await stopped;
      }
      final info = (await index.inventory())[current.id]!;
      expect(info.fingerprint,
          await MD5Service.calculateFileMd5(replacement.path));
      expect(await index.search(current, oldText), isEmpty);
      expect((await index.search(current, newText)).single.text, newText);
    });
  }

  test(
      'PDF and EPUB cannot resume each other’s CFI, while PDF to PDF retains queued progress',
      () async {
    final pdf = await File('${root.path}/book.pdf')
        .writeAsBytes(buildThreePageTestPdf());
    await replaceBookFile(book, pdf, 'pdf');
    final firstPdf = await bookDao.selectBookById(book.id);
    expect(firstPdf.isPdf, isTrue);
    expect(firstPdf.lastReadPosition, isEmpty);
    expect(firstPdf.readingPercentage, 0);
    expect((await index.search(firstPdf, 'E2E_SEARCH_TOKEN')).single.text,
        contains('E2E_SEARCH_TOKEN'));
    final pageTwo = PdfLocator.encodePageCfi(2);
    PdfPersistenceCoordinator.instance.recordPendingProgress(PendingPdfProgress(
        book: firstPdf,
        pageNumber: 2,
        lastReadPosition: pageTwo,
        readingPercentage: 2 / 3,
        updateTime: DateTime.now()));
    await pdf.writeAsBytes(buildThreePageTestPdf(
        secondPage: 'BT /F1 14 Tf 60 720 Td (UNIQUE_SECOND_EDITION) Tj ET'));
    await replaceBookFile(firstPdf, pdf, 'pdf');
    final revisedPdf = await bookDao.selectBookById(book.id);
    expect(revisedPdf.lastReadPosition, pageTwo);
    expect(revisedPdf.readingPercentage, 2 / 3);
    expect(await index.search(revisedPdf, 'LEFT_COL_FIRST_LINE'), isEmpty);
    expect(
        await index.search(revisedPdf, 'UNIQUE_SECOND_EDITION'), hasLength(1));
    await replaceBookFile(revisedPdf, replacement, 'epub');
    final epub = await bookDao.selectBookById(book.id);
    expect(epub.lastReadPosition, isEmpty);
    expect(epub.readingPercentage, 0);
    expect(await index.search(epub, 'UNIQUE_SECOND_EDITION'), isEmpty);
    expect(await index.search(epub, newText), hasLength(1));
    await checkNote();
  });

  test('a reused row cannot resume non-AI translation for different bytes',
      () async {
    final prefs = Prefs();
    prefs.fullTextTranslateService = TranslateService.deepl;
    prefs.setBookTranslationMode(book.id, TranslationModeEnum.sentence);
    prefs.setBookTranslationMode(999, TranslationModeEnum.bilingual);
    EpubTranslationSession session(Book current) =>
        EpubTranslationSession(current.id, bookKey: glossaryBookKey(current));
    expect(session(book).running, isTrue);

    // Replacing with the same bytes must preserve this device's permission.
    await replaceBookFile(book, original, 'epub');
    final same = await bookDao.selectBookById(book.id);
    expect(same.md5, book.md5);
    expect(session(same).mode, TranslationModeEnum.sentence);
    final db = await bookDao.database;
    await db.execute(
        "CREATE TRIGGER blocked_translation BEFORE UPDATE OF file_path ON tb_books "
        "BEGIN SELECT RAISE(ABORT, 'no room'); END");
    await expectLater(
        replaceBookFile(same, replacement, 'epub'), throwsA(anything));
    expect(session(same).mode, TranslationModeEnum.sentence);
    await db.execute('DROP TRIGGER blocked_translation');

    await replaceBookFile(same, replacement, 'epub');
    await prefs.initPrefs();
    final revised = await bookDao.selectBookById(book.id);
    expect(revised.md5, isNot(same.md5));
    expect(session(revised).running, isFalse);
    expect(await session(revised).translate('do not send'), isNull);
    expect(prefs.fullTextTranslateService, TranslateService.deepl);
    expect(prefs.bookTranslationModes, {'999': TranslationModeEnum.bilingual});
  });

  test('a separate edition leaves the original translation selection alone',
      () async {
    final meta = SyncMetaStore(accountScope: 'translation');
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['md5:${book.md5}']);
    Prefs().setBookTranslationMode(book.id, TranslationModeEnum.sentence);
    final next = await replaceBookFile(book, replacement, 'epub',
        keepOriginal: true, metaStore: meta);
    expect(
        Prefs().getBookTranslationMode(book.id), TranslationModeEnum.sentence);
    expect(Prefs().getBookTranslationMode(next), TranslationModeEnum.off);
  });

  test('only an in-place change of edition detaches its PDF overrides',
      () async {
    final pdf = await File('${root.path}/book.pdf')
        .writeAsBytes(buildThreePageTestPdf());
    await replaceBookFile(book, pdf, 'pdf');
    final first = await bookDao.selectBookById(book.id);
    final prefs = Prefs();
    prefs.pdfConfig = const PdfConfig(reflowFontSize: 14);
    prefs.savePdfConfigForBook(first.id, const PdfConfig(reflowFontSize: 28));
    prefs.savePdfConfigForBook(999, const PdfConfig(reflowFontSize: 20));

    await replaceBookFile(first, pdf, 'pdf');
    final identical = await bookDao.selectBookById(book.id);
    expect(identical.md5, first.md5);
    expect(prefs.pdfConfigForBook(first.id).reflowFontSize, 28);

    await pdf.writeAsBytes(buildThreePageTestPdf(
        secondPage: 'BT /F1 14 Tf 60 720 Td (NEW_EDITION) Tj ET'));
    await expectLater(
        replaceBookFile(first, pdf, 'pdf'), throwsA(isA<ReplacementChanged>()));
    expect(prefs.pdfConfigForBook(first.id).reflowFontSize, 28);
    await replaceBookFile(identical, pdf, 'pdf');
    final revised = await bookDao.selectBookById(book.id);
    expect(revised.md5, isNot(first.md5));
    expect(prefs.hasCustomPdfConfigForBook(first.id), isFalse);
    expect(prefs.pdfConfigForBook(first.id).reflowFontSize, 14);
    expect(prefs.pdfConfigForBook(999).reflowFontSize, 20);

    prefs.savePdfConfigForBook(revised.id, const PdfConfig(reflowFontSize: 26));
    final meta = SyncMetaStore(accountScope: 'pdf');
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['md5:${revised.md5}']);
    await pdf.writeAsBytes(buildThreePageTestPdf());
    final nextId = await replaceBookFile(revised, pdf, 'pdf',
        keepOriginal: true, metaStore: meta);
    expect(nextId, isNot(revised.id));
    expect(prefs.pdfConfigForBook(revised.id).reflowFontSize, 26);
    expect(prefs.hasCustomPdfConfigForBook(nextId), isFalse);
  });

  test('a failed PDF replacement keeps settings and the saved edition',
      () async {
    final pdf = await File('${root.path}/book.pdf')
        .writeAsBytes(buildThreePageTestPdf());
    await replaceBookFile(book, pdf, 'pdf');
    final first = await bookDao.selectBookById(book.id);
    Prefs().savePdfConfigForBook(first.id, const PdfConfig(reflowFontSize: 28));
    final raw = Prefs().prefs.getString('pdfBookConfigs');
    final db = await bookDao.database;
    await db.execute(
        "CREATE TRIGGER blocked_pdf BEFORE UPDATE OF file_path ON tb_books "
        "BEGIN SELECT RAISE(ABORT, 'no room'); END");
    await expectLater(
        replaceBookFile(first, replacement, 'epub'), throwsA(anything));
    expect(Prefs().prefs.getString('pdfBookConfigs'), raw);
    expect((await bookDao.selectBookById(first.id)).md5, first.md5);
    await db.execute('DROP TRIGGER blocked_pdf');
    await replaceBookFile(first, replacement, 'epub');
    expect(Prefs().hasCustomPdfConfigForBook(first.id), isFalse);
  });

  test('replacement as a second edition keeps the first index, time and notes',
      () async {
    final meta = SyncMetaStore(accountScope: 'first');
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['md5:${book.md5}']);
    final db = await bookDao.database;
    await db.insert('tb_reading_time',
        {'book_id': book.id, 'date': '2026-01-02', 'reading_time': 70});
    final oldKey = await index.ensure(book);
    final oldHit = (await index.search(book, oldText)).single;
    await index.cacheVectors(oldKey, model, [
      oldHit
    ], [
      [1, 0]
    ]);
    final pdf = await File('${root.path}/revision.pdf')
        .writeAsBytes(buildThreePageTestPdf());
    final newId = await replaceBookFile(book, pdf, 'pdf',
        keepOriginal: true, editionTitle: (title) => '$title（新版）');
    expect(newId, isNot(book.id));
    expect((await bookDao.selectBookById(book.id)).toMap(), book.toMap());
    final newBook = await bookDao.selectBookById(newId);
    expect(newBook.title, '修订版（新版）');
    expect(newBook.lastReadPosition, isEmpty);
    expect(newBook.readingPercentage, 0);
    expect((await db.query('tb_reading_time')).single['book_id'], book.id);
    expect((await bookNoteDao.selectBookNotesByBookId(newId)).single.readerNote,
        originalNote);
    await checkNote();
    expect((await index.search(book, oldText)).single.text, oldText);
    expect(
        (await index.semantic(oldKey, model, [1, 0], 1)).single.text, oldText);
    expect(await index.search(newBook, oldText), isEmpty);
    expect(await index.search(newBook, 'E2E_SEARCH_TOKEN'), isNotEmpty);
    final citation = BookCitation.match(1, oldHit, oldText);
    expect(
        await index.resolve(newBook, oldHit.locator, citation.digest), isNull);
    expect(
        await index.resolve(book, oldHit.locator, citation.digest), isNotNull);
  });

  test('replacement never changes the confirmed mode or races a sync',
      () async {
    expect(await keepBookOnReplacement(book), isFalse);
    await expectLater(
        replaceBookFile(book, replacement, 'epub',
            keepOriginal: false, syncBusy: () => true),
        throwsA(isA<ReplacementChanged>()));
    final meta = SyncMetaStore(accountScope: 'first');
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['md5:${book.md5}']);
    await expectLater(
        replaceBookFile(book, replacement, 'epub', keepOriginal: false),
        throwsA(isA<ReplacementChanged>()));
    await expectLater(
        replaceBookFile(book, original, 'epub', keepOriginal: true),
        throwsA(isA<DuplicateReplacement>()));
    expect((await bookDao.selectBookById(book.id)).toMap(), book.toMap());
    expect(getFileDir().listSync().map((entry) => entry.path), [original.path]);
    await checkNote();
  });

  test('replacement rejects identical bytes for a synced path-only book',
      () async {
    final meta = SyncMetaStore();
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['path:old.epub']);
    book.md5 = null;
    await bookDao.updateBook(book);
    final picked = await original.copy(replacement.path);
    await expectLater(replaceBookFile(book, picked, 'epub', keepOriginal: true),
        throwsA(isA<DuplicateReplacement>()));
    expect(await bookDao.selectNotDeleteBooks(), hasLength(1));
    expect(await original.exists(), isTrue);
    await checkNote();
  });

  test('replacement rolls back the new edition when copying a note fails',
      () async {
    final meta = SyncMetaStore();
    addTearDown(meta.close);
    await meta.rememberSharedBooks(['md5:${book.md5}']);
    final db = await bookDao.database;
    await db.execute(
        "CREATE TRIGGER blocked_copy BEFORE INSERT ON tb_notes BEGIN SELECT RAISE(ABORT, 'no room'); END");
    await expectLater(
        replaceBookFile(book, replacement, 'epub', keepOriginal: true),
        throwsA(anything));
    expect((await db.query('tb_books')).single['id'], book.id);
    expect((await bookDao.selectBookById(book.id)).toMap(), book.toMap());
    expect(getFileDir().listSync().map((entry) => entry.path), [original.path]);
    expect((await index.search(book, oldText)).single.text, oldText);
    await checkNote();
  });

  test('TXT conversion retains the picked source and removes temporary output',
      () async {
    final txt =
        await File('${root.path}/input.txt').writeAsString('第一章\n$newText');
    await replaceBookFile(book, txt, 'txt');
    final current = await bookDao.selectBookById(book.id);
    expect(current.filePath, endsWith('.epub'));
    expect(current.lastReadPosition, isEmpty);
    expect(current.readingPercentage, 0);
    expect(
        current.md5, await MD5Service.calculateFileMd5(current.fileFullPath));
    expect(await index.search(current, newText), hasLength(1));
    expect(await txt.exists(), isTrue);
    expect(testTempDirOverride!.listSync(), isEmpty);
  });

  test(
      'failed validation and SQLite rollback leave the original readable and the index unchanged',
      () async {
    final key = await index.ensure(book);
    final bad = await File('${root.path}/broken').writeAsString('invalid file');
    for (final ext in ['epub', 'pdf', 'cbz']) {
      await expectLater(replaceBookFile(book, bad, ext), throwsA(anything));
    }
    await (await bookDao.database).execute(
        '''CREATE TRIGGER blocked_update BEFORE UPDATE OF file_path ON tb_books
      BEGIN SELECT RAISE(ABORT, 'no room'); END''');
    await expectLater(
        replaceBookFile(book, replacement, 'epub'), throwsA(anything));
    expect((await bookDao.selectBookById(book.id)).toMap(), book.toMap());
    expect(getFileDir().listSync().map((entry) => entry.path), [original.path]);
    expect((await index.inventory())[book.id]?.fingerprint, book.md5);
    expect(await index.rebuild(book), key);
    expect((await index.search(book, oldText)).single.text, oldText);
    await checkNote();
  });

  test('an existing edition cannot absorb another book’s progress or notes',
      () async {
    final other = Book.mock().copyWith(
        id: -1,
        title: '另一本书',
        filePath: 'other.epub',
        md5: await MD5Service.calculateFileMd5(replacement.path));
    other.id = await bookDao.save(other);
    await expectLater(replaceBookFile(book, replacement, 'epub'),
        throwsA(isA<DuplicateReplacement>()));
    expect((await bookDao.selectBookById(book.id)).toMap(), book.toMap());
    expect((await bookDao.selectBookById(other.id)).toMap(), other.toMap());
    expect(await original.exists(), isTrue);
    expect(await replacement.exists(), isTrue);
    await checkNote();
  });

  test('a second library row referencing the same file retains its copy',
      () async {
    final otherId = await bookDao.save(book.copyWith(id: -1));
    await replaceBookFile(book, replacement, 'epub');
    final other = await bookDao.selectBookById(otherId);
    expect(await index.search(other, oldText), hasLength(1));
    final current = await bookDao.selectBookById(book.id);
    expect(await index.search(current, newText), hasLength(1));
    await expectLater(index.rebuild(book), throwsStateError);
    expect((await index.inventory())[current.id]?.fingerprint, current.md5);
  });

  test('an invalid library path cannot remove an unrelated file', () async {
    final outside =
        await File(getBasePath('outside.epub')).writeAsString('keep');
    final invalid = book.copyWith(filePath: 'file/../outside.epub');
    await bookDao.updateBook(invalid);
    await expectLater(
        replaceBookFile(invalid, replacement, 'epub'), throwsFormatException);
    expect(await outside.readAsString(), 'keep');
    expect((await bookDao.selectBookById(book.id)).filePath, invalid.filePath);
  });

  test('a stale sheet cannot undo a replacement or revive a deleted book',
      () async {
    await replaceBookFile(book, replacement, 'epub');
    final current = await bookDao.selectBookById(book.id);
    await expectLater(
        replaceBookFile(book, replacement, 'epub'), throwsStateError);
    await bookDao.updateBook(current.copyWith(isDeleted: true));
    await expectLater(
        replaceBookFile(current, replacement, 'epub'), throwsStateError);
    final saved = await bookDao.selectBookById(book.id);
    expect(saved.isDeleted, isTrue);
    expect(saved.filePath, current.filePath);
    expect(getFileDir().listSync().map((entry) => entry.path),
        [current.fileFullPath]);
  });
}
