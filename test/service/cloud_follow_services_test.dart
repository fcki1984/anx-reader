import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/cloud_ai_client.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/translate/cloud_translate.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'Web service changes after first Windows login work on normal sync, '
      'without handing the service keys to the device', () async {
    final root = await Directory.systemTemp.createTemp('follow-services-');
    addTearDown(() => root.delete(recursive: true));
    final (cloud, url) = await startCloudTestServer(root, 'cloud');
    addTearDown(() => stopCloudTestServer(cloud));
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final traffic = <String>[];
    final base = 'http://127.0.0.1:${upstream.port}';
    const secret = 'fixture-remains-at-library';
    upstream.listen((req) async {
      final path = req.uri.path;
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      expect(req.headers.value('authorization'), 'Bearer $secret');
      expect(req.headers.value('x-anx-library'), isNull);
      req.response.headers.contentType = ContentType.json;
      if (path == '/v1/chat/completions') {
        traffic.add(data['model']);
        req.response.write('{"text":"ok"}');
      } else {
        expect(path, anyOf('/selection', '/book'));
        traffic.add(path);
        req.response.write(jsonEncode({
          'translations': [for (final _ in data['texts']) path],
        }));
      }
      await req.response.close();
    });
    Future<CloudSyncClient> login(String platform) async {
      final result = await CloudSyncClient.loginDevice(
        url: url,
        password: cloudTestPassword,
        platform: platform,
        deviceId: platform.padRight(36, '0'),
        deviceName: platform,
        useCertificateTrust: false,
      );
      return CloudSyncClient(
        baseUrl: result.baseUrl,
        token: result.token,
        deviceId: result.deviceId,
        libraryId: result.libraryId,
        generation: result.generation,
        useCertificateTrust: false,
      );
    }

    final pc = await login('windows'), web = await login('web');
    addTearDown(pc.close);
    addTearDown(web.close);
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud(pc.config);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    sqfliteFfiInit();
    final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    addTearDown(db.close);
    final store = SyncMetaStore(
        dbPathOverride: '${root.path}/prefs.db',
        accountScope: LibraryWorkspace.scope);
    await store.setKv('device_id', pc.deviceId);
    addTearDown(store.close);
    Future<List<PreferenceIssue>> sync() async {
      final settings = PreferenceSync(store, PreferenceAccess.current());
      await settings.sync(
          client: pc,
          clock: await store.loadClock(),
          device: pc.deviceId,
          database: db,
          onUploaded: () {},
          onApplied: () {},
          apply: (_, write) => write());
      return settings.pending(
          database: () async => db, guard: (write) => write());
    }

    Future<void> put(Map<String, dynamic> body) async {
      final before = (await pc.pull(since: 0)).latestSeq;
      final response = await http.put(Uri.parse('$url/api/services/config'),
          headers: {
            'Authorization': 'Bearer ${web.token}',
            'X-Anx-Library': web.libraryId,
            'X-Anx-Generation': web.generation,
            'Content-Type': 'application/json'
          },
          body: jsonEncode(body));
      expect(response.statusCode, 200, reason: response.body);
      expect(response.body, isNot(contains(secret)));
      expect((await pc.pull(since: before)).latestSeq, greaterThan(before));
    }

    Map<String, dynamic> models(String name) => {
          'activeProviderId': 'study',
          'providers': [
            {
              'id': 'study',
              'name': 'Study',
              'model': name,
              'models': [name, 'recognize'],
              'protocol': 'openai',
              'baseUrl': '$base/v1',
              'apiKey': secret,
              'modelContextLimits': {name: 65536}
            }
          ],
          'routes': {
            'ocr': {'id': 'study', 'model': 'recognize'}
          },
          'efforts': {'chat': 'medium'},
          'taskDefaults': {
            for (final task in [
              'compression',
              'followUp',
              'memory',
              'bookAgent',
              'webAgent'
            ])
              task: {'id': 'study', 'model': 'recognize', 'effort': 'low'}
          }
        };
    final prefs = Prefs().prefs;
    expect(await sync(), isEmpty);
    expect(CloudAi.active, isFalse);
    expect(
        CloudServiceProfile.groups
            .where((g) => CloudServiceProfile.selected(g) != null),
        isEmpty);
    await prefs.setString('selectedAiService', 'old-provider');
    final stale = jsonEncode({'providerId': 'old-provider', 'model': 'stale'});
    await prefs.setString('aiRoute_ocr', stale);
    await put({
      'ai': models('read'),
      'translate': {
        'provider': 'custom',
        'baseUrl': '$base/book',
        'apiKey': secret
      },
      'selectionTranslate': {
        'provider': 'custom',
        'baseUrl': '$base/selection',
        'apiKey': secret
      },
      'tts': {
        'engine': 'openai',
        'baseUrl': '$base/v1',
        'apiKey': secret,
        'voice': 'nova',
        'model': 'tts-1'
      },
      'search': {'baseUrl': '$base/search', 'apiKey': secret},
      'mineru': {'baseUrl': 'https://mineru.net', 'apiKey': secret},
    });
    expect(await sync(), isEmpty);
    final initialScope = CloudAi.scope;
    for (final g in CloudServiceProfile.groups) {
      expect(CloudServiceProfile.available(g), isTrue, reason: g);
    }
    expect(prefs.getString('aiRoute_ocr'), stale);
    expect(prefs.getString('selectedAiService'), 'old-provider');
    expect(TavilySettings.load().available, isFalse);
    expect(CloudTranslateProvider.autoSelection, isFalse);
    expect(automaticAiTitles, isFalse);
    for (final task in [
      'compression',
      'followUp',
      'memory',
      'bookAgent',
      'webAgent'
    ]) {
      expect(cloudOptionalRoute(task),
          const AiRoute(providerId: 'study', model: 'recognize'));
      expect(cloudOptionalEffort(task), AiReasoningEffort.low);
    }
    expect(CompactionOptions.read().enabled, isNot(true));
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(MemoryBackground.enabled, isFalse);
    expect(SearchAgent.book.provider?.model, 'recognize');
    expect(SearchAgent.web.provider?.model, 'recognize');
    expect(SearchAgent.book.provider?.reasoningEffort, AiReasoningEffort.low);
    expect(SearchAgent.web.provider?.reasoningEffort, AiReasoningEffort.low);
    expect(MemoryBackground.target?.model, 'recognize');
    expect(CompactionOptions.read().model(null)?.model, 'recognize');
    expect(traffic, isEmpty);
    final providers = loadAiProviders();
    final current = resolveAiProvider(providers, AiScenario.chat)!;
    final ocr = resolveAiProvider(providers, AiScenario.ocr)!;
    expect(current.model, 'read');
    expect(ocr.model, 'recognize');
    expect(CloudAi.available(current), isTrue);
    expect(current.apiKeys, isEmpty);
    expect(current.modelContextLimits['read'], 65536);
    expect(getScenarioEffort(AiScenario.chat)?.code, 'medium');
    for (final key in prefs.getKeys()) {
      expect(prefs.get(key).toString(), isNot(contains(secret)), reason: key);
    }
    Future<void> ask(AiScenario scene) async {
      final provider = resolveAiProvider(loadAiProviders(), scene)!;
      final native = CloudAiClient(provider);
      try {
        final response = await native.post(Uri.parse('https://unused.invalid/'),
            body: jsonEncode({'model': provider.model, 'messages': []}));
        expect(response.statusCode, 200, reason: response.body);
        expect(jsonDecode(response.body)['text'], 'ok');
      } finally {
        native.close();
      }
    }

    await ask(AiScenario.chat);
    await ask(AiScenario.ocr);
    for (final full in [false, true]) {
      final translate =
          CloudTranslateProvider(TranslateService.ai, fullText: full);
      expect(
          await translate.translateTextOnly(
              'example', LangListEnum.english, LangListEnum.german),
          full ? '/book' : '/selection');
    }
    expect(traffic, ['read', 'recognize', '/selection', '/book']);
    final translationId = CloudTranslateProvider.scope;
    await CloudTranslateProvider.setAutoSelection(true);
    await put({
      'tts': {'voice': 'other'}
    });
    expect(await sync(), isEmpty);
    expect(CloudAi.scope, initialScope);
    expect(CloudTranslateProvider.scope, translationId);
    expect(CloudTranslateProvider.autoSelection, isTrue);
    expect(CloudServiceProfile.selected('tts')!['voice'], 'other');
    await put({'ai': models('revise')});
    expect(await sync(), isEmpty);
    expect(CloudAi.scope, isNot(initialScope));
    expect(CloudAi.available(current), isFalse);
    await ask(AiScenario.chat);
    expect(traffic.last, 'revise');
    await CloudServiceProfile.disable('ai');
    expect(CloudAi.active, isFalse);
    await put({
      'ai': {...models('review'), 'taskDefaults': {}}
    });
    expect(await sync(), isEmpty);
    expect(CloudServiceProfile.deviceOnly('ai'), isTrue);
    expect(CloudAi.active, isFalse);
    expect(prefs.getString('aiRoute_ocr'), stale);
    expect(prefs.getString('selectedAiService'), 'old-provider');
    await CloudServiceProfile.resume('ai');
    expect(await sync(), isEmpty);
    expect(cloudOptionalRoute('memory'), isNull);
    await ask(AiScenario.chat);
    expect(traffic.last, 'review');
    await put({
      'ai': {
        'providers': [],
        'activeProviderId': '',
        'routes': {'ocr': null}
      }
    });
    await sync();
    expect(CloudServiceProfile.available('ai'), isFalse);
    expect(CloudAi.changed, isTrue);
    expect(CloudAi.active, isTrue,
        reason: 'Never redirect to a dormant local destination');
    expect(traffic,
        ['read', 'recognize', '/selection', '/book', 'revise', 'review']);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
