import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/main.dart' show flushReadingBeforeWindowClose;
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/utils/window_geometry.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/subpage/log_page.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/network/http_proxy_overrides.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/get_path/storage_migration.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String source, destination;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-move-');
    source = (await root.createTemp('old-')).path;
    destination = (await root.createTemp('new-')).path;
    testDocumentsPathOverride = source;
    testCacheDirOverride = await root.createTemp('cache-');
    testTempDirOverride = await root.createTemp('temp-');
    await initBasePath();
    await Directory(p.join(source, 'databases')).create();
    await DBHelper().initDB();
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });

  test('Windows moves the old TEMP cache into the app cache once', () async {
    final path = p.join(testTempDirOverride!.path, ReadingCache.fileName);
    final old = ReadingCache(path: path);
    await old.write('book', 'text', 'saved', revision: old.revision);
    await old.close();
    final cache = ReadingCache.instance;
    addTearDown(cache.close);
    expect(await cache.read('book', 'text', null), 'saved');
    expect(File(path).existsSync(), isFalse);
    await cache.close();
    expect(await cache.read('book', 'text', null), 'saved');
  }, skip: !Platform.isWindows);

  Future<void> put(String name, String content) async {
    final file = File(p.join(source, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  test('empty library, matching files and a missing original stay distinct',
      () async {
    final empty = await MD5Service.getMd5Statistics();
    expect(empty.totalBooks, 0);
    expect(empty.localFilesWithoutMd5, 0);
    expect((await MD5Service.batchCalculateMd5([])).calculated, 0);
    for (final name in ['a', 'b', 'missing']) {
      if (name != 'missing') await put('file/$name.epub', 'same bytes');
      await bookDao.save(Book.mock()
          .copyWith(id: -1, title: name, filePath: 'file\\$name.epub'));
    }
    final result =
        await MD5Service.batchCalculateMd5(await bookDao.getBooksWithoutMd5());
    expect(result.calculated, 2);
    expect(result.skipped, 1);
    expect(result.failed, 0);
    expect(result.missingFiles, ['missing']);
    final stats = await MD5Service.getMd5Statistics();
    expect(stats.totalBooks, 3);
    expect(stats.localFilesCount, 2);
    expect(stats.localFilesWithoutMd5, 0);
    expect(stats.booksWithoutMd5, 1);
    expect(await getFileDir().list().length, 2);
  });

  test(
      'one library retains original, completed fingerprint, cache and redacted export after relocation',
      () async {
    await put('file/book.epub', 'chapter one');
    await put(
        'anx_reader.log', 'diagnostic\nPROXY user:hidden@proxy:443; DIRECT');
    final book =
        Book.mock().copyWith(id: -1, title: 'Book', filePath: 'file/book.epub');
    book.id = await bookDao.save(book);
    await MD5Service.batchCalculateMd5(await bookDao.getBooksWithoutMd5());
    final old = await bookDao.selectBookById(book.id);
    expect(old.md5, isNotEmpty);
    final cache = ReadingCache.instance;
    addTearDown(cache.close);
    await cache.write(cacheBookHash(old), 'text', 'saved',
        revision: cache.revision);
    await cache.audio(cacheBookHash(old), 'sound', () async => Uint8List(20));
    await cache.close();
    await DBHelper.close();
    await scheduleStorageMove(source, destination);
    expect(await Prefs().buildLibraryBackupPrefsMap(),
        isNot(contains('pendingStorageMove')));
    expect(await Prefs().buildPrefsBackupMap(),
        isNot(contains('pendingStorageMove')));
    expect(
        await performStorageMigration(
            sourcePath: source,
            destinationPath: destination,
            defaultPath: source),
        isTrue);
    testDocumentsPathOverride = destination;
    await initBasePath();
    await DBHelper().initDB();
    final moved = await bookDao.selectBookById(book.id);
    expect(moved.md5, old.md5);
    expect(await File(moved.fileFullPath).readAsString(), 'chapter one');
    await File(p.join(testCacheDirOverride!.path, 'temporary'))
        .writeAsString('temp');
    final provider = ProviderContainer();
    addTearDown(provider.dispose);
    final info = await provider.read(storageInfoProvider.future);
    expect(info.books.single.file.path, moved.fileFullPath);
    expect(await provider.read(storageInfoProvider.notifier).clearCache(), 4);
    expect((await cache.usage())[cacheBookHash(moved)],
        (audioBytes: 20, translations: 1));
    await cache.clear(book: cacheBookHash(moved), kind: ReadingCacheKind.audio);
    expect(await cache.read(cacheBookHash(moved), 'text', null), 'saved');
    final log = utf8.decode(
        await logExportBytes(File(p.join(destination, 'anx_reader.log'))));
    expect(log, contains('diagnostic'));
    expect(log, isNot(contains('hidden')));
  });

  test(
      'window close drains the active PDF and a previous save before reopening SQLite',
      () async {
    final pdf = PdfPersistenceCoordinator.instance;
    pdf.resetForTesting();
    addTearDown(pdf.resetForTesting);
    final book =
        Book.mock().copyWith(id: -1, title: 'Book', filePath: 'file/book.pdf');
    book.id = await bookDao.save(book);
    pdf.recordPendingReadingTime(
        PendingPdfReadingTime(bookId: book.id, readingSeconds: 31));
    final prior = pdf.flushAll();
    // The reader reports the elapsed interval once, then reports only new time.
    var captured = false;
    pdf.registerActiveSession(Object(), () {
      if (captured) return const PdfActiveSessionSnapshot();
      captured = true;
      return PdfActiveSessionSnapshot(
        progress: PendingPdfProgress(
          book: book,
          pageNumber: 8,
          lastReadPosition: 'pdf-page-8',
          readingPercentage: 0.8,
          updateTime: DateTime.now(),
        ),
        readingTime: PendingPdfReadingTime(bookId: book.id, readingSeconds: 9),
      );
    });
    const wait = Duration(seconds: 3);
    expect(
        await runWindowCloseStep(
            'save reading progress', flushReadingBeforeWindowClose, wait),
        isTrue);
    expect(await runWindowCloseStep('close database', DBHelper.close, wait),
        isTrue);
    expect((await prior).allSucceeded, isTrue);
    expect(pdf.hasPendingWrites, isFalse);
    await DBHelper().initDB();
    final restored = await bookDao.selectBookById(book.id);
    expect(restored.lastReadPosition, 'pdf-page-8');
    expect(restored.readingPercentage, 0.8);
    expect(await readingTimeDao.selectTotalReadingTimeByBookId(book.id), 40);
  });

  test('sorting, totals and path display share one length lookup per file',
      () async {
    for (var i = 1; i <= 100; i++) {
      await put('file/group/$i.epub', 'a' * i);
    }
    final calls = <String>[];
    final files = await listStorageFiles(getFileDir(), length: (file) {
      calls.add(file.path);
      return file.length();
    });
    expect(files.map((item) => item.bytes), List.generate(100, (i) => 100 - i));
    expect(calls, hasLength(100));
    expect(calls.toSet(), hasLength(100));
  });

  test('move and reset an empty database with local history, trash and logs',
      () async {
    final data = [
      '.trash/library/old/book',
      'ai_history.json',
      'ai_history_images/1.png',
      'ai_history_review.abc.json',
      'anx_reader.log',
      'file/sub/book.epub',
      'cover/1.jpg',
      'font/1.ttf',
      'bgimg/1.jpg',
      'databases/topic_readings/a.json'
    ];
    for (final file in data) {
      await put(file, file);
    }
    await put('shared_preferences.json', 'keep');
    await DBHelper.close();
    expect(await storageTargetEmpty(source, destination, source), isTrue);
    final estimate = await estimateStorageMove(source, destination);
    expect(estimate.bytes, greaterThan(1024));
    expect(await scheduleStorageMove(source, destination), isTrue);
    expect(
        await performStorageMigration(
            sourcePath: source,
            destinationPath: destination,
            defaultPath: source,
            available: (path) async {
              expect(path, destination);
              return estimate.bytes;
            }),
        isTrue);
    expect(Prefs().customStoragePath, destination);
    expect(pendingStorageMove(), isNull);
    for (final file in data) {
      expect(await File(p.join(destination, file)).readAsString(), file);
      expect(await File(p.join(source, file)).exists(), isFalse);
    }
    expect(await storageTargetEmpty(destination, source, source), isTrue);
    await scheduleStorageMove(destination, source);
    expect(
        await performStorageMigration(
            sourcePath: destination,
            destinationPath: source,
            defaultPath: source),
        isTrue);
    expect(Prefs().customStoragePath, isNull);
    expect(await File(p.join(source, 'shared_preferences.json')).readAsString(),
        'keep');
    for (final file in data) {
      expect(await File(p.join(source, file)).readAsString(), file);
    }
    await DBHelper().initDB();
    expect(await bookDao.selectNotDeleteBooks(), isEmpty);
  });

  test(
      'capacity, an interrupted copy, destination changes and a corrupt DB leave originals intact',
      () async {
    await DBHelper.close();
    await put('file/volume.epub', 'original');
    final original = File(p.join(source, 'file', 'volume.epub'));
    final nested = await getFileDir().createTemp('nested');
    expect(await storageTargetEmpty(source, nested.path, source), isFalse);
    await nested.delete();
    for (final reason in ['full', 'interrupted', 'occupied', 'bad-db']) {
      await scheduleStorageMove(source, destination);
      if (reason == 'occupied') {
        await File(p.join(destination, 'other')).writeAsString('untouched');
      }
      if (reason == 'bad-db') await put('databases/app_database.db', 'bad');
      var count = 0;
      expect(
          await performStorageMigration(
              sourcePath: source,
              destinationPath: destination,
              defaultPath: source,
              available: (_) async => reason == 'full' ? 1 : null,
              onProgress: (_, i, total) {
                count++;
                if (reason == 'interrupted' && i == total) {
                  throw StateError('stop');
                }
              }),
          isFalse,
          reason: reason);
      if (reason == 'interrupted') expect(count, greaterThan(1));
      if (reason == 'full') expect(count, 0);
      if (reason == 'occupied') {
        final file = File(p.join(destination, 'other'));
        expect(await file.readAsString(), 'untouched');
        await file.delete();
      }
      expect(await original.readAsString(), 'original');
      expect(await Directory(destination).list().isEmpty, isTrue);
      expect(Prefs().customStoragePath, isNull);
      expect(pendingStorageMove(), isNull);
    }
  });

  test('redacts legacy log exports and current file writes', () async {
    final file = File(p.join(source, 'anx_reader.log'));
    const lines = 'diagnostics\n{"key":"hidden"}\naccessKeySecret=hidden\n'
        'X-Api-Key: hidden\nOcp-Apim-Subscription-Key: hidden\n'
        'appkey=hidden\ntoken: hidden\n{"accessKeyId":"hidden"}\n'
        'https://service.invalid?q=hidden\nAuthorization: Bearer hidden';
    await file.writeAsString(lines);
    final export = utf8.decode(await logExportBytes(file));
    expect(export, contains('diagnostics'));
    expect(export, isNot(contains('hidden')));
    expect(export, isNot(contains('service.invalid')));
    expect(await file.readAsString(), lines);
    await file.writeAsString('');
    AnxLog.logFile = file;
    addTearDown(() => AnxLog.logFile = null);
    AnxLog.writeToFile(lines);
    expect(await file.readAsString(), export);
  });

  test('proxy follows current configuration, excluding loopback', () {
    expect(
        AnxHttpProxyOverrides.normalizedHost('http://localhost'), 'localhost');
    expect(AnxHttpProxyOverrides.normalizedHost('::1'), '[::1]');
    expect(AnxHttpProxyOverrides.normalizedHost('user:secret@host'),
        'user:secret@host');
    for (final host in [
      'http://',
      'https://server',
      'proxy:8080',
      'user@host',
      'server/path',
      'host; DIRECT'
    ]) {
      expect(AnxHttpProxyOverrides.normalizedHost(host), isNull);
    }
    final url = Uri.parse('https://reader.invalid/');
    final prefs = Prefs();
    prefs.httpProxyHost = 'proxy.invalid';
    prefs.httpProxyPort = 8081;
    expect(AnxHttpProxyOverrides.proxyFor(url), 'DIRECT');
    prefs.httpProxyEnabled = true;
    expect(AnxHttpProxyOverrides.proxyFor(url),
        'PROXY proxy.invalid:8081; DIRECT');
    for (final host in ['localhost', '127.0.0.1', '[::1]']) {
      expect(
          AnxHttpProxyOverrides.proxyFor(Uri.parse('http://$host/')), 'DIRECT');
    }
    prefs.httpProxyPort = 65536;
    expect(AnxHttpProxyOverrides.proxyFor(url), 'DIRECT');
    prefs.httpProxyPort = 8000;
    prefs.httpProxyEnabled = false;
    expect(AnxHttpProxyOverrides.proxyFor(url), 'DIRECT');
  });
}
