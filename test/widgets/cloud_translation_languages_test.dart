import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/cloud_test_server.dart';

class _Reader extends Fake implements ActiveReaderBridge {
  @override
  final book = Book.mock().copyWith(id: 5, md5: 'a' * 32);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  final requests = <String>[];
  final reader = _Reader();
  final book = glossaryBookKey(reader.book);
  final cache = ReadingCache.instance;
  late String url;
  late Map<String, String> headers;
  late CloudSyncClient phone;
  late SyncMetaStore meta;
  late Database db;

  Future<void> put(String path, Map<String, dynamic> body) async {
    final response = await http.put(Uri.parse('$url/api/$path'),
        headers: headers, body: jsonEncode(body));
    expect(response.statusCode, 200, reason: response.body);
  }

  Future<void> preferences(Map<String, dynamic> values) async {
    final response = await http.patch(
        Uri.parse('$url/api/preferences/translation'),
        headers: headers,
        body: jsonEncode(values));
    expect(response.statusCode, 200, reason: response.body);
  }

  Future<void> sync() async {
    final before = requests.length;
    await PreferenceSync(meta, PreferenceAccess.current()).sync(
        client: phone,
        clock: await meta.loadClock(),
        device: phone.deviceId,
        database: db,
        onUploaded: () {},
        onApplied: () {},
        apply: (_, write) => write());
    await ReadingDataSync(meta).sync(
        account: ReadingData.account!,
        kind: ReadingData.glossaries,
        client: phone,
        device: phone.deviceId,
        onUploaded: () {},
        onApplied: () {});
    expect(requests, hasLength(before),
        reason: 'synchronization must never invoke the model');
  }

  setUp(() async {
    final root =
        await Directory.systemTemp.createTemp('translation-languages-');
    addTearDown(() => root.delete(recursive: true));
    final (cloud, address) = await startCloudTestServer(root, 'cloud');
    url = address;
    addTearDown(() => stopCloudTestServer(cloud));
    final model = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => model.close(force: true));
    model.listen((request) async {
      expect(request.uri.path, '/v1/chat/completions');
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      requests.add(jsonEncode(body['messages']));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'choices': [
          {
            'message': {
              'content': jsonEncode(['Result ${requests.length}'])
            }
          }
        ],
      }));
      await request.response.close();
    });
    Future<CloudSyncClient> login(String platform) async {
      final session = await CloudSyncClient.loginDevice(
        url: url,
        password: cloudTestPassword,
        platform: platform,
        deviceId: platform.padRight(36, '0'),
        deviceName: platform,
        useCertificateTrust: false,
      );
      final client = CloudSyncClient(
        baseUrl: session.baseUrl,
        token: session.token,
        deviceId: session.deviceId,
        libraryId: session.libraryId,
        generation: session.generation,
        useCertificateTrust: false,
      );
      addTearDown(client.close);
      return client;
    }

    phone = await login('android');
    final web = await login('web');
    headers = {
      'Authorization': 'Bearer ${web.token}',
      'X-Anx-Library': web.libraryId,
      'X-Anx-Generation': web.generation,
      'Content-Type': 'application/json',
    };
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(phone.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
    testCacheDirOverride = Directory('${root.path}/cache');
    ActiveReaderRegistry.attach(reader);
    addTearDown(() async {
      ActiveReaderRegistry.detach(reader);
      await cache.close();
      testCacheDirOverride = null;
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    sqfliteFfiInit();
    db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    // Saving a reading mode also exercises the book-settings sync group.
    // This detached reader has no file in the synthetic cloud catalog.
    await db.execute('CREATE TABLE tb_books (id INTEGER PRIMARY KEY, '
        'file_path TEXT, file_md5 TEXT, is_deleted INTEGER)');
    meta = SyncMetaStore(
        dbPathOverride: '${root.path}/prefs.db',
        accountScope: LibraryWorkspace.scope);
    await meta.setKv('device_id', phone.deviceId);
    addTearDown(meta.close);
    await put('services/config', {
      'ai': {
        'activeProviderId': 'demo',
        'providers': [
          {
            'id': 'demo',
            'model': 'translator',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${model.port}/v1',
          }
        ]
      },
      'translate': {
        'provider': 'ai',
        'sourceLang': 'de',
        'targetLang': 'zh-CN'
      },
      'selectionTranslate': {
        'provider': 'ai',
        'sourceLang': 'ja',
        'targetLang': 'en-US'
      },
    });
    await preferences({
      'translateFrom': 'Auto',
      'translateTo': 'fr',
      'fullTextTranslateFrom': 'it',
      'fullTextTranslateTo': 'de',
      'translationRequirements': 'First style',
    });
    await sync();
  });

  testWidgets(
      'Web and native resets agree, cached selections and chapters follow only relevant synced changes',
      (tester) async {
    final prefs = Prefs();
    expect(prefs.translateFrom, LangListEnum.auto);
    expect(prefs.translateTo, LangListEnum.french);
    expect(prefs.fullTextTranslateFrom, LangListEnum.italian);
    expect(prefs.fullTextTranslateTo, LangListEnum.german);
    expect(CloudTranslateProvider.autoSelection, isFalse);
    await tester.runAsync(() async {
      // Remove two native overrides and verify the actual web values.
      prefs.setTranslationLanguage(null, source: true);
      prefs.setTranslationLanguage(null, source: false);
      await sync();
      final response = await http.get(
          Uri.parse('$url/api/preferences/values/translation'),
          headers: headers);
      final values =
          jsonDecode(utf8.decode(response.bodyBytes))['values'] as Map;
      expect(values['translateFrom'], isNull);
      expect(values['translateTo'], isNull);
      expect(values['fullTextTranslateTo'], 'de');
      // Remove the other two on the Web and verify the native selectors.
      await preferences(
          {'fullTextTranslateFrom': null, 'fullTextTranslateTo': null});
      await sync();
      expect(prefs.translateFrom, LangListEnum.japanese);
      expect(prefs.translateTo, LangListEnum.english);
      expect(prefs.fullTextTranslateFrom, LangListEnum.german);
      expect(prefs.fullTextTranslateTo, LangListEnum.simplifiedChinese);
      expect(await translateTextOnly('Default'), 'Result 1');
      expect(requests.last, contains('Translate from ja to en-US.'));
      prefs.translateTo = LangListEnum.english;
      expect(await translateTextOnly('Explicit'), 'Result 2');
      expect(requests.last, contains('Translate from ja to en.'));
      prefs.setTranslationLanguage(null, source: false);
      await put('services/config', {
        'selectionTranslate': {'targetLang': 'zh-CN'}
      });
      await sync();
      expect(prefs.translateTo, LangListEnum.simplifiedChinese);
      expect(prefs.fullTextTranslateFrom, LangListEnum.german);
    });
    const text = 'Ferry';
    final scope = CloudTranslateProvider.scope;
    late EpubTranslationSession chapter;

    Future<void> checkPaused(int expectedRequests) async {
      // An already open reader must not fetch replacement text on its own.
      expect(await chapter.translate(text), isNull);
      expect(chapter.refreshSettings(), isTrue);
      expect(chapter.mode, TranslationModeEnum.off);
      expect(requests, hasLength(expectedRequests));
      expect(CloudTranslateProvider.autoSelection, isFalse);
    }

    Future<void> checkPair(int full, int selection) async {
      // Reopen both surfaces so only persistent local hits can bypass the server.
      await tester.runAsync(() async {
        chapter = EpubTranslationSession(5, bookKey: book, cache: cache)
          ..mode = TranslationModeEnum.bilingual;
        expect(await chapter.translate(text), 'Result $full');
        expect(await chapter.translate(text), 'Result $full');
      });
      final state = GlobalKey<TranslationMenuState>();
      await tester.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
              body: TranslationMenu(
                  key: state,
                  content: text,
                  bookId: 5,
                  mode: SelectionMode.translate,
                  onCollapse: () {}))));
      await tester.pump(const Duration(milliseconds: 300));
      for (var i = 0;
          i < 250 && state.currentState!.completedResult == null;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 25));
      }
      expect(state.currentState!.completedResult, 'Result $selection');
      expect(requests, hasLength(selection));
      expect(CloudTranslateProvider.scope, scope);
      await tester.pumpWidget(const SizedBox());
    }

    await checkPair(3, 4);
    expect(requests[2], contains('Translate from de to zh-CN.'));
    expect(requests[3], contains('Translate from ja to zh-CN.'));
    expect(requests.last, contains('First style'));
    await tester.runAsync(() async {
      expect((await cache.usage())[readingDigest(book)]?.translations, 2);
      await cache.close();
    });
    prefs.saveCloudSyncEnabled(false);
    await checkPair(3, 4);
    prefs.saveCloudSyncEnabled(true);
    await tester.runAsync(() async {
      await preferences({'translationRequirements': 'Second style'});
      await sync();
      await checkPaused(4);
    });
    await checkPair(5, 6);
    expect(requests[4], contains('Second style'));
    expect(requests[5], contains('Second style'));
    await tester.runAsync(() async {
      await put('reading-data/glossaries/${Uri.encodeComponent('$book.en')}', {
        'data': {
          'terms': {'Ferry': 'Other language'}
        }
      });
      await sync();
      expect(chapter.refreshSettings(), isFalse);
    });
    await checkPair(5, 6);
    await tester.runAsync(() async {
      await put('reading-data/glossaries/${Uri.encodeComponent(book)}', {
        'data': {
          'terms': {'Ferry': 'River crossing'}
        }
      });
      await sync();
      await checkPaused(6);
    });
    await checkPair(7, 8);
    expect(requests[6], contains('River crossing'));
    expect(requests[7], contains('River crossing'));
    expect(requests.last, isNot(contains('Other language')));
    await checkPair(7, 8);
  }, timeout: const Timeout(Duration(minutes: 4)));
}
