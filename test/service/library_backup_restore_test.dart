import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/settings_page/sync.dart'
    show createLibraryBackup;
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/backup_file_summary.dart';
import 'package:anx_reader/service/backup/library_backup.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

// Observe the actual URL selected by Dio without opening a socket.
class _OfflineClient implements HttpClient {
  final requests = <Uri>[];

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    requests.add(url);
    throw StateError('offline');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.isSetter || invocation.memberName == #close) return null;
    return super.noSuchMethod(invocation);
  }
}

// Capture the first snapshot before the real WebDAV client encounters the
// offline transport. On retry the in-memory server should see the same bytes.
class _FirstUpload extends SettingsWebDav {
  @override
  Future<Never?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) async {
    await super.writeBytesAtomic(path, data, cancelToken: cancelToken);
    await SyncClientFactory.currentClient!
        .writeBytesAtomic(path, data, cancelToken: cancelToken);
    return null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reader-zip-');
    testCacheDirOverride = await root.createTemp('cache-');
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
  });

  String fingerprint(String value) =>
      md5.convert(utf8.encode('Book $value')).toString();

  Future<Database> device(Map<String, Object> values, Map<int, String?> books,
      {bool verifyFiles = false}) async {
    await DBHelper.close();
    testDocumentsPathOverride = (await root.createTemp('library-')).path;
    SharedPreferences.setMockInitialValues(values);
    await Prefs().initPrefs();
    await initBasePath();
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    for (final MapEntry(:key, :value) in books.entries) {
      final digest = verifyFiles && value != null ? fingerprint(value) : value;
      final book = Book.mock()
          .copyWith(id: key, md5: digest, filePath: 'file/$key.epub');
      await db.insert('tb_books', {'id': key, ...book.toMap()});
      await File(book.fileFullPath).writeAsString('Book $value');
    }
    return db;
  }

  Future<Directory> unzip(String path) async {
    final extracted = await root.createTemp('unzip-');
    await extractZipSafely(zipFilePath: path, destinationPath: extracted.path);
    return extracted;
  }

  Future<Directory> backup() async =>
      unzip(await createLibraryBackup(await root.createTemp('export-')));

  test(
      'ZIP counts actual originals independently of catalogue and target files',
      () async {
    final db = await device({}, {1: 'local', 2: 'cloud', 3: 'deleted'});
    await db.update('tb_books', {'title': 'Local', 'file_path': r'file\1.epub'},
        where: 'id=1');
    await db.update('tb_books', {'title': 'Cloud'}, where: 'id=2');
    await db.update('tb_books', {'is_deleted': 1}, where: 'id=3');
    await db.insert('tb_notes', {'book_id': 2, 'reader_note': 'Cloud note'});
    await File(getBasePath('file/2.epub')).delete();
    await File(getBasePath('file/3.epub')).delete();
    await File(getBasePath('file/2.epub.part')).writeAsString('interrupted');
    await File(getBasePath('databases/sync_meta.db')).writeAsString('private');
    final before = await BackupFileSummary.read(db, await getAnxDocumentDir());
    expect(before.books, 2);
    expect(before.available, 1);
    expect(before.missing, ['Cloud']);
    final extracted = await backup();
    final path = p.join(extracted.path, 'databases', 'app_database.db');
    expect(
        File(p.join(extracted.path, 'databases', 'sync_meta.db')).existsSync(),
        isFalse);
    expect(File(p.join(extracted.path, 'file', '1.epub')).readAsStringSync(),
        'Book local');
    expect(
        File(p.join(extracted.path, 'file', '2.epub')).existsSync(), isFalse);
    expect(File(p.join(extracted.path, 'file', '2.epub.part')).existsSync(),
        isFalse);

    // The destination has exactly the file that the source did not have.
    final target = await device({}, {2: 'cloud'});
    final zip =
        await DatabaseSyncManager.compareBackup(target, path, full: true);
    final old = await DatabaseSyncManager.compareBackup(target, path);
    expect(zip.files.books, 2);
    expect(zip.files.available, 1);
    expect(zip.files.missing, ['Cloud']);
    expect(old.files.missing, ['Local']);
    expect(await restoreLibraryBackup(extracted), 0);
    await DBHelper.close();
    final restored = await DBHelper().initDB();
    expect((await restored.query('tb_books', where: 'id=2')).single['title'],
        'Cloud');
    expect(
        (await restored.query('tb_notes')).single['reader_note'], 'Cloud note');
    expect(await File(getBasePath('file/2.epub')).exists(), isFalse);
    expect(await File(getBasePath('file/1.epub')).readAsString(), 'Book local');
  });

  Future<EpubTranslationSession> open(int id) async {
    final db = await DBHelper().database;
    final row =
        (await db.query('tb_books', where: 'id = ?', whereArgs: [id])).single;
    return EpubTranslationSession(id,
        bookKey: glossaryBookKey(Book.fromDb(row)));
  }

  const pdfBackup = 'localReadingCache.pdfBeforeRestore';
  Future<void> pdfDevice(Map<int, String> editions) async {
    final db = await device({}, {});
    for (final MapEntry(key: id, value: content) in editions.entries) {
      final digest = md5.convert(utf8.encode(content)).toString();
      final book =
          Book.mock().copyWith(id: id, md5: digest, filePath: 'file/$id.pdf');
      await db.insert('tb_books', {'id': id, ...book.toMap()});
      await File(book.fileFullPath).writeAsString(content);
    }
  }

  for (final mode in ['complete', 'absent', 'no-file', 'damaged']) {
    test('ZIP accepts only matching local PDF editions ($mode)', () async {
      await pdfDevice({1: 'unrelated', 7: 'same', 9: 'other'});
      final prefs = Prefs();
      if (mode == 'complete') {
        prefs.savePdfConfigForBook(1, const PdfConfig(reflowFontSize: 24));
        prefs.savePdfConfigForBook(7, const PdfConfig(reflowFontSize: 19));
      }
      final extracted = await backup();
      final prefsFile = File(p.join(extracted.path, libraryPreferencesFile));
      if (mode == 'no-file') await prefsFile.delete();
      if (mode == 'damaged') await prefsFile.writeAsString('not JSON');
      // Keep the catalogue digest but invalidate this edition's original.
      await File(p.join(extracted.path, 'file', '9.pdf'))
          .writeAsString('changed');

      await pdfDevice({1: 'same', 2: 'other', 3: 'unmatched'});
      prefs.savePdfConfigForBook(1, const PdfConfig(reflowFontSize: 28));
      prefs.savePdfConfigForBook(2, const PdfConfig(reflowFontSize: 23));
      prefs.savePdfConfigForBook(3, const PdfConfig(reflowFontSize: 22));
      final before = prefs.prefs.getString('pdfBookConfigs');
      expect(
          await restoreLibraryBackup(extracted), mode == 'damaged' ? null : 0);

      expect(prefs.hasCustomPdfConfigForBook(1), mode == 'complete');
      if (mode == 'complete') {
        expect(prefs.pdfConfigForBook(1).reflowFontSize, 24);
      }
      expect(prefs.pdfConfigForBook(7).reflowFontSize,
          mode == 'complete' ? 19 : 28);
      for (final id in [2, 3, 9]) {
        expect(prefs.hasCustomPdfConfigForBook(id), isFalse);
      }
      final recovery = jsonDecode(prefs.prefs.getString(pdfBackup)!);
      expect(recovery['raw'], before);
      expect(recovery['editions']['3'],
          'md5:${md5.convert(utf8.encode('unmatched'))}');
      expect(
          await prefs.buildLibraryBackupPrefsMap(), isNot(contains(pdfBackup)));
      expect(await prefs.buildPrefsBackupMap(), isNot(contains(pdfBackup)));
    });
  }

  test('database-only swap preserves PDF rollback and detaches reused IDs',
      () async {
    await pdfDevice({1: 'unrelated', 7: 'same'});
    final snapshot = await DBHelper.prepareUploadSnapshot();
    await pdfDevice({1: 'same'});
    // A DB-only swap retains this device's file directory.
    await File(getBasePath('file/7.pdf')).writeAsString('same');
    final prefs = Prefs();
    prefs.savePdfConfigForBook(1, const PdfConfig(reflowFontSize: 27));
    await prefs.prefs.setString(pdfBackup, 'prior-local-recovery');
    final before = prefs.prefs.getString('pdfBookConfigs');
    final path = p.join(documentPath, 'databases', 'app_database.db');
    var stillCurrent = true;
    final failed = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: snapshot,
        localDbPath: path,
        remapLocalTranslations: true,
        isCurrent: () => stillCurrent,
        validateFn: (candidate) async {
          if (candidate == path) stillCurrent = false;
          return DatabaseValidationResult.valid();
        });
    expect(failed.isSuccess, isFalse);
    expect(prefs.prefs.getString('pdfBookConfigs'), before);
    expect(prefs.prefs.getString(pdfBackup), 'prior-local-recovery');
    final restored = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: snapshot,
        localDbPath: path,
        remapLocalTranslations: true);
    expect(restored.isSuccess, isTrue, reason: restored.message);
    expect(prefs.hasCustomPdfConfigForBook(1), isFalse);
    expect(prefs.pdfConfigForBook(7).reflowFontSize, 27);
    expect(jsonDecode(prefs.prefs.getString(pdfBackup)!)['raw'], before);
  });

  test(
      'database-only restore remaps translation grants and undoes a failed swap',
      () async {
    await device({}, {1: 'unrelated', 7: 'same'}, verifyFiles: true);
    final snapshot = await DBHelper.prepareUploadSnapshot();
    await device({
      'bookTranslationModes': '{"1":"bilingual","3":"sentence"}'
    }, {
      1: 'same',
      3: null
    }, verifyFiles: true);
    // Database-only restores keep the current file directory.
    await File(getBasePath('file/7.epub')).writeAsString('Book same');
    final path = p.join(documentPath, 'databases', 'app_database.db');
    final failed = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: snapshot,
        localDbPath: path,
        remapLocalTranslations: true,
        validateFn: (candidate) async => candidate == path
            ? DatabaseValidationResult.invalid('simulate post-swap failure')
            : DatabaseValidationResult.valid());
    expect(failed.isSuccess, isFalse);
    await DBHelper.close();
    await DBHelper().initDB();
    expect((await open(1)).active, isTrue);
    expect((await open(3)).active, isTrue);
    expect(await File(getBasePath('file/1.epub')).readAsString(), 'Book same');

    var sessionCurrent = true;
    final stale = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: snapshot,
        localDbPath: path,
        isCurrent: () => sessionCurrent,
        remapLocalTranslations: true,
        validateFn: (candidate) async {
          if (candidate == path) sessionCurrent = false;
          return DatabaseValidationResult.valid();
        });
    expect(sessionCurrent, isFalse);
    expect(stale.isSuccess, isFalse);
    await DBHelper.close();
    final live = await DBHelper().initDB();
    expect((await live.query('tb_books', where: 'id=1')).single['file_md5'],
        fingerprint('same'));
    expect((await open(1)).active, isTrue);
    expect((await open(3)).active, isTrue);

    final restored = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: snapshot,
        localDbPath: path,
        remapLocalTranslations: true);
    expect(restored.isSuccess, isTrue, reason: restored.message);
    await DBHelper.close();
    await DBHelper().initDB();
    expect((await open(1)).active, isFalse);
    expect((await open(7)).active, isTrue);
    expect(Prefs().bookTranslationModes, {'7': TranslationModeEnum.bilingual});
  });

  test('ZIP cannot transfer non-AI activation via stale or absent originals',
      () async {
    const books = {1: 'old', 2: 'new', 3: 'missing', 4: 'valid'};
    await device({}, books, verifyFiles: true);
    final extracted = await backup();
    await File(p.join(extracted.path, 'file', '2.epub')).writeAsString('other');
    await File(p.join(extracted.path, 'file', '3.epub')).delete();
    await device({
      'fullTextTranslateService': 'deepl',
      'bookTranslationModes':
          '{"1":"sentence","2":"sentence","3":"sentence","4":"bilingual"}',
    }, books, verifyFiles: true);
    await File(getBasePath('file/1.epub')).writeAsString('unrelated');
    expect(await restoreLibraryBackup(extracted), 0);
    final client = _OfflineClient();
    await HttpOverrides.runZoned(() async {
      for (final id in [1, 2, 3]) {
        final session = await open(id);
        expect(session.running, isFalse);
        expect(await session.translate('new text'), isNull);
      }
    }, createHttpClient: (_) => client);
    expect(client.requests, isEmpty);
    expect(Prefs().bookTranslationModes, {'4': TranslationModeEnum.bilingual});
  });

  for (final legacy in [false, true]) {
    test(
        'ZIP worker and restore protect the first translation and sync (legacy=$legacy)',
        () async {
      final source = await device({
        'webdavInfo':
            '{"url":"https://source.invalid","username":"source","password":"old"}',
        'webdavStatus': false,
        'syncProtocol': 'ftp',
        'syncGeneralSettings': false,
        'syncAiApiKeys': legacy,
        'syncAiHistory': true,
        'httpProxyHost': 'source-proxy',
        'autoTranslateSelection': true,
        'fullTextTranslateService': 'microsoftApi',
        'translateServiceConfig_deepl':
            '{"api_url":"https://source.invalid","api_key":"old"}',
        'translationServices': ['googleApi'],
        'bookTranslationModes': '{"1":"bilingual"}',
        'aiProvidersV1.custom': 'source-secret',
        'locale': 'zh-CN',
        'readStyle': '{"fontSize":18}',
      }, {
        1: 'different',
        3: null,
        5: 'duplicate',
        6: 'duplicate',
        8: 'abc'
      }, verifyFiles: true);
      // Case differences in database hex strings must not affect matching.
      await source.update(
          'tb_books', {'file_md5': fingerprint('abc').toUpperCase()},
          where: 'id=8');
      final oldPrefs = await Prefs().buildPrefsBackupMap();
      await OcrStore.saveConfig(
        url: 'https://mineru.invalid',
        token: 'source-mineru',
        engine: OcrEngine.mineru,
        supportDirectory: getAnxDocumentDir,
      );
      const post = '4079f58c-30c3-493e-823b-f138912fc6b2';
      final excerpt = NoteExcerpts.append('draft', null,
          postId: post, body: 'excerpt', label: 'Me');
      await source.insert('tb_notes', {
        'book_id': 8,
        'type': 'highlight',
        'cfi': 'epubcfi(/6/2!/4/2:5)',
        'reader_note': excerpt.text,
        'excerpt_sources_json': excerpt.sourcesJson,
      });
      await source
          .insert('tb_notes', {'book_id': 1, 'reader_note': 'plain note'});
      var extracted = await backup();
      final file = File(p.join(extracted.path, 'anx_shared_prefs.json'));
      final json = await file.readAsString();
      final exported = jsonDecode(json) as Map;
      expect(exported.keys, containsAll(['readStyle', 'locale']));
      expect(exported.keys, isNot(contains('syncAiApiKeys')));
      expect(exported.keys, isNot(contains('bookTranslationModes')));
      expect(json, isNot(contains('source')));
      expect(
          Directory(p.join(extracted.path, 'pdf_ocr')).existsSync(), isFalse);
      expect(
          File(p.join(documentPath, 'pdf_ocr', 'settings.json')).existsSync(),
          isTrue);
      await for (final entry in extracted.list(recursive: true)) {
        if (entry is File) {
          expect(utf8.decode(await entry.readAsBytes(), allowMalformed: true),
              isNot(contains('source-mineru')));
        }
      }
      if (legacy) {
        // A pre-2.0.11 ZIP has no source column, but keeps readable notes.
        final old = await databaseFactory.openDatabase(
            p.join(extracted.path, 'databases', 'app_database.db'));
        await old
            .execute('ALTER TABLE tb_notes DROP COLUMN excerpt_sources_json');
        await old.close();
        await file.writeAsString(jsonEncode({
          ...oldPrefs,
          'statisticsDashboardTiles': {
            'type': 'stringList',
            'value': ['bad-private-value', 1]
          },
          'themeMode': {'type': 'string', 'value': 'dark'},
        }));
        final path = p.join(root.path, 'legacy.zip');
        final encoder = ZipFileEncoder()..create(path);
        await encoder.addDirectory(extracted, includeDirName: false);
        await encoder.close();
        extracted = await unzip(path);
      }

      await device({
        'webdavInfo':
            '{"url":"https://device.invalid/dav","username":"device","password":"local"}',
        'webdavStatus': true,
        'syncProtocol': 'webdav',
        'syncGeneralSettings': true,
        'syncAiApiKeys': !legacy,
        'syncAppearanceSettings': false,
        'fullTextTranslateService': 'deepl',
        'translateServiceConfig_deepl':
            '{"api_url":"https://device.invalid/translate","api_key":"local-secret"}',
        'bookTranslationModes':
            '{"1":"bilingual","2":"sentence","3":"bilingual","99":"bilingual"}',
        'statisticsDashboardTiles': ['keep'],
      }, {
        1: 'abc',
        2: 'duplicate',
        3: null
      }, verifyFiles: true);
      // A ZIP must preserve the destination's explicitly confirmed grants.
      expect(Prefs().syncGeneralSettings, isFalse);
      await Prefs().resolveLegacySyncPermissions(
          accountScope: Prefs().syncAccountScope!, adopt: true);
      final logs = <String>[];
      final listener = AnxLog.log.onRecord.listen((e) => logs.add(e.message));
      addTearDown(listener.cancel);
      expect(await restoreLibraryBackup(extracted), legacy ? 1 : 0);
      expect(logs.join(), isNot(contains('bad-private-value')));
      await DBHelper.close();
      final restored = await DBHelper().initDB();
      final notes = await restored.query('tb_notes', orderBy: 'id');
      expect(notes.first, contains('excerpt_sources_json'));
      final sources = notes.first['excerpt_sources_json'] as String?;
      expect(sources, legacy ? null : excerpt.sourcesJson);
      expect(notes.first['reader_note'], excerpt.text);
      expect(NoteExcerpts.contains(sources, post, 'excerpt'), !legacy);
      if (!legacy) {
        expect(
            NoteExcerpts.append(excerpt.text, sources,
                postId: post, body: 'excerpt', label: '我'),
            excerpt);
      }
      expect(notes.last['reader_note'], 'plain note');
      expect(await File(getBasePath('file/1.epub')).readAsString(),
          'Book different');
      await Prefs().initPrefs();
      final prefs = Prefs();
      expect(prefs.prefs.getString('locale'), 'zh-CN');
      expect(prefs.prefs.getStringList('statisticsDashboardTiles'), ['keep']);
      if (legacy) expect(prefs.prefs.getString('themeMode'), 'dark');
      expect(prefs.webdavStatus, isTrue);
      expect(prefs.syncGeneralSettings, isTrue);
      expect(prefs.syncAiApiKeys, !legacy);
      expect(prefs.syncAiHistory, isFalse);
      expect(prefs.autoTranslateSelection, isFalse);
      expect(prefs.bookTranslationModes, {'8': TranslationModeEnum.bilingual});
      final client = _OfflineClient();
      final meta = SyncMetaStore(dbPathOverride: p.join(root.path, 'sync.db'));
      addTearDown(meta.close);
      Future<String?> sync(SyncClientBase target) =>
          SyncOptionalModules.syncSettings(
            client: target,
            metaStore: meta,
            clock: HlcClock(nodeId: 'local'),
            localDeviceId: 'local',
            remoteDeviceIds: const [],
            syncGeneral: prefs.syncGeneralSettings,
            syncApiKeys: prefs.syncAiApiKeys,
            syncAppearance: prefs.syncAppearanceSettings,
          );
      final first = _FirstUpload();
      await HttpOverrides.runZoned(() async {
        for (final id in [1, 3, 5, 6]) {
          final session = await open(id);
          expect(session.active, isFalse);
          expect(await session.translate('new text'), isNull);
        }
        expect(client.requests, isEmpty);
        final same = await open(8);
        expect(same.active, isTrue);
        await expectLater(same.translate('old text'), throwsA(anything));
        expect(client.requests, isNotEmpty);
        expect(client.requests.map((url) => url.toString()).toSet(),
            {'https://device.invalid/translate'});
        client.requests.clear();
        SyncClientFactory.initializeCurrentClient();
        await expectLater(sync(first), throwsA(isA<DioException>()));
        expect(client.requests, isNotEmpty);
        for (final uri in client.requests) {
          expect(uri.host, 'device.invalid');
          expect(uri.path, startsWith('/dav'));
        }
      }, createHttpClient: (_) => client);
      final retry = SettingsWebDav();
      await sync(retry);
      final payload = first.payload('local');
      expect(retry.payload('local'), payload);
      // The public capability flag contains the word 'source'. Check
      // every other field and value for data from the original account.
      final restoredPayload = jsonDecode(payload) as Map;
      expect(restoredPayload.remove('sourceCapable'), isTrue);
      expect(jsonEncode(restoredPayload), isNot(contains('source')));
      expect(payload.contains('local-secret'), !legacy);
      final entries = jsonDecode(payload)['entries'] as Map;
      expect(entries['locale']['entry']['value'], 'zh-CN');
      expect(entries['fullTextTranslateService']['entry']['value'], 'deepl');
      for (final key in [
        'readStyle',
        'webdavInfo',
        'syncAiApiKeys',
        'bookTranslationModes',
        if (legacy) 'translateServiceConfig_deepl'
      ]) {
        expect(entries, isNot(contains(key)));
      }
    });
  }

  test('missing or unreadable preferences cannot revive id-based AI resume',
      () async {
    for (final damaged in [false, true]) {
      await device({}, {1: null, 5: 'stable'});
      final extracted = await backup();
      final prefsFile = File(p.join(extracted.path, libraryPreferencesFile));
      if (damaged) {
        await prefsFile.writeAsString('source-private-text {');
      } else {
        await prefsFile.delete();
      }
      await device(
          {'bookTranslationModes': '{"1":"sentence"}'}, {1: null, 2: 'stable'});
      Prefs().fullTextTranslateService = TranslateService.ai;
      for (final session in [
        await open(1),
        EpubTranslationSession(1),
        await open(2)
      ]) {
        session.mode = TranslationModeEnum.bilingual;
        session.setResume(TranslationResume.automatic);
      }
      expect((await open(1)).running, isTrue);
      expect(EpubTranslationSession(1).running, isTrue);
      final logs = <String>[];
      final listener = AnxLog.log.onRecord.listen((e) => logs.add(e.message));
      expect(await restoreLibraryBackup(extracted), damaged ? null : 0);
      await listener.cancel();
      expect(logs.join(), isNot(contains('source-private-text')));
      expect(Prefs().bookTranslationModes, isEmpty);
      expect((await open(1)).running, isFalse);
      expect(EpubTranslationSession(1).running, isFalse);
      expect((await open(5)).running, isTrue);
      expect(
          Prefs()
              .prefs
              .containsKey('localEpubTranslation.${readingDigest('1:')}'),
          isFalse);
    }
  });

  test('failed database upgrade reattaches the original local modes', () async {
    await device({}, {1: 'other'});
    final extracted = await backup();
    final db = await databaseFactory
        .openDatabase(p.join(extracted.path, 'databases', 'app_database.db'));
    // A readable database labelled v6 but already containing the v7 groups
    // table passes the integrity check and fails at migration after swap.
    await db.setVersion(6);
    await db.close();
    await device(
        {'bookTranslationModes': '{"1":"bilingual"}'}, {1: 'original'});
    Prefs().savePdfConfigForBook(9, const PdfConfig(reflowFontSize: 22));
    final priorPdf = Prefs().prefs.getString('pdfBookConfigs');
    await expectLater(
        restoreLibraryBackup(extracted), throwsA(isA<DatabaseException>()));
    await DBHelper.close();
    final dbAfterFailure = await DBHelper().initDB();
    expect((await dbAfterFailure.query('tb_books')).single['file_md5'],
        'original');
    expect((await open(1)).active, isTrue);
    expect(Prefs().prefs.getString('pdfBookConfigs'), priorPdf);
    expect(Prefs().prefs.containsKey(pdfBackup), isFalse);
    expect(
        await File(getBasePath('file/1.epub')).readAsString(), 'Book original');
  });
}
