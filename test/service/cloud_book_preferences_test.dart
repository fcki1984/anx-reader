import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../../server/test/pdf_fixture.dart' show pdfFixture;
import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'verified book preferences from a phone through the browser to a second native library',
      () async {
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('book-prefs-');
    addTearDown(() => root.delete(recursive: true));
    final (server, url) = await startCloudTestServer(root, 'cloud');
    addTearDown(() => stopCloudTestServer(server));
    final old = documentPath;
    addTearDown(() async {
      documentPath = old;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    final keys = <String>[];
    Future<CloudSyncClient> device(String platform) async {
      final login = await CloudSyncClient.loginDevice(
          url: url,
          password: cloudTestPassword,
          deviceId: platform.padRight(36, '1'),
          deviceName: platform,
          platform: platform,
          useCertificateTrust: false);
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud(login.config);
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      final workspace =
          '${root.path}/$platform/anx-cloud/${LibraryWorkspace.scope}';
      await Directory('$workspace/file').create(recursive: true);
      if (keys.isNotEmpty) {
        await for (final file in Directory('$documentPath/file').list()) {
          await (file as File)
              .copy('$workspace/file/${file.uri.pathSegments.last}');
        }
      }
      documentPath = workspace;
      final client = CloudSyncClient(
          baseUrl: url,
          token: login.token,
          deviceId: login.deviceId,
          libraryId: login.libraryId,
          generation: login.generation,
          useCertificateTrust: false);
      addTearDown(client.close);
      return client;
    }

    Future<int> sync(CloudSyncClient client, int base) async {
      final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      final store = SyncMetaStore(
          dbPathOverride: '${root.path}/$base.db',
          accountScope: LibraryWorkspace.scope);
      var uploads = 0;
      try {
        await db.execute(
            'CREATE TABLE tb_books (id INTEGER PRIMARY KEY, file_path TEXT, file_md5 TEXT, is_deleted INTEGER)');
        for (final (i, key) in keys.indexed) {
          await db.insert('tb_books', {
            'id': i + base,
            'file_path': 'file/$i.${i < 3 ? 'epub' : i == 3 ? 'pdf' : 'cbz'}',
            'file_md5': key.substring(4)
          });
        }
        await store.setKv('device_id', client.deviceId);
        await PreferenceSync(store, PreferenceAccess.current()).sync(
            client: client,
            clock: await store.loadClock(),
            device: client.deviceId,
            database: db,
            onUploaded: () => uploads++,
            onApplied: () {},
            apply: (_, write) => write());
        return uploads;
      } finally {
        await store.close();
        await db.close();
      }
    }

    final phone = await device('android');
    final headers = {
      'Authorization': 'Bearer ${phone.token}',
      'X-Anx-Library': phone.libraryId,
      'X-Anx-Generation': phone.generation
    };
    for (var i = 0; i < 7; i++) {
      final name = '$i.${i < 3 ? 'epub' : i == 3 ? 'pdf' : 'cbz'}';
      List<int> bytes;
      if (i < 3) {
        final sample = await Process.run(
            'node',
            [
              '--input-type=module',
              '-e',
              "import {makeEpub} from './scripts/cloud_browser_epub_fixture.mjs'; process.stdout.write(makeEpub('Sample$i'));"
            ],
            stdoutEncoding: null);
        expect(sample.exitCode, 0, reason: sample.stderr.toString());
        bytes = sample.stdout as List<int>;
      } else if (i == 3) {
        bytes = pdfFixture();
      } else {
        final cbz = Archive();
        for (final j in [1, 2, 3]) {
          final image = await File('assets/images/bgimg/bg${j + i - 4}.jpg')
              .readAsBytes();
          cbz.addFile(ArchiveFile('$j.jpg', image.length, image));
        }
        bytes = ZipEncoder().encode(cbz);
      }
      await File('$documentPath/file/$name').writeAsBytes(bytes);
      final res = await http.post(Uri.parse('$url/api/books/import'),
          headers: {
            ...headers,
            'X-Filename': name,
            'Content-Type': 'application/octet-stream',
            'X-Anx-File-Size': '${bytes.length}'
          },
          body: bytes);
      expect(res.statusCode, 201, reason: res.body);
      final key = jsonDecode(res.body)['bookKey'] as String;
      expect(key, 'md5:${md5.convert(bytes)}');
      keys.add(key);
    }
    final prefs = Prefs().prefs;
    await prefs.setString('translateService', 'googleWeb');
    await prefs
        .setStringList('translationServices', ['googleWeb', 'deepl', 'ai']);
    await prefs.setString('translateTo', 'fr');
    await prefs.setString('fullTextTranslateService', 'deepl');
    await prefs.setString('fullTextTranslateTo', 'de');
    for (var i = 0; i < 3; i++) {
      await prefs.setString(
          'localEpubTranslation.${readingDigest(keys[i])}',
          jsonEncode({
            'mode': ['parallel', 'sentence', 'translation-only'][i],
            'stacked': i == 0,
            'aiOn': true,
            'resume': 'automatic',
            'scope': 'private'
          }));
    }
    await prefs.setString(
        'pdfBookConfigs',
        jsonEncode({
          '4': const PdfConfig(
                  viewMode: PdfViewMode.facingPages,
                  rotationQuarterTurns: 1,
                  colorMode: PdfColorMode.sepia,
                  readingDirection: PdfReadingDirection.rtl,
                  columnOrder: PdfColumnOrder.rightFirst)
              .toJson()
        }));
    for (var i = 4; i < 7; i++) {
      final hash = readingDigest(keys[i]);
      await prefs.setString(
          'localReadingCache.comicMode.$hash', ['rtl', 'strip', 'ltr'][i - 4]);
      await prefs.setString('localReadingCache.comicLayout.$hash',
          ['pair', 'single', 'split'][i - 4]);
      await prefs.setInt('localReadingCache.comicWidth.$hash', 70 + i);
      await prefs.setBool('localReadingCache.comicTrim.$hash', i == 4);
    }
    expect(await sync(phone, 1), 2);
    final oldBooks = (await phone.getPreferenceGroup('group_books'))['payload'];
    expect(oldBooks['entries'], hasLength(7));
    expect(jsonEncode(oldBooks), isNot(contains('automatic')));
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mock.close(force: true));
    final sent = <String>[];
    mock.listen((req) async {
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      sent.add(data['targetLang']);
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'translations': [for (final _ in data['texts']) 'Translated']
      }));
      await req.response.close();
    });
    final service = await http.put(Uri.parse('$url/api/services/config'),
        headers: {...headers, 'Content-Type': 'application/json'},
        body: jsonEncode({
          'translate': {
            'provider': 'custom',
            'baseUrl': 'http://127.0.0.1:${mock.port}/translate',
            'targetLang': 'zh-CN'
          }
        }));
    expect(service.statusCode, 200);
    final web = await Process.run('node', [
      'scripts/cloud_browser_book_preferences.mjs'
    ], environment: {
      'ANX_SYNTHETIC_PORT': '${Uri.parse(url).port}',
      'ANX_SYNTHETIC_PW': cloudTestPassword,
      'ANX_SYNTHETIC_BOOKS': jsonEncode(keys),
      'FONTCONFIG_FILE': '/etc/fonts/fonts.conf'
    });
    stdout.writeln(web.stdout);
    expect(web.exitCode, 0, reason: '${web.stderr}');
    expect(sent.toSet(), {'fr', 'de'});
    await phone.putPreferenceGroup('group_books', oldBooks, '');
    final pc = await device('windows');
    expect(await sync(pc, 101), 0);
    final desktop = Prefs();
    expect(desktop.translateTo, LangListEnum.japanese);
    expect(desktop.fullTextTranslateTo, LangListEnum.german);
    // The local WebView engine from the first device is dormant. Check the
    // route actually used by the reader and the language seen by the service.
    final provider = desktop.translateService.effectiveProvider;
    expect(provider, isA<CloudTranslateProvider>());
    expect(CloudTranslateProvider.providerName, 'custom');
    expect(desktop.prefs.getString('translateService'), isNull);
    expect(CloudTranslateProvider.autoSelection, isFalse);
    expect(sent.toSet(), {'fr', 'de'});
    expect(
        await provider.translateTextOnly(
            'fresh selection', desktop.translateFrom, desktop.translateTo),
        'Translated');
    expect(sent.last, 'ja');
    final first = EpubTranslationSession(101, bookKey: keys.first);
    expect(first.active, isFalse);
    expect(first.stacked, isFalse);
    expect(first.preferred, TranslationModeEnum.parallel);
    expect(EpubTranslationSession(102, bookKey: keys[1]).preferred,
        TranslationModeEnum.sentence);
    final pdf = jsonDecode(desktop.prefs.getString('pdfBookConfigs')!)['104'];
    expect(pdf['rotationQuarterTurns'], 2);
    expect(pdf['columnOrder'], 'rightFirst');
    expect(
        desktop.prefs
            .getString('localReadingCache.comicMode.${readingDigest(keys[4])}'),
        'ltr');
    expect(
        desktop.prefs
            .getInt('localReadingCache.comicWidth.${readingDigest(keys[4])}'),
        74);
    expect(
        desktop.prefs
            .getString('localReadingCache.comicMode.${readingDigest(keys[5])}'),
        isNull);
    expect(
        desktop.prefs.getString(
            'localReadingCache.comicLayout.${readingDigest(keys[6])}'),
        'split');
    expect(await sync(pc, 101), 0);
    stdout.writeln(
        'PASS Windows received Web changes across different local IDs, stale phone PUT preserved edits, no automatic translation or echoed settings.');
  },
      skip: Platform.environment['ANX_TEST_BOOK_PREFERENCES'] != '1'
          ? 'Set ANX_TEST_BOOK_PREFERENCES=1, CHROME and PLAYWRIGHT_CORE for the synthetic browser test'
          : false,
      timeout: const Timeout(Duration(minutes: 5)));
}
