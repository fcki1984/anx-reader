import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/page/settings_page/sync.dart'
    show createLibraryBackup;
import 'package:anx_reader/service/backup/backup_restore_service.dart';
import 'package:anx_reader/service/backup/library_backup.dart';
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

  Future<Database> device(
      Map<String, Object> values, Map<int, String?> books) async {
    await DBHelper.close();
    testDocumentsPathOverride = (await root.createTemp('library-')).path;
    SharedPreferences.setMockInitialValues(values);
    await Prefs().initPrefs();
    await initBasePath();
    await Directory(p.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    for (final MapEntry(:key, :value) in books.entries) {
      final book =
          Book.mock().copyWith(id: key, md5: value, filePath: 'file/$key.epub');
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

  Future<EpubTranslationSession> open(int id) async {
    final db = await DBHelper().database;
    final row =
        (await db.query('tb_books', where: 'id = ?', whereArgs: [id])).single;
    return EpubTranslationSession(id,
        bookKey: glossaryBookKey(Book.fromDb(row)));
  }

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
        8: 'ABC'
      });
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
      });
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
      expect(payload, isNot(contains('source')));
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
    await expectLater(
        restoreLibraryBackup(extracted), throwsA(isA<DatabaseException>()));
    expect((await open(1)).active, isTrue);
    expect(
        await File(getBasePath('file/1.epub')).readAsString(), 'Book original');
  });
}
