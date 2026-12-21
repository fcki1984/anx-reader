import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/ai_study_card.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/macos_migration.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:archive/archive_io.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/language_models.dart';
import 'package:langchain_core/prompts.dart';
import 'package:langchain_core/tools.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> _initTestSqliteEnv(Directory root) async {
  SharedPreferences.setMockInitialValues({
    'webdavStatus': true,
    'autoSync': true,
    'onlySyncWhenWifi': false,
    'syncCompletedToast': false,
    'syncProtocol': SyncProtocol.webdav.name,
  });
  await Prefs().initPrefs();
  testDocumentsPathOverride = p.join(root.path, 'docs');
  final cacheDir = Directory(p.join(root.path, 'cache'));
  testCacheDirOverride = cacheDir;
  await Directory(testDocumentsPathOverride!).create(recursive: true);
  await cacheDir.create(recursive: true);
  await Directory(p.join(testDocumentsPathOverride!, 'databases'))
      .create(recursive: true);
  await initBasePath();
  await DBHelper.close();
  await DBHelper().initDB();
}

Future<void> _tearDownTestSqliteEnv(Directory root) async {
  // File transfers now record shared editions even for a legacy sync.
  // The singleton must not keep an open DB in a deleted test directory.
  await Sync().closeSyncV2StoreForTesting();
  await DBHelper.close();
  testDocumentsPathOverride = null;
  testCacheDirOverride = null;
  macosUseLegacyDocumentsPath = false;
  if (root.existsSync()) {
    await root.delete(recursive: true);
  }
}

Future<Book> _insertBook({
  required String title,
  required String filePath,
  required String coverPath,
  bool isDeleted = false,
  String lastReadPosition = 'pdf-page:1',
}) async {
  final book = Book(
    id: -1,
    title: title,
    coverPath: coverPath,
    filePath: filePath,
    lastReadPosition: lastReadPosition,
    readingPercentage: 0.1,
    author: 'Tester',
    isDeleted: isDeleted,
    rating: 0,
    createTime: DateTime(2026, 1, 1),
    updateTime: DateTime(2026, 1, 1),
  );
  book.id = await bookDao.insertBook(book);
  return book;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  // Sync() is a process-wide singleton Notifier; bind once for sync groups.
  late ProviderContainer sharedSyncContainer;
  late Sync sharedSyncNotifier;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    sharedSyncContainer = ProviderContainer();
    sharedSyncNotifier = sharedSyncContainer.read(syncProvider.notifier);
  });

  tearDownAll(() {
    sharedSyncNotifier.resetSyncCoordinationForTesting();
    sharedSyncContainer.dispose();
  });

  group('P0 #1: Sync.syncFiles never deletes newly imported or remote files', () {
    late Directory tempRoot;
    late _PausableSyncClient fakeClient;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p0_sync_files_');
      await _initTestSqliteEnv(tempRoot);
      PdfPersistenceCoordinator.instance.resetForTesting();
      fakeClient = _PausableSyncClient(tempDir: tempRoot);
      Prefs().syncV2Enabled = false;
      SyncClientFactory.setClientForTesting(fakeClient);
      sharedSyncNotifier.resetSyncCoordinationForTesting();
      sharedSyncNotifier.testSyncAbortedHandler = () async {};
      sharedSyncNotifier.testDirectionConflictHandler = (_, __) async => null;
    });

    tearDown(() async {
      // Allow any unawaited SyncStatus.refresh() triggered by syncFiles to
      // complete before closing SQLite and deleting temp directories.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      sharedSyncNotifier.resetSyncCoordinationForTesting();
      SyncClientFactory.resetCurrentClient();
      PdfPersistenceCoordinator.instance.resetForTesting();
      await _tearDownTestSqliteEnv(tempRoot);
    });

    test(
      'preserves local book imported during remote safeReadDir AND preserves unknown remote books',
      () async {
        // Existing active book in DB & on disk
        await _insertBook(
          title: 'Existing Book',
          filePath: 'file/existing.epub',
          coverPath: 'cover/existing.png',
        );
        await File(getBasePath('file/existing.epub'))
            .writeAsBytes([1, 2, 3], flush: true);
        await File(getBasePath('cover/existing.png'))
            .writeAsBytes([4, 5, 6], flush: true);

        // Another device freshly uploaded a book to WebDAV unknown locally
        fakeClient.seedFile(
          'anx/data/file/from_other_device.epub',
          Uint8List.fromList([9, 9, 9]),
        );

        // Explicitly soft-deleted book with a leftover local file
        await _insertBook(
          title: 'Deleted Book',
          filePath: 'file/deleted_old.epub',
          coverPath: 'cover/deleted_old.png',
          isDeleted: true,
        );
        await File(getBasePath('file/deleted_old.epub'))
            .writeAsBytes([7, 7, 7], flush: true);

        // Simulate a concurrent local import finishing while safeReadDir waits
        final dirPauseStarted = Completer<void>();
        final dirPauseRelease = Completer<void>();
        fakeClient.onSafeReadDir = (dirPath) async {
          if (dirPath == '/anx/data/file' && !dirPauseStarted.isCompleted) {
            dirPauseStarted.complete();
            await dirPauseRelease.future;
          }
        };

        await sharedSyncNotifier.init();

        final syncFuture = sharedSyncNotifier.syncFiles();
        await dirPauseStarted.future;

        // While remote listing is in flight, user imports a brand-new book!
        await File(getBasePath('file/newly_imported.epub'))
            .writeAsBytes([10, 20, 30], flush: true);
        await File(getBasePath('cover/newly_imported.png'))
            .writeAsBytes([40, 50, 60], flush: true);
        await _insertBook(
          title: 'Newly Imported Book',
          filePath: 'file/newly_imported.epub',
          coverPath: 'cover/newly_imported.png',
        );

        // Also simulate an in-flight copy not yet inserted into SQLite
        await File(getBasePath('file/inflight_uncommitted.pdf'))
            .writeAsBytes([88, 89], flush: true);

        dirPauseRelease.complete();
        await syncFuture;

        // 1. Newly imported book stays on disk AND gets uploaded
        expect(File(getBasePath('file/newly_imported.epub')).existsSync(), isTrue);
        expect(
          fakeClient.hasFile('anx/data/file/newly_imported.epub'),
          isTrue,
        );
        // 2. Uncommitted in-flight local file is NOT deleted
        expect(
          File(getBasePath('file/inflight_uncommitted.pdf')).existsSync(),
          isTrue,
        );
        // 3. Another device's newly uploaded remote file is NOT deleted
        expect(
          fakeClient.hasFile('anx/data/file/from_other_device.epub'),
          isTrue,
        );
        expect(fakeClient.removedPaths, isEmpty);
        // 4. Explicitly soft-deleted local copy is quarantined into recoverable trash
        expect(File(getBasePath('file/deleted_old.epub')).existsSync(), isFalse);
        expect(
          File(getBasePath('.trash/sync/file/deleted_old.epub')).existsSync(),
          isTrue,
        );
      },
    );
  });

  group('P0 #2: Atomic reversible backup restore & Zip Slip protection', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p0_restore_');
      await _initTestSqliteEnv(tempRoot);
    });

    tearDown(() async {
      await _tearDownTestSqliteEnv(tempRoot);
    });

    Future<Directory> _buildValidExtractedBackup(
      String name, {
      required String bookTitle,
      required String fileContent,
    }) async {
      final dir = Directory(p.join(tempRoot.path, name));
      await Directory(p.join(dir.path, 'file')).create(recursive: true);
      await Directory(p.join(dir.path, 'databases')).create(recursive: true);
      await File(p.join(dir.path, 'file', 'backup_book.epub'))
          .writeAsString(fileContent);

      final dbPath = p.join(dir.path, 'databases', 'app_database.db');
      final db = await databaseFactoryFfi.openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          version: currentDbVersion,
          onCreate: (db, version) async {
            await DBHelper().onUpgradeDatabase(db, 0, version);
          },
          singleInstance: false,
        ),
      );
      await db.insert('tb_books', {
        'title': bookTitle,
        'cover_path': 'cover/b.png',
        'file_path': 'file/backup_book.epub',
        'last_read_position': 'p1',
        'reading_percentage': 0.5,
        'author': 'Author',
        'is_deleted': 0,
        'description': '',
        'create_time': DateTime(2026, 1, 1).toIso8601String(),
        'update_time': DateTime(2026, 1, 1).toIso8601String(),
      });
      await db.close();
      return dir;
    }

    test('copy failure mid-staging leaves original library completely untouched',
        () async {
      await _insertBook(
        title: 'Original Library Book',
        filePath: 'file/orig.epub',
        coverPath: 'cover/orig.png',
      );
      await File(getBasePath('file/orig.epub')).writeAsString('ORIGINAL_DATA');

      final extracted = await _buildValidExtractedBackup(
        'extracted_fail_copy',
        bookTitle: 'Backup Book',
        fileContent: 'BACKUP_DATA',
      );

      await expectLater(
        () => BackupRestoreService.restoreFromExtractedDir(
          extractedDir: extracted,
          documentsDir: Directory(testDocumentsPathOverride!),
          databasesDir: Directory(p.join(testDocumentsPathOverride!, 'databases')),
          closeDatabase: () => DBHelper.close(),
          openAndVerifyDatabase: () async => await DBHelper().initDB(),
          copyFile: (src, dst) {
            if (p.basename(src.path) == 'backup_book.epub') {
              throw const FileSystemException('Simulated ENOSPC disk full');
            }
            src.copySync(dst.path);
          },
        ),
        throwsA(isA<FileSystemException>()),
      );

      // Original book file and DB row must remain 100% intact
      expect(
        await File(getBasePath('file/orig.epub')).readAsString(),
        equals('ORIGINAL_DATA'),
      );
      final books = await bookDao.selectNotDeleteBooks();
      expect(books.map((b) => b.title), contains('Original Library Book'));
    });

    test('DB reopen failure after swap rolls back all swapped directories',
        () async {
      await _insertBook(
        title: 'Original Book PreSwap',
        filePath: 'file/orig_preswap.epub',
        coverPath: 'cover/orig.png',
      );
      await File(getBasePath('file/orig_preswap.epub'))
          .writeAsString('KEEP_ME');

      final extracted = await _buildValidExtractedBackup(
        'extracted_fail_open',
        bookTitle: 'New Backup Book',
        fileContent: 'SHOULD_ROLLBACK',
      );

      var openCalls = 0;
      await expectLater(
        () => BackupRestoreService.restoreFromExtractedDir(
          extractedDir: extracted,
          documentsDir: Directory(testDocumentsPathOverride!),
          databasesDir: Directory(p.join(testDocumentsPathOverride!, 'databases')),
          closeDatabase: () => DBHelper.close(),
          openAndVerifyDatabase: () async {
            openCalls++;
            if (openCalls == 1) {
              throw StateError('Simulated DB open crash on restored DB');
            }
            await DBHelper().initDB();
          },
        ),
        throwsStateError,
      );

      expect(
        File(getBasePath('file/orig_preswap.epub')).existsSync(),
        isTrue,
      );
      expect(
        File(getBasePath('file/backup_book.epub')).existsSync(),
        isFalse,
      );
      final books = await bookDao.selectNotDeleteBooks();
      expect(books.map((b) => b.title), contains('Original Book PreSwap'));
    });

    test('extractZipSafely rejects Zip Slip traversal entries', () async {
      final zipPath = p.join(tempRoot.path, 'evil.zip');
      final archive = Archive()
        ..addFile(ArchiveFile('../escaped.txt', 4, utf8.encode('evil')));
      final bytes = ZipEncoder().encode(archive);
      await File(zipPath).writeAsBytes(bytes, flush: true);

      final dest = p.join(tempRoot.path, 'extract_dest');
      await expectLater(
        () => extractZipSafely(zipFilePath: zipPath, destinationPath: dest),
        throwsA(isA<BackupRestoreException>()),
      );
      expect(File(p.join(tempRoot.path, 'escaped.txt')).existsSync(), isFalse);
    });
  });

  group('P1 #3 & #4: ETag transfer tracking & DB download atomic rollback', () {
    late Directory tempRoot;
    late _PausableSyncClient fakeClient;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p1_etag_db_');
      await _initTestSqliteEnv(tempRoot);
      PdfPersistenceCoordinator.instance.resetForTesting();
      fakeClient = _PausableSyncClient(tempDir: tempRoot);
      Prefs().syncV2Enabled = false;
      SyncClientFactory.setClientForTesting(fakeClient);
      sharedSyncNotifier.resetSyncCoordinationForTesting();
      sharedSyncNotifier.testSyncAbortedHandler = () async {};
      sharedSyncNotifier.testDirectionConflictHandler = (_, __) async => null;
    });

    tearDown(() async {
      // Allow any unawaited SyncStatus.refresh() triggered by syncFiles to
      // complete before closing SQLite and deleting temp directories.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      sharedSyncNotifier.resetSyncCoordinationForTesting();
      SyncClientFactory.resetCurrentClient();
      PdfPersistenceCoordinator.instance.resetForTesting();
      await _tearDownTestSqliteEnv(tempRoot);
    });

    test(
      'download records actual GET response ETag (E1) and never adopts concurrently uploaded E2',
      () async {
        await _insertBook(
          title: 'Local Book',
          filePath: 'file/a.epub',
          coverPath: 'cover/a.png',
          lastReadPosition: 'page-1',
        );
        final snapshotE1 = await DBHelper.prepareUploadSnapshot();
        final bytesE1 = await File(snapshotE1).readAsBytes();
        await File(snapshotE1).delete();

        final remoteDbKey = 'anx/database$currentDbVersion.db';
        final futureTime = DateTime.now().add(const Duration(minutes: 5));
        fakeClient.seedFile(
          remoteDbKey,
          bytesE1,
          eTag: '"E1"',
          mTime: futureTime,
        );

        // Right after Device A's GET starts/completes, Device B uploads E2!
        fakeClient.onAfterDbDownload = () {
          fakeClient.seedFile(
            remoteDbKey,
            bytesE1,
            eTag: '"E2"',
            mTime: futureTime.add(const Duration(seconds: 10)),
          );
        };

        await sharedSyncNotifier.init();
        await sharedSyncNotifier.syncData(
          SyncDirection.download,
          null,
          trigger: SyncTrigger.manual,
        );

        // Must record E1 (the version actually downloaded), NOT E2!
        expect(Prefs().lastUploadBookEtag, equals('"E1"'));
        expect(Prefs().lastUploadBookEtag, isNot(equals('"E2"')));
      },
    );

    test('backup rotation counts databases, keeping their sidecars together',
        () async {
      await _insertBook(
          title: 'Book', filePath: 'file/a.epub', coverPath: 'cover/a.png');
      final snapshot = File(await DBHelper.prepareUploadSnapshot());
      final cache = await getAnxCacheDir();
      const name = 'database$currentDbVersion.db';
      fakeClient.seedFile('anx/$name', await snapshot.readAsBytes());
      final previous = <String>[];
      for (final n in [1, 2, 3]) {
        final path = p.join(cache.path, 'backup_database_$n.db');
        previous.add(path);
        final copy = await snapshot.copy(path);
        await copy.setLastModified(DateTime(2020, 1, n));
        await File('$path-wal').writeAsString('wal');
        await File('$path-shm').writeAsString('shm');
      }
      final result = await DatabaseSyncManager.safeDownloadDatabase(
          client: fakeClient, remoteDbFileName: name);
      expect(result.isSuccess, isTrue, reason: result.message);
      final available = await DatabaseSyncManager.getAvailableBackups();
      expect(available, hasLength(3));
      expect(available, containsAll(previous.skip(1)));
      for (final suffix in ['', '-wal', '-shm']) {
        expect(File('${previous.first}$suffix').existsSync(), isFalse);
        expect(File('${previous.last}$suffix').existsSync(), isTrue);
      }
    });

    test(
      'replaceDatabaseSafely automatically rolls back when reopen fails',
      () async {
        await _insertBook(
          title: 'Original Safe Book',
          filePath: 'file/safe.epub',
          coverPath: 'cover/safe.png',
        );
        final localDbPath =
            p.join(testDocumentsPathOverride!, 'databases', 'app_database.db');

        // Prepare a second valid DB with a different book
        final incomingPath = p.join(tempRoot.path, 'cache', 'incoming.db');
        final incomingDb = await databaseFactoryFfi.openDatabase(
          incomingPath,
          options: OpenDatabaseOptions(
            version: currentDbVersion,
            onCreate: (db, version) async =>
                DBHelper().onUpgradeDatabase(db, 0, version),
            singleInstance: false,
          ),
        );
        await incomingDb.insert('tb_books', {
          'title': 'Incoming Book',
          'cover_path': 'cover/in.png',
          'file_path': 'file/in.epub',
          'last_read_position': 'p9',
          'reading_percentage': 0.9,
          'author': 'B',
          'is_deleted': 0,
          'description': '',
          'create_time': DateTime(2026, 1, 2).toIso8601String(),
          'update_time': DateTime(2026, 1, 2).toIso8601String(),
        });
        await incomingDb.close();

        var openCount = 0;
        final result = await DatabaseSyncManager.replaceDatabaseSafely(
          sourceDbPath: incomingPath,
          localDbPath: localDbPath,
          openDatabaseFn: () async {
            openCount++;
            if (openCount == 1) {
              throw StateError('Simulated SQLite open failure');
            }
            await DBHelper().initDB();
          },
        );

        expect(result.isSuccess, isFalse);
        expect(result.failureType, DatabaseSyncFailureType.replacementFailed);
        final books = await bookDao.selectNotDeleteBooks();
        expect(books.map((b) => b.title), contains('Original Safe Book'));
        expect(books.map((b) => b.title), isNot(contains('Incoming Book')));
      },
    );
  });

  group('P1 #5: macOS migration staging, completion marker & rollback', () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p1_macos_mig_');
    });

    tearDown(() async {
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test(
      'failed mid-copy cleans staging, leaves old data intact, and re-triggers migration next launch',
      () async {
        final oldDir = Directory(p.join(tempRoot.path, 'Documents'));
        final newDir = Directory(p.join(tempRoot.path, 'AppSupport'));
        await Directory(p.join(oldDir.path, 'file')).create(recursive: true);
        await Directory(p.join(oldDir.path, 'databases'))
            .create(recursive: true);
        await File(p.join(oldDir.path, 'file', 'book.epub'))
            .writeAsString('BOOK');
        final dbPath = p.join(oldDir.path, 'databases', 'app_database.db');
        final db = await databaseFactoryFfi.openDatabase(
          dbPath,
          options: OpenDatabaseOptions(
            version: currentDbVersion,
            onCreate: (db, version) async =>
                DBHelper().onUpgradeDatabase(db, 0, version),
            singleInstance: false,
          ),
        );
        await db.close();

        final ok = await performMigration(
          oldPath: oldDir.path,
          newPath: newDir.path,
          copyFile: (src, dst) async {
            if (p.basename(src.path) == 'app_database.db') {
              throw const FileSystemException('Simulated crash on DB copy');
            }
            await src.copy(dst.path);
          },
        );

        expect(ok, isFalse);
        // Old files untouched
        expect(File(p.join(oldDir.path, 'file', 'book.epub')).existsSync(), isTrue);
        expect(File(dbPath).existsSync(), isTrue);
        // New target has NO partial folders or completion marker
        expect(
          Directory(p.join(newDir.path, 'file')).existsSync(),
          isFalse,
        );
        expect(
          File(p.join(newDir.path, macosMigrationCompleteMarker)).existsSync(),
          isFalse,
        );
        // Next launch STILL detects migration needed
        final nextCheck = checkMigrationNeededForPaths(
          oldPath: oldDir.path,
          newPath: newDir.path,
        );
        expect(nextCheck.needsMigration, isTrue);

        // Retry without fault succeeds and writes completion marker
        final ok2 = await performMigration(
          oldPath: oldDir.path,
          newPath: newDir.path,
        );
        expect(ok2, isTrue);
        expect(
          File(p.join(newDir.path, macosMigrationCompleteMarker)).existsSync(),
          isTrue,
        );
        expect(
          File(p.join(newDir.path, 'file', 'book.epub')).existsSync(),
          isTrue,
        );
        final afterCheck = checkMigrationNeededForPaths(
          oldPath: oldDir.path,
          newPath: newDir.path,
        );
        expect(afterCheck.needsMigration, isFalse);
      },
    );
  });

  group('P1 #6: BookNoteDao.save preserves handwritten readerNote on duplicate CFI',
      () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p1_note_');
      await _initTestSqliteEnv(tempRoot);
    });

    tearDown(() async {
      await _tearDownTestSqliteEnv(tempRoot);
    });

    test('re-highlighting same CFI keeps readerNote & createTime intact',
        () async {
      final originalTime = DateTime(2026, 2, 10, 12, 30);
      final initial = BookNote(
        bookId: 42,
        content: 'Important passage',
        cfi: 'epubcfi(/6/4[chap1]!/4/2/1:0)',
        chapter: 'Chapter 1',
        type: 'highlight',
        color: '66ccff',
        readerNote: 'My careful reflection',
        createTime: originalTime,
        updateTime: originalTime,
      );
      final id = await bookNoteDao.save(initial);

      // Re-highlight same CFI without readerNote (e.g. re-selecting & picking red)
      final rehighlight = BookNote(
        bookId: 42,
        content: 'Important passage',
        cfi: 'epubcfi(/6/4[chap1]!/4/2/1:0)',
        chapter: 'Chapter 1',
        type: 'highlight',
        color: 'ff0000',
        readerNote: null,
        createTime: DateTime(2026, 3, 1),
        updateTime: DateTime(2026, 3, 1),
      );
      final savedId = await bookNoteDao.save(rehighlight);
      expect(savedId, equals(id));
      // Mutated in-memory note must also reflect preserved fields so a second
      // color tap in the same menu session doesn't wipe readerNote!
      expect(rehighlight.readerNote, equals('My careful reflection'));
      expect(rehighlight.createTime, equals(originalTime));

      final fetched = await bookNoteDao.selectBookNoteById(id);
      expect(fetched.color, equals('ff0000'));
      expect(fetched.readerNote, equals('My careful reflection'));
      expect(fetched.createTime, equals(originalTime));

      // Explicit clear via updateBookNoteById (id != null) still clears note
      fetched.readerNote = '';
      await bookNoteDao.updateBookNoteById(fetched);
      final cleared = await bookNoteDao.selectBookNoteById(id);
      expect(cleared.readerNote, equals(''));
    });
  });

  group('P1 #7: foliate-js TTS stops cleanly at last chapter & skips blank chapters',
      () {
    test('Node execution of book.js TTS loop terminates without recursion',
        () async {
      final bookJs =
          await File('/root/anx-reader/assets/foliate-js/src/book.js')
              .readAsString();
      final startIdx = bookJs.indexOf('let narrationGeneration');
      final endIdx = bookJs.indexOf('window.clearSearch');
      expect(startIdx, greaterThan(0));
      expect(endIdx, greaterThan(startIdx));
      final ttsSnippet = bookJs.substring(startIdx, endIdx);

      final testScript = '''
const window = {};
let sectionIndex = 0;
let nextCalls = 0;
const sections = [
  ['Last sentence of ch0'],
  [], // blank chapter
  ['Only sentence of last chapter'],
];
let pos = 0;
const reader = {
  get index() { return sectionIndex; },
  view: {
    book: { sections },
    renderer: {
      getContents: () => [{ index: sectionIndex, doc: { id: sectionIndex } }],
      nextSection: async () => {
        nextCalls++;
        if (sectionIndex < sections.length - 1) {
          sectionIndex++;
          pos = 0;
        }
      },
      prevSection: async () => {
        if (sectionIndex > 0) {
          sectionIndex--;
          pos = 0;
        }
      },
    },
    tts: {
      currentDetail: () => ({ cfi: 'section-' + sectionIndex + '-sentence-' + pos }),
      next: () => {
        const list = sections[sectionIndex];
        return pos < list.length ? list[pos++] : undefined;
      },
      prev: () => undefined,
      end: () => {
        const list = sections[sectionIndex];
        return list.length ? list[list.length - 1] : undefined;
      },
      prepare: () => '',
    },
    initTTS: () => {},
  },
};
const nextSection = () => reader.view.renderer.nextSection();
const prevSection = () => reader.view.renderer.prevSection();
const initTts = () => reader.view.initTTS();
$ttsSnippet
const ttsNext = window.ttsNext;
const ttsNextSection = window.ttsNextSection;
const ttsPrevSection = window.ttsPrevSection;
(async () => {
  const s1 = await ttsNext();
  const s2 = await ttsNext(); // skips blank chapter 1 -> lands on chapter 2
  const s3 = await ttsNext(); // at last chapter -> must return '' immediately!
  const prevAtStart = await (async () => { sectionIndex = 0; return await ttsPrevSection(true); })();
  console.log(JSON.stringify({ s1, s2, s3, prevAtStart, nextCalls }));
})();
''';

      final proc = await Process.run('node', ['-e', testScript]);
      expect(proc.exitCode, equals(0), reason: proc.stderr.toString());
      final result =
          jsonDecode(proc.stdout.toString().trim()) as Map<String, dynamic>;
      expect(result['s1'], equals('Last sentence of ch0'));
      expect(result['s2'], equals('Only sentence of last chapter'));
      expect(result['s3'], equals(''));
      expect(result['prevAtStart'], equals(''));
      expect(result['nextCalls'], lessThan(10));
    });
  });

  group('P1 #8: AiHistoryStore concurrency, atomic writes & corrupt preservation',
      () {
    late Directory tempRoot;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('anx_p1_ai_hist_');
      SharedPreferences.setMockInitialValues({'maxAiCacheCount': 50});
      await Prefs().initPrefs();
      testDocumentsPathOverride = p.join(tempRoot.path, 'docs');
      testCacheDirOverride = tempRoot;
    });

    tearDown(() async {
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    AiChatHistoryEntry _entry(String id, int ts, {int? bookId, String? title}) {
      return AiChatHistoryEntry(
        id: id,
        serviceId: 'openai',
        model: 'gpt-4o',
        createdAt: ts,
        updatedAt: ts,
        completed: true,
        bookId: bookId,
        bookTitle: title,
        messages: [
          ChatMessage.humanText('Question $id'),
          ChatMessage.ai('Answer $id'),
        ],
      );
    }

    test('concurrent upserts never drop conversations and concurrent remove never resurrects',
        () async {
      await AiHistoryStore.upsertEntry(_entry('keep-0', 1000));
      await AiHistoryStore.upsertEntry(_entry('delete-me', 1001));

      await Future.wait([
        AiHistoryStore.upsertEntry(_entry('new-1', 2000, bookId: 7, title: 'Dune')),
        AiHistoryStore.removeEntry('delete-me'),
        AiHistoryStore.upsertEntry(_entry('new-2', 2001, bookId: 9, title: 'Sapiens')),
      ]);

      final items = await AiHistoryStore.readHistory();
      final ids = items.map((e) => e.id).toSet();
      expect(ids, containsAll(['keep-0', 'new-1', 'new-2']));
      expect(ids, isNot(contains('delete-me')));

      await AiHistoryStore.renameEntry('new-1', 'Dune Discussion');
      final renamed = (await AiHistoryStore.readHistory())
          .firstWhere((e) => e.id == 'new-1');
      expect(renamed.customTitle, equals('Dune Discussion'));
      expect(renamed.bookId, equals(7));
      expect(renamed.bookTitle, equals('Dune'));
    });

    test('readHistory preserves corrupt file instead of deleting it', () async {
      final histFile = File(p.join(tempRoot.path, AiHistoryStore.historyFileName));
      await histFile.writeAsString('{corrupt-json', flush: true);

      final items = await AiHistoryStore.readHistory();
      expect(items, isEmpty);
      expect(histFile.existsSync(), isTrue);
      expect(await histFile.readAsString(), equals('{corrupt-json'));
    });
  });

  group('P1 #9: Zero enabled AI tools falls back to normal text & multimodal chat',
      () {
    test('text and multimodal image requests reach model when tools is empty',
        () async {
      final fakeModel = _RecordingChatModel();
      final pipeline = LangchainPipeline(
        model: fakeModel,
        tools: const [],
        systemMessage: ChatMessage.system('System guidance'),
      );

      // 1. Plain text request with useAgent=true & 0 tools
      final textChunks = await executeAiPipelineForTest(
        model: fakeModel,
        pipeline: pipeline,
        messages: [ChatMessage.humanText('Hello without tools')],
        useAgent: true,
      ).toList();
      expect(textChunks.last, equals('Model reply ok'));
      expect(fakeModel.capturedPrompts.length, equals(1));
      expect(
        fakeModel.capturedPrompts.first.first,
        isA<SystemChatMessage>(),
      );

      // 2. Multimodal screenshot request with useAgent=true & 0 tools
      final pngBase64 = base64Encode(Uint8List.fromList([137, 80, 78, 71]));
      final multiModalMsg = ChatMessage.human(
        ChatMessageContent.multiModal([
          ChatMessageContent.text('Explain this diagram'),
          ChatMessageContent.image(data: pngBase64, mimeType: 'image/png'),
        ]),
      );
      final imgChunks = await executeAiPipelineForTest(
        model: fakeModel,
        pipeline: pipeline,
        messages: [multiModalMsg],
        useAgent: true,
      ).toList();
      expect(imgChunks.last, equals('Model reply ok'));
      final sentHuman = fakeModel.capturedPrompts.last.last as HumanChatMessage;
      final content = sentHuman.content as ChatMessageContentMultiModal;
      final imagePart = content.parts.whereType<ChatMessageContentImage>().single;
      expect(imagePart.data, equals(pngBase64));
      expect(imagePart.mimeType, equals('image/png'));
    });
  });

  group('P1 #10: BookPlayerServer token, handle isolation, traversal & CORS', () {
    late Directory tempRoot;
    late HttpClient httpClient;
    HttpOverrides? previousHttpOverrides;

    setUp(() async {
      previousHttpOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      tempRoot = await Directory.systemTemp.createTemp('anx_p1_server_');
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      testDocumentsPathOverride = tempRoot.path;
      await initBasePath();
      await Server().start(portOverride: 0);
      httpClient = HttpClient();
    });

    tearDown(() async {
      httpClient.close(force: true);
      await Server().stop();
      HttpOverrides.global = previousHttpOverrides;
      testDocumentsPathOverride = null;
      if (tempRoot.existsSync()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<HttpClientResponse> _get(String url, {String? origin}) async {
      final req = await httpClient.getUrl(Uri.parse(url));
      if (origin != null) {
        req.headers.set('Origin', origin);
      }
      return req.close();
    }

    test('blocks arbitrary paths, bad tokens, traversal, and cross-origin while serving registered files',
        () async {
      final secretFile = File(p.join(tempRoot.path, 'secret.txt'));
      await secretFile.writeAsString('TOP_SECRET');
      final bookFile = File(p.join(tempRoot.path, 'file', 'sample.cbz'));
      await bookFile.writeAsBytes([1, 2, 3, 4], flush: true);
      final fontFile = File(p.join(tempRoot.path, 'font', 'MyFont.ttf'));
      await fontFile.writeAsBytes([5, 6, 7], flush: true);
      final bgFile = File(p.join(tempRoot.path, 'bgimg', 'paper.png'));
      await bgFile.writeAsBytes([8, 9], flush: true);

      final port = Server().port;

      // 1. Legacy arbitrary path route is blocked (403)
      final arbitraryResp = await _get(
        'http://127.0.0.1:$port/book/${Uri.encodeComponent(secretFile.path)}',
      );
      expect(arbitraryResp.statusCode, equals(403));

      // 2. Registered handle works AND preserves `.cbz` suffix
      final reg = Server().registerBookFile(bookFile.path);
      expect(Uri.parse(reg.url).path.endsWith('.cbz'), isTrue);

      final okBookResp = await _get(reg.url);
      expect(okBookResp.statusCode, equals(200));
      expect(okBookResp.headers.value('access-control-allow-origin'), isNull);
      final body = await okBookResp.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(body, equals([1, 2, 3, 4]));

      // 3. Cross-origin request is blocked (403); same-origin is allowed
      final evilOriginResp = await _get(reg.url, origin: 'https://evil.example');
      expect(evilOriginResp.statusCode, equals(403));
      final sameOriginResp =
          await _get(reg.url, origin: 'http://127.0.0.1:$port');
      expect(sameOriginResp.statusCode, equals(200));
      expect(
        sameOriginResp.headers.value('access-control-allow-origin'),
        equals('http://127.0.0.1:$port'),
      );

      // 4. Unregistering revokes access (404)
      Server().unregisterBookHandle(reg.handle);
      final revokedResp = await _get(reg.url);
      expect(revokedResp.statusCode, equals(404));

      // 5. Font URL preserves `split('/').last == filename` & blocks traversal
      final fontUrl = Server().fontUrl('MyFont.ttf');
      expect(fontUrl.split('/').last, equals('MyFont.ttf'));
      final parsedFont = FontModel.fromJson(
        FontModel(label: 'MyFont', name: 'f1', path: fontUrl).toJson(),
      );
      expect(parsedFont.litePath, equals('MyFont.ttf'));
      expect((await _get(fontUrl)).statusCode, equals(200));
      expect(
        (await _get(
          'http://127.0.0.1:$port/fonts/${Server().sessionToken}/..%2Fsecret.txt',
        ))
            .statusCode,
        equals(403),
      );

      // 6. Local bgimg allows valid file & blocks traversal
      expect((await _get(Server().bgimgLocalUrl('paper.png'))).statusCode, 200);
      expect(
        (await _get(
          'http://127.0.0.1:$port/bgimg/${Server().sessionToken}/local/..%2Fsecret.txt',
        ))
            .statusCode,
        equals(403),
      );
    });
  });

  group('Phase 2 AI Upgrade: tools, prompts, follow-ups, study cards & recovery',
      () {
    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
    });

    test('system prompt omits full tool catalog and includes persona, custom prompt & followups',
        () {
      const registry = LangchainAiRegistry(null);
      final msg = registry.buildAgentSystemMessageForTest(
        isReading: true,
        persona: AiReadingPersona.feynman,
        customSystemPrompt: 'Always include historical dates.',
        showFollowUps: true,
      );
      final text = msg.contentAsString;
      for (final def in AiToolRegistry.definitions) {
        expect(def.descriptionOrDefault().trim(), isNotEmpty);
        expect(text, isNot(contains('**${def.id}** → ')));
        expect(text, isNot(contains('**${def.id}** → \n')));
      }
      expect(text, contains('Feynman Technique'));
      expect(text, contains('Always include historical dates.'));
      expect(text, contains('<followups>'));
    });

    test('extractFollowUpSuggestions parses blocks cleanly and hides partial streaming tags',
        () {
      const raw = '''Here is the main analysis.

<followups>
- How does this connect to Chapter 1?
- What counter-arguments exist?
</followups>''';
      final parsed = parseReasoningContent(raw);
      expect(parsed.followUpSuggestions, equals([
        'How does this connect to Chapter 1?',
        'What counter-arguments exist?',
      ]));
      expect(
        parsed.answerTimeline.single.text,
        equals('Here is the main analysis.'),
      );

      // Partial tag mid-stream should be hidden cleanly
      final partial = extractFollowUpSuggestions('Streaming text...\n<followup');
      expect(partial.cleanedContent, equals('Streaming text...'));
      expect(partial.suggestions, isEmpty);
    });

    test('AiStudyDeck parses flashcards/MCQ and exports Markdown + Anki CSV',
        () {
      final deck = AiStudyDeck.fromJson({
        'title': 'Chapter 3 Review',
        'cards': [
          {
            'question': 'What is "entropy"?',
            'answer': 'Measure of disorder, often written as S.',
            'tag': 'Physics',
          },
          {
            'question': 'Pick the right law',
            'answer': 'Second Law of Thermodynamics.',
            'options': ['First Law', 'Second Law', 'Third Law'],
            'correctOptionIndex': 1,
          },
        ],
      });
      expect(deck.cards.length, equals(2));
      expect(deck.cards[1].isMultipleChoice, isTrue);
      expect(deck.toMarkdown(), contains('# Chapter 3 Review'));
      final csv = deck.toAnkiCsv();
      expect(csv, startsWith('Front,Back,Tags\n'));
      expect(csv, contains('""entropy""'));
      expect(csv, contains('Chapter_3_Review Physics'));
    });

    test('AiReadingQuoteContext builds clean envelope & history exports clean Markdown',
        () {
      const quote = AiReadingQuoteContext(
        bookId: 1,
        bookTitle: 'Thinking Fast and Slow',
        chapterTitle: 'Chapter 2',
        selectedText: 'System 1 operates automatically.',
      );
      final envelope = quote.buildPromptEnvelope('Explain in context');
      expect(envelope, contains('[Thinking Fast and Slow · Chapter 2]'));
      expect(envelope, contains('> System 1 operates automatically.'));
      expect(envelope, endsWith('Explain in context'));

      final md = formatHistoryEntryAsMarkdown(
        AiChatHistoryEntry(
          id: '1',
          serviceId: 'openai',
          model: 'gpt-4o',
          createdAt: 1,
          updatedAt: 1,
          completed: true,
          bookId: 1,
          bookTitle: 'Thinking Fast and Slow',
          messages: [
            ChatMessage.humanText('Explain System 1'),
            ChatMessage.ai(
              '<think>internal reasoning</think>\nSystem 1 is fast.\n<followups>\nCompare with System 2?\n</followups>',
            ),
          ],
        ),
      );
      expect(md, contains('System 1 is fast.'));
      expect(md, isNot(contains('internal reasoning')));
      expect(md, isNot(contains('<followups>')));
    });

    test('CancelableLangchainRunner recovers gracefully after a single tool failure',
        () async {
      final runner = CancelableLangchainRunner();
      final model = _ToolRecoveryChatModel();
      final failingTool = Tool.fromFunction<Map<String, dynamic>, String>(
        name: 'flaky_tool',
        description: 'Fails once',
        inputJsonSchema: const {'type': 'object', 'properties': {}},
        func: (_) => throw StateError('Temporary failure'),
      );

      final chunks = await runner
          .streamAgent(
            model: model,
            tools: [failingTool],
            history: const [],
            input: 'Try flaky tool then answer',
          )
          .toList();

      expect(model.callCount, equals(2));
      final parsed = parseReasoningContent(chunks.last);
      expect(parsed.toolSteps.single.status, equals('failed'));
      expect(
        parsed.answerTimeline
            .where((e) => e.type == ParsedReasoningEntryType.reply)
            .map((e) => e.text)
            .join(''),
        contains('Recovered gracefully!'),
      );
    });
  });
}

class _PausableSyncClient extends SyncClientBase {
  _PausableSyncClient({required this.tempDir});

  final Directory tempDir;
  final Map<String, Uint8List> _files = {};
  final Map<String, DateTime> _mTimes = {};
  final Map<String, String?> _eTags = {};
  final List<String> removedPaths = [];
  int _etagCounter = 0;

  Future<void> Function(String path)? onSafeReadDir;
  void Function()? onAfterDbDownload;

  String _norm(String path) => path.startsWith('/') ? path.substring(1) : path;

  void seedFile(
    String remotePath,
    Uint8List bytes, {
    DateTime? mTime,
    String? eTag,
  }) {
    final key = _norm(remotePath);
    _files[key] = bytes;
    _mTimes[key] = mTime ?? DateTime.now();
    _eTags[key] = eTag ?? '"etag-${++_etagCounter}"';
  }

  bool hasFile(String remotePath) => _files.containsKey(_norm(remotePath));

  @override
  Future<void> ping() async {}

  @override
  Future<void> testFullCapabilities() async {}

  @override
  Future<void> mkdirAll(String path) async {}

  @override
  Future<bool> isExist(String path) async => _files.containsKey(_norm(path));

  @override
  Future<List<RemoteFile>> readDir(String path) async {
    final prefix = _norm(path);
    final dirPrefix = prefix.endsWith('/') ? prefix : '$prefix/';
    final result = <RemoteFile>[];
    for (final entry in _files.entries) {
      if (!entry.key.startsWith(dirPrefix)) continue;
      final rest = entry.key.substring(dirPrefix.length);
      if (rest.isEmpty || rest.contains('/')) continue;
      result.add(
        RemoteFile(
          path: entry.key,
          name: rest,
          isDir: false,
          size: entry.value.length,
          eTag: _eTags[entry.key],
          mTime: _mTimes[entry.key],
        ),
      );
    }
    return result;
  }

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    if (onSafeReadDir != null) {
      await onSafeReadDir!(path);
    }
    return readDir(path);
  }

  @override
  Future<RemoteFile?> readProps(String path) async {
    final key = _norm(path);
    final bytes = _files[key];
    if (bytes == null) return null;
    return RemoteFile(
      path: key,
      name: p.basename(key),
      isDir: false,
      size: bytes.length,
      eTag: _eTags[key],
      mTime: _mTimes[key],
    );
  }

  @override
  Future<void> remove(String path) async {
    final key = _norm(path);
    removedPaths.add(key);
    _files.remove(key);
    _mTimes.remove(key);
    _eTags.remove(key);
  }

  @override
  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final key = _norm(remotePath);
    final bytes = await File(localPath).readAsBytes();
    _files[key] = bytes;
    _mTimes[key] = DateTime.now();
    _eTags[key] = '"etag-${++_etagCounter}"';
    onProgress?.call(bytes.length, bytes.length);
    return RemoteTransferMetadata(eTag: _eTags[key], mTime: _mTimes[key]);
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) async {
    final key = _norm(remotePath);
    final bytes = _files[key];
    if (bytes == null) throw StateError('Missing $key');
    final eTag = _eTags[key];
    final mTime = _mTimes[key];
    final f = File(localPath);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(bytes, flush: true);
    if (key.endsWith('.db')) {
      final hook = onAfterDbDownload;
      if (hook != null) {
        onAfterDbDownload = null;
        hook();
      }
    }
    onProgress?.call(bytes.length, bytes.length);
    return RemoteTransferMetadata(eTag: eTag, mTime: mTime);
  }

  @override
  String get protocolName => 'FakeSync';

  @override
  Map<String, dynamic> get config => const {};

  @override
  void updateConfig(Map<String, dynamic> newConfig) {}

  @override
  bool get isConfigured => true;
}

class _DummyChatOptions extends ChatModelOptions {
  const _DummyChatOptions({super.tools});

  @override
  ChatModelOptions copyWith({
    String? model,
    List<ToolSpec>? tools,
    ChatToolChoice? toolChoice,
    int? concurrencyLimit,
  }) {
    return _DummyChatOptions(tools: tools ?? this.tools);
  }

  @override
  ChatModelOptions merge(covariant ChatModelOptions? other) => other ?? this;
}

class _RecordingChatModel extends BaseChatModel<_DummyChatOptions> {
  _RecordingChatModel() : super(defaultOptions: const _DummyChatOptions());

  final List<List<ChatMessage>> capturedPrompts = [];

  @override
  String get modelType => 'fake-recording';

  @override
  Future<ChatResult> invoke(
    PromptValue input, {
    _DummyChatOptions? options,
  }) async {
    capturedPrompts.add(input.toChatMessages());
    return const ChatResult(
      id: '1',
      output: AIChatMessage(content: 'Model reply ok'),
      finishReason: FinishReason.stop,
      metadata: {},
      usage: LanguageModelUsage(),
    );
  }

  @override
  Stream<ChatResult> stream(
    PromptValue input, {
    _DummyChatOptions? options,
  }) async* {
    capturedPrompts.add(input.toChatMessages());
    yield const ChatResult(
      id: '1',
      output: AIChatMessage(content: 'Model reply ok'),
      finishReason: FinishReason.stop,
      metadata: {},
      usage: LanguageModelUsage(),
    );
  }

  @override
  Future<List<int>> tokenize(
    PromptValue promptValue, {
    _DummyChatOptions? options,
  }) async =>
      const [];
}

class _ToolRecoveryChatModel extends BaseChatModel<_DummyChatOptions> {
  _ToolRecoveryChatModel() : super(defaultOptions: const _DummyChatOptions());

  int callCount = 0;

  @override
  String get modelType => 'fake-recovery';

  @override
  Future<ChatResult> invoke(
    PromptValue input, {
    _DummyChatOptions? options,
  }) async {
    return stream(input, options: options).last;
  }

  @override
  Stream<ChatResult> stream(
    PromptValue input, {
    _DummyChatOptions? options,
  }) async* {
    callCount++;
    if (callCount == 1) {
      yield const ChatResult(
        id: 'turn-1',
        output: AIChatMessage(
          content: '',
          toolCalls: [
            AIChatMessageToolCall(
              id: 'call_1',
              name: 'flaky_tool',
              argumentsRaw: '{}',
              arguments: {},
            ),
          ],
        ),
        finishReason: FinishReason.toolCalls,
        metadata: {},
        usage: LanguageModelUsage(),
      );
    } else {
      yield const ChatResult(
        id: 'turn-2',
        output: AIChatMessage(content: 'Recovered gracefully!'),
        finishReason: FinishReason.stop,
        metadata: {},
        usage: LanguageModelUsage(),
      );
    }
  }

  @override
  Future<List<int>> tokenize(
    PromptValue promptValue, {
    _DummyChatOptions? options,
  }) async =>
      const [];
}
