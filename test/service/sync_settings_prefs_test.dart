import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

String _providers(String token) => jsonEncode([
      {
        'id': 'custom',
        'title': 'Custom',
        'url': 'https://example.invalid',
        'protocol': 'openai',
        'model': 'one',
        'apiKeys': [
          if (token.isNotEmpty) {'id': 'key', 'key': token},
        ],
      }
    ]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  late SettingsWebDav server;
  late Map<String, SyncMetaStore> stores;
  late Map<String, SharedPreferences> devices;
  var now = 100;

  setUp(() async {
    server = SettingsWebDav();
    final dir = await Directory.systemTemp.createTemp('sync_settings');
    devices = {};
    stores = {};
    for (final id in ['a', 'b']) {
      stores[id] = SyncMetaStore(dbPathOverride: '${dir.path}/$id.db');
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      devices[id] = Prefs().prefs;
    }
    addTearDown(() async {
      for (final store in stores.values) {
        await store.close();
      }
      await dir.delete(recursive: true);
    });
  });

  Future<String?> sync(String id, {bool keys = false, bool general = true}) {
    Prefs().prefs = devices[id]!;
    return SyncOptionalModules.syncSettings(
      client: server,
      metaStore: stores[id]!,
      clock: HlcClock(nodeId: id, nowMs: () => now++),
      localDeviceId: id,
      remoteDeviceIds: devices.keys.toList(),
      syncGeneral: general,
      syncApiKeys: keys,
      syncAppearance: true,
    );
  }

  Map<String, dynamic> entries(String id) =>
      jsonDecode(server.payload(id))['entries'] as Map<String, dynamic>;

  Future<void> legacyWrite(String id, Map<String, Object> values) async {
    final snapshot = jsonDecode(server.payload(id));
    for (final item in values.entries) {
      snapshot['entries'][item.key] = {
        'hlc': HlcTimestamp(wallTimeMs: now++, counter: 1, nodeId: id).encode(),
        'entry': {
          'type': switch (item.value) {
            bool _ => 'bool',
            double _ => 'double',
            List<String> _ => 'stringList',
            _ => 'string',
          },
          'value': item.value,
        }
      };
    }
    await server.writeBytesAtomic('anx/sync_v2/devices/$id/settings.json',
        utf8.encode(jsonEncode(snapshot)));
  }

  test(
      'permissions and volume survive old snapshots, retry and both directions',
      () async {
    Map<String, Object> local(bool on) => {
          'aiEnabledTools': <String>[if (on) 'book_content_search'],
          'enabledAiTools': <String>[if (on) 'notes_search'],
          'localChatTools.session': <String>[if (on) '+web' else '-all'],
          'localTavily': jsonEncode({
            'enabled': true,
            'apiKey': 'dummy',
            'url': 'http://127.0.0.1:1',
          }),
          'localChatScene.translate': on,
          'localChatScene.followUpRoute': on ? 'local' : '',
          'localVectorCloud.account': on ? 'local-a' : 'local-b',
          'localVectorCloud.upload': on,
          'ttsVoiceModel_system': on ? 'voiceA' : 'voiceB',
          'ttsVolume': on ? 0.9 : 0.2,
          'isSystemTts': on,
          'onlineTtsService': on ? 'azure' : 'aliyun',
          'autoTranslateSelection': on,
          'bookTranslationModes': on ? '{"5":"bilingual"}' : '{}',
          'translationMode': on ? 'bilingual' : 'off',
        };

    Future<void> setLocal(String id, bool on) async {
      final device = devices[id]!;
      for (final item in local(on).entries) {
        final key = item.key;
        switch (item.value) {
          case bool v:
            await device.setBool(key, v);
          case double v:
            await device.setDouble(key, v);
          case List<String> v:
            await device.setStringList(key, v);
          case String v:
            await device.setString(key, v);
        }
      }
    }

    Future<void> check(String id, bool on, String locale) async {
      final device = devices[id]!;
      expect(device.getString('locale'), locale);
      for (final item in local(on).entries) {
        expect(device.get(item.key), item.value, reason: '$id ${item.key}');
        expect(entries(id), isNot(contains(item.key)));
      }
      final cached =
          jsonDecode((await stores[id]!.getKv('opt_settings_hlc_json'))!);
      expect(cached.keys.toSet().intersection(local(on).keys.toSet()), isEmpty);
      Prefs().prefs = device;
      expect(Prefs().isAiToolEnabled('notes_search'), on);
      expect(SessionTools('session').web, on);
      expect(SessionTools('session').allOff, !on);
      expect(VectorSettings.upload, on);
      expect(Prefs().autoTranslateSelection, on);
    }

    await setLocal('a', true);
    await setLocal('b', false);
    await devices['a']!.setString('locale', 'fr');
    await sync('a', keys: true);
    await sync('b', keys: true);
    await check('a', true, 'fr');
    await check('b', false, 'fr');
    await legacyWrite('a', {...local(true), 'locale': 'de'});
    // Simulate upgrading a device that had already forwarded these keys.
    final cache = {...entries('a'), ...entries('b')};
    await stores['b']!.setKv('opt_settings_hlc_json', jsonEncode(cache));
    server.failUpload = true;
    await expectLater(sync('b', keys: true), throwsA(isA<SocketException>()));
    server.failUpload = false;
    await sync('b', keys: true);
    await check('b', false, 'de');
    await legacyWrite('b', {...local(false), 'locale': 'ja'});
    server.offline = true;
    await expectLater(sync('a', keys: true), throwsA(isA<SocketException>()));
    server.offline = false;
    await sync('a', keys: true);
    await check('a', true, 'ja');
    await sync('b', keys: true);
    await check('b', false, 'ja');
  });

  test('only supported routes and service names cross the boundary', () async {
    const route = '{"providerId":"custom","model":"small"}';
    const invalid = {
      'translateService': 'unknown',
      'fullTextTranslateService': 'bingWeb',
      'ttsService': 'unknown',
      'aiRoute_future': route,
      'aiRoute_followUp': route,
      'aiRoute_chat': '{"providerId":"custom","model":""}',
      'aiRoute_inline': '{"providerId":" ","model":"small"}',
      'translateServiceConfig_deepl': 'malformed',
    };
    final a = devices['a']!;
    final b = devices['b']!;
    for (final item in invalid.entries) {
      await a.setString(item.key, item.value);
    }
    await a.setString('selectedAiService', 'custom');
    await sync('a', keys: true);
    expect(entries('a').keys, ['selectedAiService']);
    await legacyWrite('a', invalid);
    await b.setString('ttsService', 'azure');
    await b.setString('translateService', 'deepl');
    await b.setString('fullTextTranslateService', 'googleApi');
    await sync('b', keys: true);
    expect(Prefs().translateService, TranslateService.deepl);
    expect(Prefs().fullTextTranslateService, TranslateService.googleApi);
    expect(Prefs().ttsService, 'azure');
    expect(Prefs().selectedAiService, 'custom');
    for (final item in invalid.entries) {
      expect(b.get(item.key), isNot(item.value));
    }
    await legacyWrite('a', {
      'translateService': 'microsoft',
      'fullTextTranslateService': 'microsoft',
      'ttsService': 'openai',
      for (final name in ['chat', 'inline', 'translate', 'title', 'ocr'])
        'aiRoute_$name': route,
    });
    await sync('b');
    expect(Prefs().translateService, TranslateService.microsoftApi);
    expect(Prefs().fullTextTranslateService, TranslateService.microsoftApi);
    expect(Prefs().ttsService, 'openai');
    for (final name in ['chat', 'inline', 'translate', 'title', 'ocr']) {
      expect(b.getString('aiRoute_$name'), route);
    }
  });

  test('appearance-only cache cannot overwrite a group on first opt-in',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    await a.setString('selectedAiService', 'B');
    await a.setString('ttsService', 'azure');
    await b.setString('selectedAiService', 'A');
    await b.setString('ttsService', 'system');
    await b.setString('pageTurnStyle', 'slide');
    await sync('b', general: false);
    await sync('a');
    await sync('b', general: false);
    expect(entries('b').keys, ['pageTurnStyle']);
    expect(Prefs().selectedAiService, 'A');
    await sync('b');
    expect(Prefs().selectedAiService, 'B');
    expect(Prefs().ttsService, 'azure');
    await a.setString('selectedAiService', 'C');
    await sync('a');
    await sync('b', general: false);
    expect(Prefs().selectedAiService, 'B');
    await b.setString('selectedAiService', 'offline-only');
    await sync('b', general: false, keys: true);
    expect(entries('b').keys, ['pageTurnStyle']);
    await sync('a');
    expect(Prefs().selectedAiService, 'C');
  });

  test('real flat Prefs round trip routes, reset and cached edits without keys',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    const route = '{"providerId":"custom","model":"small"}';
    await a.setString('aiRoute_translate', route);
    await a.setString('aiEffort_translate', 'low');
    await a.setString('aiEffort_summary', 'medium');
    await a.setString('aiEffort_book', 'high');
    await a.setString('aiEffort_embedding', 'low');
    await a.setString('aiEffort_chat', 'invalid-secret');
    await a.setString('aiTranslateProviderId', 'custom');
    await a.setString('aiVisionProviderId', 'vision');
    await a.setString('readStyle', '{"fontSize":18}');
    await a.setString('pageTurnStyle', 'slide');
    await a.setBool('pageCurlEnabled', true);
    await a.setString('aiProviders', _providers('secret'));
    await a.setString('aiConfig_openai', '{"api_key":"legacy-secret"}');
    await a.setString('translateServiceConfig_other', 'translation-secret');
    await a.setString('aiRoute_invalid', '{"api_key":"invalid-secret"}');
    await b.setString('customStoragePath', 'local');
    await b.setString('aiRoute_translate', '');
    await sync('a');
    expect(server.payload('a'), isNot(contains('secret')));
    server.offline = true;
    await expectLater(sync('b'), throwsA(isA<SocketException>()));
    expect(server.files, hasLength(1));
    server.offline = false;
    await sync('b');
    expect(b.getString('aiRoute_translate'), route);
    expect(b.getString('aiEffort_translate'), 'low');
    expect(b.containsKey('aiEffort_summary'), isFalse);
    expect(a.getString('aiEffort_summary'), 'medium');
    expect(b.getString('aiEffort_book'), 'high');
    expect(b.containsKey('aiEffort_embedding'), isFalse);
    expect(b.getString('readStyle'), '{"fontSize":18}');
    expect(b.getString('pageTurnStyle'), 'slide');
    expect(b.getBool('pageCurlEnabled'), isTrue);
    expect(b.getString('aiTranslateProviderId'), 'custom');
    expect(b.getString('aiVisionProviderId'), 'vision');
    expect(b.getString('customStoragePath'), 'local');
    expect(b.containsKey('aiProviders'), isFalse);
    expect(b.containsKey('entries'), isFalse);
    await b.setString('aiRoute_translate', '');
    await b.setString('aiEffort_translate', '');
    server.failUpload = true;
    await expectLater(sync('b'), throwsA(isA<SocketException>()));
    server.failUpload = false;
    await sync('a');
    expect(a.getString('aiRoute_translate'), route);
    await sync('b');
    await sync('a');
    expect(a.getString('aiRoute_translate'), '');
    expect(a.getString('aiEffort_translate'), '');
    expect(a.getString('aiEffort_book'), 'high');
  });

  test('an old device cannot revive retired tasks or redirect image consent',
      () async {
    const remoteRoute = '{"providerId":"old","model":"old-image"}';
    const localRoute = '{"providerId":"local","model":"local-image"}';
    final a = devices['a']!;
    final b = devices['b']!;
    await a.setString('aiRoute_ocr', remoteRoute);
    await a.setString('aiEffort_ocr', 'high');
    await a.setString('aiPrompt_ocr', 'Original OCR override');
    await b.setString('aiRoute_vision', localRoute);
    await b.setBool('localChatScene.vision', false);
    await sync('a');
    final snapshot = jsonDecode(server.payload('a'));
    final entries = snapshot['entries'] as Map;
    final retired = {
      for (final name in ['summary', 'vision', 'mindmap', 'cards']) ...{
        'aiRoute_$name': remoteRoute,
        'aiEffort_$name': 'medium',
      },
      'aiPrompt_notesDigest': 'old',
      'aiPrompt_mindmap': 'old',
      'aiPrompt_studyCards': 'old',
    };
    for (final e in retired.entries) {
      entries[e.key] = {
        'hlc': entries['aiRoute_ocr']['hlc'],
        'entry': {'type': 'string', 'value': e.value},
      };
    }
    await server.writeBytesAtomic('anx/sync_v2/devices/a/settings.json',
        utf8.encode(jsonEncode(snapshot)));
    await sync('b');
    expect(b.getString('aiRoute_vision'), localRoute);
    expect(b.getBool('localChatScene.vision'), isFalse);
    expect(b.getString('aiRoute_ocr'), remoteRoute);
    expect(b.getString('aiEffort_ocr'), 'high');
    expect(b.getString('aiPrompt_ocr'), 'Original OCR override');
    final synced = jsonDecode(server.payload('b'))['entries'] as Map;
    for (final key in retired.keys) {
      if (key != 'aiRoute_vision') expect(b.containsKey(key), isFalse);
      expect(synced.containsKey(key), isFalse);
    }
  });

  test('credentials bootstrap only with both flags and stay deleted locally',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    await a.setString('aiProviders', _providers('original-secret'));
    await a.setString('aiConfig_openai', '{"api_key":"legacy-secret"}');
    await sync('a', keys: true, general: false);
    expect(server.payload('a'), isNot(contains('secret')));
    await sync('a', keys: true);
    expect(server.payload('a'), contains('original-secret'));
    expect(server.payload('a'), isNot(contains('legacy-secret')));
    await sync('b');
    expect(b.containsKey('aiProviders'), isFalse);
    await sync('b', keys: true);
    expect(b.getString('aiProviders'), _providers('original-secret'));
    await b.setString('aiProviders', _providers(''));
    await sync('b', keys: true);
    await a.setString('aiProviders', _providers('new-secret'));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(b.getString('aiProviders'), _providers(''));
    expect(a.getString('aiProviders'), _providers('new-secret'));
    await sync('a');
    expect(server.payload('a'), isNot(contains('secret')));
  });

  test(
      'removed translation service stays local across offline retry and re-add',
      () async {
    const service = TranslateService.deepl;
    const key = 'translateServiceConfig_deepl';
    final p = Prefs()..prefs = devices['a']!;
    p.addTranslationService(service);
    p.saveTranslateServiceConfig(service, {'api_key': 'old-secret'});
    await sync('a', keys: true);
    await sync('b');
    expect(p.getTranslateServiceConfig(service), isNull);
    await sync('b', keys: true);
    expect(p.getTranslateServiceConfig(service)?['api_key'], 'old-secret');
    await sync('a', keys: true);
    expect(p.removeTranslationService(service), isTrue);
    expect((await p.buildPrefsBackupMap()).toString(),
        isNot(contains('localRemovedTranslationServices')));
    server.offline = true;
    await expectLater(sync('a', keys: true), throwsA(isA<SocketException>()));
    server.offline = false;
    await sync('a', keys: true);
    expect(p.getTranslateServiceConfig(service), isNull);
    expect(p.translationServices, isNot(contains(service)));
    expect(server.payload('a'), isNot(contains(key)));
    await devices['b']!.setString('translateService', service.name);
    await devices['b']!.setString('fullTextTranslateService', service.name);
    await sync('b', keys: true);
    expect(p.getTranslateServiceConfig(service)?['api_key'], 'old-secret');
    await sync('a', keys: true);
    expect(p.getTranslateServiceConfig(service), isNull);
    expect(p.translationServices, isNot(contains(service)));
    p.addTranslationService(service);
    expect(p.removedTranslationServices, isEmpty);
    p.saveTranslateServiceConfig(service, {'api_key': 'new-secret'});
    await sync('a', keys: true);
    expect(p.getTranslateServiceConfig(service)?['api_key'], 'new-secret');
    expect(server.payload('a'), contains('new-secret'));
    await sync('b', keys: true);
    expect(p.getTranslateServiceConfig(service)?['api_key'], 'old-secret');
  });

  test('first sync preserves existing local credentials', () async {
    await devices['a']!.setString('aiProviders', _providers('a-secret'));
    await devices['b']!.setString('aiProviders', _providers('b-secret'));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(devices['b']!.getString('aiProviders'), _providers('b-secret'));
    expect(server.payload('b'), isNot(contains('a-secret')));
  });

  test('old placeholders do not block import or get forwarded', () async {
    final old = [
      for (final service in buildDefaultAiServices())
        service.template.copyWith(isBuiltin: true, enabled: false)
    ];
    await devices['a']!.setString('aiProviders', _providers('remote-key'));
    await devices['b']!.setString('aiProviders', jsonEncode(old));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(loadAiProviders().single.currentApiKey, 'remote-key');
    expect(server.payload('b'), isNot(contains('openrouter')));
    expect(await ProviderSettingsSync.lastCounts(stores['b']!),
        (remote: 1, added: 1));
  });

  test(
      'two populated devices merge missing providers, retry and keep deletions',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    await a.setString('aiProviders', _providers('remote-key'));
    final local = _providers('local-key').replaceAll('custom', 'second');
    await b.setString('aiProviders', local);
    await sync('a', keys: true);
    server.offline = true;
    await expectLater(sync('b', keys: true), throwsA(isA<SocketException>()));
    expect(b.getString('aiProviders'), local);
    server.offline = false;
    await sync('b', keys: true);
    expect(loadAiProviders().map((p) => p.currentApiKey),
        ['local-key', 'remote-key']);
    await sync('a', keys: true);
    expect(loadAiProviders().map((p) => p.currentApiKey),
        ['remote-key', 'local-key']);
    await b.setString('aiProviders', local);
    await sync('b', keys: true);
    await sync('b');
    await sync('b', keys: true);
    expect(b.getString('aiProviders'), local);
    expect(await ProviderSettingsSync.lastCounts(stores['b']!),
        (remote: 2, added: 0));
  });

  test('fill empty slots only at an identical endpoint and protocol', () async {
    final a = devices['a']!;
    final b = devices['b']!;
    await a.setString('aiProviders', _providers('remote-key'));
    await sync('a', keys: true);
    for (final value in [
      _providers('').replaceAll('example.invalid', 'other.invalid'),
      _providers('').replaceAll('openai', 'claude')
    ]) {
      await b.setString('aiProviders', value);
      await sync('b', keys: true);
      expect(b.getString('aiProviders'), value);
    }
    await b.setString('aiProviders', _providers('').replaceAll('one', 'two'));
    await sync('b', keys: true);
    expect(loadAiProviders().single.model, 'two');
    expect(loadAiProviders().single.currentApiKey, 'remote-key');
  });

  test(
      'explicit deletion, corrupt data and removal before opting in are respected',
      () async {
    await devices['a']!.setString('aiProviders', _providers('remote-key'));
    await sync('a', keys: true);
    final b = devices['b']!;
    for (final value in ['[]', 'bad-json']) {
      await b.setString('aiProviders', value);
      await sync('b', keys: true);
      expect(b.getString('aiProviders'), value);
    }
    await b.setStringList(removedProviderKeys, ['custom']);
    await b.setString('aiProviders', _providers(''));
    await sync('b', keys: true);
    expect(loadAiProviders().single.currentApiKey, isNull);
    expect(await Prefs().buildPrefsBackupMap(),
        isNot(contains(removedProviderKeys)));
  });

  test('legacy AI config bootstraps once and cannot replace a migrated list',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    const config = '{"api_key":"legacy-secret"}';
    await a.setString('aiConfig_openai', config);
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(b.getString('aiConfig_openai'), config);
    await b.setString('aiProviders', _providers(''));
    await b.remove('aiConfig_openai');
    await sync('b', keys: true);
    expect(b.containsKey('aiConfig_openai'), isFalse);
    expect(server.payload('b'), isNot(contains('legacy-secret')));
  });
}
