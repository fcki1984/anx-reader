import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/translation_mode.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/reading_cache.dart' show readingDigest;
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/translate/epub_translation.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'native service consent interoperates with the Anx Cloud routes and loopback providers',
      () async {
    final root = await Directory.systemTemp.createTemp('service-profile-');
    addTearDown(() => root.delete(recursive: true));
    final (cloud, url) = await startCloudTestServer(root, 'cloud');
    addTearDown(() => stopCloudTestServer(cloud));
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final routes = <String>[];
    final base = 'http://127.0.0.1:${upstream.port}';
    upstream.listen((req) async {
      final route = req.uri.path;
      routes.add(route);
      final body = jsonDecode(await utf8.decoder.bind(req).join());
      expect(req.headers.value('authorization'), 'Bearer mock-only');
      expect(req.headers.value('x-anx-library'), isNull);
      req.response.headers.contentType = ContentType.json;
      switch (route) {
        case '/search':
          expect(body['query'], 'lookup');
          req.response.write(
              '{"results":[{"title":"Test","content":"excerpt","url":"https://example.invalid/"}]}');
        case '/translate':
          expect(body['targetLang'], 'de');
          req.response.write(jsonEncode({
            'translations': [for (final _ in body['texts'] as List) 'Wort']
          }));
        case '/v1/audio/speech':
          expect(body['voice'], 'nova');
          expect(body['model'], 'tts-1');
          req.response.headers.contentType = ContentType('audio', 'mpeg');
          req.response.add([73, 68, 51, 0]);
        case '/v1/chat/completions':
          expect(body['model'], 'reader');
          req.response.write('{"result":"from mock"}');
        default:
          req.response.statusCode = 404;
      }
      await req.response.close();
    });
    final login = await CloudSyncClient.loginDevice(
        url: url,
        password: cloudTestPassword,
        deviceId: 'phone'.padRight(36, '1'),
        deviceName: 'phone',
        platform: 'android',
        useCertificateTrust: false);
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(login.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });

    Future<void> put(Map<String, dynamic> patch) async {
      final response = await http.put(Uri.parse('$url/api/services/config'),
          headers: {
            'Authorization': 'Bearer ${login.token}',
            'X-Anx-Library': login.libraryId,
            'X-Anx-Generation': login.generation,
            'Content-Type': 'application/json'
          },
          body: jsonEncode(patch));
      expect(response.statusCode, 200, reason: response.body);
      expect(response.body, isNot(contains('mock-only')));
    }

    await put({
      'ai': {
        'activeProviderId': 'p',
        'providers': [
          {
            'id': 'p',
            'model': 'reader',
            'protocol': 'openai',
            'baseUrl': '$base/v1',
            'primaryEnabled': false,
            'apiKeys': [
              {'id': 'more', 'key': 'mock-only', 'enabled': true}
            ]
          },
          {
            'id': 'off',
            'model': 'reader',
            'protocol': 'openai',
            'baseUrl': '$base/v1',
            'primaryEnabled': false,
            'apiKey': 'mock-only'
          },
        ]
      },
      'search': {'baseUrl': '$base/search', 'apiKey': 'mock-only'},
      'translate': {
        'provider': 'custom',
        'baseUrl': '$base/translate',
        'apiKey': 'mock-only',
        'targetLang': 'zh-CN'
      },
      'tts': {
        'engine': 'openai',
        'baseUrl': '$base/v1',
        'apiKey': 'mock-only',
        'voice': 'nova',
        'speed': 1.3,
        'model': 'tts-1'
      },
    });
    final prefs = Prefs();
    prefs.translateService = TranslateService.bingWeb;
    prefs.translateFrom = LangListEnum.english;
    prefs.translateTo = LangListEnum.german;
    prefs.fullTextTranslateFrom = LangListEnum.english;
    prefs.fullTextTranslateTo = LangListEnum.german;
    prefs.autoTranslateSelection = true;
    prefs.setBookTranslationMode(11, TranslationModeEnum.sentence);
    await TavilySettings(
            enabled: true, url: '$base/local', apiKey: 'device-only')
        .save();
    final chat = SessionTools('example');
    await chat.setWeb(true);
    expect(chat.web, isTrue);
    final oldTool = TavilySearchTool();
    final preview = await CloudServiceProfile.preview();
    expect(preview.group('ai')!['providers'], hasLength(1));
    expect(routes, isEmpty);
    await CloudServiceProfile.confirm(
        preview, {'ai', 'translate', 'search', 'tts'});
    expect(routes, isEmpty);
    final response = await CloudServiceProfile.client('ai').forward(
        '/api/services/model/p',
        Stream.value(utf8.encode('{"model":"reader","messages":[]}')), {
      'x-anx-protocol': 'openai',
      'x-anx-stream': '0',
      'x-anx-model': base64Url.encode(utf8.encode('reader'))
    });
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.stream.bytesToString())['result'],
        'from mock');
    final search = CloudServiceProfile.client('search');
    final hits = await search.post('/api/services/search', {'query': 'lookup'});
    expect(hits['results'][0]['content'], 'excerpt');
    final audio = await CloudServiceProfile.client('tts')
        .bytes('/api/tts/synthesize', {'text': 'read'});
    expect(audio, [73, 68, 51, 0]);
    final translate = CloudServiceProfile.client('translate');
    final data = await translate.post('/api/translate', {
      'texts': ['word'],
      'provider': 'custom',
      'bookKey': 'b',
      'sourceLang': 'en',
      'targetLang': 'de'
    });
    expect(data['translations'], ['Wort']);
    // The device's old auto-send, local web permission and system voice
    // are not credentials or permission to call the newly selected endpoints.
    expect(CloudTranslateProvider.autoSelection, isFalse);
    expect(TtsFactory().current, isA<SystemTts>());
    expect(TavilySettings.load().available, isFalse);
    expect(chat.web, isFalse);
    await expectLater(oldTool.run({'query': 'lookup'}), throwsStateError);
    final displayKey = 'localEpubTranslation.${readingDigest('book-11')}';
    await prefs.prefs.setString(
        displayKey,
        jsonEncode({
          'mode': 'translation-only',
          'stacked': true,
          'aiOn': true,
          'resume': 'automatic',
          'scope': 'previous-local-consent'
        }));
    final book = EpubTranslationSession(11, bookKey: 'book-11');
    expect(book.preferred, TranslationModeEnum.translationOnly);
    expect(book.stacked, isTrue);
    expect(book.resume, TranslationResume.manual);
    expect(book.active, isFalse);
    expect(await book.translate('not sent'), isNull);
    expect(routes,
        ['/v1/chat/completions', '/search', '/v1/audio/speech', '/translate']);
    routes.clear();
    await CloudTranslateProvider.setAutoSelection(true);
    expect(CloudTranslateProvider.autoSelection, isTrue);
    expect(await translateTextOnly('selection'), 'Wort');
    book.mode = TranslationModeEnum.parallel;
    expect(jsonDecode(prefs.prefs.getString(displayKey)!), {
      'mode': 'parallel',
      'stacked': true,
      'aiOn': true,
      'resume': 'automatic',
      'scope': 'previous-local-consent'
    });
    expect(await book.translateParallel(['One.', 'Two.']), ['Wort', 'Wort']);
    expect(EpubTranslationSession(11, bookKey: 'book-11').active, isFalse);
    await CloudTtsProvider.select('cloud');
    final engine = TtsFactory().current as OnlineTts;
    expect(engine.backend, isA<CloudTtsProvider>());
    expect(engine.rate, 1.3);
    engine.rate = 1.2;
    expect(prefs.ttsRate, isNot(1.2));
    expect(await engine.backend.speak('read this', 'device-voice', 1.2, 1),
        [73, 68, 51, 0]);
    expect(prefs.ttsService, 'system');
    final settings = TavilySettings.load();
    expect(
        await TavilySettings(
                enabled: true,
                url: settings.url,
                cloudScope: settings.cloudScope,
                cloudHasKey: settings.cloudHasKey)
            .save(),
        isTrue);
    expect(chat.web, isFalse);
    await chat.setWeb(true);
    expect(chat.web, isTrue);
    expect(SessionTools('other').web, isFalse);
    final web = TavilySearchTool();
    await expectLater(
        web.run({'query': 'email@example.invalid'}), throwsFormatException);
    final found = await web.run({'query': 'lookup'});
    expect(found['results'][0]['snippet'], 'excerpt');
    expect(routes, ['/translate', '/translate', '/v1/audio/speech', '/search']);
    routes.clear();
    final backup = await prefs.buildPrefsBackupMap();
    expect(backup.keys.where((key) => key.startsWith('localSyncAccount.')),
        isEmpty);
    Future<void> blocked() async {
      await expectLater(
          translateTextOnly('not sent'), throwsA(isA<CloudServiceException>()));
      await expectLater(() => engine.backend.speak('not sent', null, 1, 1),
          throwsA(isA<CloudServiceException>()));
      if (CloudServiceProfile.connected) {
        await expectLater(web.run({'query': 'lookup'}),
            throwsA(isA<CloudServiceException>()));
      } else {
        expect(chat.web, isFalse);
        await expectLater(web.run({'query': 'lookup'}), throwsStateError);
      }
      expect(routes, isEmpty);
    }

    prefs.saveCloudSyncEnabled(false);
    await blocked();
    prefs.saveCloudSyncEnabled(true);
    await put({
      'search': {'baseUrl': '$base/new-search'},
      'translate': {'baseUrl': '$base/new-translate'},
      'tts': {'voice': 'different'}
    });
    await blocked();
    await expectLater(search.post('/api/services/search', {'query': 'lookup'}),
        throwsA(isA<CloudServiceException>()));
    expect(routes, isEmpty);
    await CloudServiceProfile.confirm(
        await CloudServiceProfile.preview(), {'translate', 'search', 'tts'});
    expect(CloudTranslateProvider.autoSelection, isFalse);
    expect(TavilySettings.load().available, isFalse);
    expect(chat.web, isFalse);
    await expectLater(web.run({'query': 'lookup'}), throwsStateError);
    for (final group in ['translate', 'tts', 'search']) {
      await CloudServiceProfile.disable(group);
    }
    expect(book.refreshSettings(), isTrue);
    expect(book.running, isFalse);
    expect(await book.translate('held after switching'), isNull);
    expect(CloudTranslateProvider.autoSelection, isTrue);
    expect(TtsFactory().current, isA<SystemTts>());
    expect(TavilySettings.load().apiKey, 'device-only');
    expect(prefs.translateService, TranslateService.bingWeb);
    expect(routes, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
