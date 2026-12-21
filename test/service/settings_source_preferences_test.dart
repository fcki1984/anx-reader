import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/source_webdav_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  const root = 'anx/sync_v2/devices/phone';
  const ai = PreferenceGroup.ai;
  const search = PreferenceGroup.search;
  late SourceWebDavServer dav;
  late WebdavClient client;
  late SyncMetaStore store;
  late final prefs = Prefs();

  Future<void> put(String name, Map data) => client.writeBytes(
      '$root/$name.json', Uint8List.fromList(utf8.encode(jsonEncode(data))));
  Future<void> publish(String group, Map<String, dynamic> data,
      {String device = 'phone', String generation = ''}) {
    final clock = HlcClock(nodeId: 'phone');
    return put('preferences-$group', {
      'version': 1,
      'device': device,
      'generation': generation,
      'entries': {
        for (final entry in data.entries)
          entry.key: ThoughtVersions.initial(clock.tick(),
                  entry.value == null ? null : jsonEncode(entry.value))
              .toJson(),
      },
    });
  }

  Future<SettingsSourceView> preview() => SettingsSource.preview(client, store);
  Future<void> choose(SettingsSourceView shown, {String? source = 'phone'}) =>
      SettingsSource.choose(client, store, shown, sourceId: source, paused: {});

  setUp(() async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
    dav = await SourceWebDavServer.start();
    addTearDown(dav.close);
    client = WebdavClient(url: dav.url, username: 'local', password: 'fake');
    addTearDown(client.close);
    final dir = await Directory.systemTemp.createTemp('source-preferences');
    SharedPreferences.setMockInitialValues({});
    await prefs.initPrefs();
    prefs.setSyncInfo(SyncProtocol.webdav, client.config);
    prefs.saveWebdavStatus(true);
    prefs.syncV2Enabled = true;
    store = SyncMetaStore(
        dbPathOverride: '${dir.path}/meta.db',
        accountScope: prefs.syncAccountScope);
    addTearDown(() async {
      await store.close();
      await dir.delete(recursive: true);
    });
    await store.setKv('device_id', 'pc');
    await store.setDeviceName('PC');
    await client.mkdirAll(root);
    await put('settings', {
      'deviceId': 'phone',
      'sourceCapable': true,
      'entries': {
        'aiCustomSystemPrompt': {
          'entry': {'type': 'string', 'value': 'private-legacy'}
        },
        'locale': {
          'entry': {'type': 'string', 'value': 'en'}
        },
      }
    });
    await put('manifest', {
      'deviceId': 'phone',
      'deviceName': 'Phone',
      'settingsHash':
          sha256.convert(dav.files['$root/settings.json']!).toString()
    });
    await publish('ai', {
      'aiCustomSystemPrompt': 'private-remote',
      'enabledAiTools': 'private-tools',
      'aiRoute_chat': null
    });
    await publish('search', {
      'localTavily': {
        'url': 'https://example.invalid/search',
        'apiKey': 'secret'
      }
    });
    await prefs.prefs.setString('aiCustomSystemPrompt', 'private-local');
    dav.requests.clear();
  });

  test(
      'no permission, a revoked permission and a new account all block ownership',
      () async {
    await expectLater(preview(), throwsStateError);
    expect(dav.requests, isEmpty);
    await PreferenceAccess.current().setEnabled(ai, true);
    final shown = await preview();
    expect(() => shown.selectFollowing({search}), throwsStateError);
    await PreferenceAccess.current().setEnabled(ai, false);
    await expectLater(choose(shown), throwsStateError);
    await PreferenceAccess.current().setEnabled(ai, true);
    prefs.setSyncInfo(
        SyncProtocol.webdav, {...client.config, 'username': 'other'});
    await PreferenceAccess.current().setEnabled(ai, true);
    await expectLater(choose(shown), throwsStateError);
    expect(dav.files.containsKey(SettingsSource.path), isFalse);
  });

  test(
      'only new groups enabled, safe preview, selective follow, fresh generation after switching',
      () async {
    await PreferenceAccess.current().setEnabled(ai, true);
    await PreferenceAccess.current().setEnabled(search, true);
    await PreferenceAccess.current().setIncludeServiceKeys(true);
    final shown = await preview();
    expect(shown.allowed, isEmpty);
    expect(shown.followed, {ai, search});
    expect(shown.devices.first.preferenceCounts, {ai: 1});
    expect(shown.devices.last.preferenceCounts, {ai: 1, search: 1});
    expect(shown.devices.last.comparison, {
      search: {
        'localTavily': {'value': 'https://example.invalid'}
      }
    });
    expect(shown.devices.every((device) => device.values.isEmpty), isTrue);
    expect(dav.requests.every((r) => {'PROPFIND', 'GET'}.contains(r.method)),
        isTrue);
    expect(
        dav.requests
            .any((r) => r.path.endsWith('preferences-credentials.json')),
        isFalse);
    shown.selectFollowing({ai});
    await choose(shown);
    final source = dav.document(SettingsSource.path);
    expect(source['values'], isEmpty);
    expect(jsonEncode(source), isNot(contains('private')));
    expect(jsonEncode(source), isNot(contains('secret')));
    expect(prefs.aiCustomSystemPrompt, 'private-local');
    await store.close();
    final pending = await preview();
    expect(pending.sourceId, 'phone');
    expect(pending.followed, {ai});
    expect(pending.devices.last.preferenceCounts, isEmpty);
    await publish('ai', {'aiCustomSystemPrompt': 'new'},
        generation: source['generation']);
    final fresh = await preview();
    expect(fresh.devices.last.preferenceCounts, {ai: 1});
    fresh.selectFollowing({ai, search});
    await choose(fresh);
    expect((await preview()).followed, {ai, search});
    expect(dav.document(SettingsSource.path), source);
  });

  test('preview checks local resources and omits private layout fields',
      () async {
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, true);
    await publish('reading', {
      'readStyle': '{"fontSize":2,"fontFamily":"private-font"}',
      'font': '{"name":"anxFont_abcdefabcdef"}',
      'pageTurnStyle': 'scroll',
      'customCSS': 'p { color: red }'
    });
    final device = (await preview()).devices.last;
    expect(device.unavailable[PreferenceGroup.reading], {'font'});
    expect(device.comparison[PreferenceGroup.reading]!.keys,
        unorderedEquals(['readStyle', 'pageTurnStyle']));
    expect(
        jsonDecode(device.comparison[PreferenceGroup.reading]!['readStyle']
            ['value'])['fontSize'],
        2);
    expect(jsonEncode(device.comparison[PreferenceGroup.reading]!),
        isNot(contains('private-font')));
    expect(jsonEncode(device.comparison[PreferenceGroup.reading]!),
        isNot(contains('abcdef')));
  });

  test('comparison removes URL paths, queries, keys and voice instructions',
      () async {
    const group = PreferenceGroup.narration;
    await PreferenceAccess.current().setEnabled(group, true);
    await publish('narration', {
      'onlineTtsConfig_openai': {
        'url': 'https://example.invalid:8443/private?v=private',
        'key': 'private',
        'instructions': 'private',
        'voice': 'private'
      }
    });
    final device = (await preview()).devices.last;
    expect(device.comparison[group], {
      'onlineTtsConfig_openai': {'value': 'https://example.invalid:8443'}
    });
  });

  test('legacy grants exclude retired or unknown task preferences', () {
    final access = PreferenceAccess.current();
    expect(access.legacyAllows('aiPrompt_unknownTask'), isFalse);
    expect(access.legacyAllows('aiEffort_summary'), isFalse);
    expect(access.legacyAllows('aiPrompt_translate'), isTrue);
    expect(access.legacyAllows('aiEffort_chat'), isTrue);
  });

  test(
      'editing local settings while comparing refuses an outdated follow preview',
      () async {
    await PreferenceAccess.current().setEnabled(PreferenceGroup.reading, true);
    await publish('reading', {'pageTurnStyle': 'slide'});
    await prefs.prefs.setString('pageTurnStyle', 'scroll');
    final shown = await preview();
    await prefs.prefs.setString('pageTurnStyle', 'noAnimation');
    await expectLater(
        choose(shown), throwsA(isA<SyncPreconditionFailedException>()));
    expect(dav.files.containsKey(SettingsSource.path), isFalse);
    expect(prefs.prefs.getString('pageTurnStyle'), 'noAnimation');
    await choose(await preview());
    expect(dav.document(SettingsSource.path)['deviceId'], 'phone');
  });

  test('candidate content drift with identical counts invalidates confirmation',
      () async {
    await PreferenceAccess.current().setEnabled(ai, true);
    final shown = await preview();
    expect(dav.requests.any((r) => r.path.endsWith('preferences-search.json')),
        isFalse);
    await publish('ai', {'aiCustomSystemPrompt': 'different'});
    await expectLater(
        choose(shown), throwsA(isA<SyncPreconditionFailedException>()));
    expect(dav.files.containsKey(SettingsSource.path), isFalse);
    await publish('ai', {'aiCustomSystemPrompt': 'bad'}, device: 'other');
    final bad = await preview();
    expect(bad.devices.last.preferenceCounts, isEmpty);
    await expectLater(
        choose(bad), throwsA(isA<SyncPreconditionFailedException>()));
  });

  test(
      'migrated or explicitly disabled keys cannot re-enter through the legacy source',
      () async {
    prefs.syncGeneralSettings = true;
    prefs.syncAiApiKeys = true;
    await PreferenceAccess.current().setEnabled(ai, false);
    final shown = await preview();
    expect(shown.allowed, isNot(contains(SourceGroup.models)));
    expect(shown.preferenceGroups, isEmpty);
    expect(shown.devices.last.values.keys, ['locale']);
    expect(shown.devices.first.values.containsKey('aiCustomSystemPrompt'),
        isFalse);
    expect(dav.requests.any((r) => r.path.contains('/preferences-')), isFalse);
    await choose(shown);
    expect(dav.document(SettingsSource.path)['values'].keys, ['locale']);
  });

  test(
      'a follower cannot publish for its source, even with an authorized group',
      () async {
    await PreferenceAccess.current().setEnabled(ai, true);
    await choose(await preview());
    final source = await SettingsSource.read(client, store);
    final original = dav.document(SettingsSource.path);
    await expectLater(
        source.publish(client, store, {}, {}, 'PC'), throwsStateError);
    expect(dav.document(SettingsSource.path), original);
    await PreferenceAccess.current().setEnabled(ai, false);
    await expectLater(
        source.publish(client, store, {}, {}, 'PC'), throwsStateError);
  });

  test(
      'a pending conflict does not count as a provided value and a malformed group is isolated',
      () async {
    await PreferenceAccess.current().setEnabled(ai, true);
    await PreferenceAccess.current().setEnabled(search, true);
    final first = ThoughtVersions.initial(
        HlcClock(nodeId: 'a').tick(), jsonEncode('text'));
    final second = ThoughtVersions.initial(HlcClock(nodeId: 'b').tick(), null);
    await put('preferences-ai', {
      'version': 1,
      'device': 'phone',
      'generation': '',
      'entries': {'aiCustomSystemPrompt': first.merge(second).toJson()},
    });
    final view = await preview();
    expect(view.devices.last.preferenceCounts, {search: 1});
    await put('preferences-ai', {
      'version': 1,
      'device': 'phone',
      'generation': '',
      'entries': {
        'aiCustomSystemPrompt': {'heads': 'not-map'}
      },
    });
    expect((await preview()).devices.last.preferenceCounts, {search: 1});
    await choose(view);
    expect(dav.document(SettingsSource.path)['values'], isEmpty);
  });
}
