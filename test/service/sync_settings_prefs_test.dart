import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _WebDav implements SyncClientBase {
  final files = <String, Uint8List>{};
  bool offline = false;
  bool failUpload = false;

  @override
  Future<Uint8List?> readBytes(String remotePath) async {
    if (offline) throw const SocketException('offline');
    return files[remotePath];
  }

  @override
  Future<Never?> writeBytesAtomic(String path, Uint8List data,
      {CancelToken? cancelToken}) async {
    if (failUpload) throw const SocketException('disconnected during upload');
    files[path] = data;
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  String payload(String device) =>
      utf8.decode(files['anx/sync_v2/devices/$device/settings.json']!);
}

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

  late _WebDav server;
  late Map<String, SyncMetaStore> stores;
  late Map<String, SharedPreferences> devices;
  var now = 100;

  setUp(() async {
    server = _WebDav();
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

  test('real flat Prefs round trip routes, reset and cached edits without keys',
      () async {
    final a = devices['a']!;
    final b = devices['b']!;
    const route = '{"providerId":"custom","model":"small"}';
    await a.setString('aiRoute_translate', route);
    await a.setString('aiEffort_translate', 'low');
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

  test('first sync preserves existing local credentials', () async {
    await devices['a']!.setString('aiProviders', _providers('a-secret'));
    await devices['b']!.setString('aiProviders', _providers('b-secret'));
    await sync('a', keys: true);
    await sync('b', keys: true);
    expect(devices['b']!.getString('aiProviders'), _providers('b-secret'));
    expect(server.payload('b'), isNot(contains('a-secret')));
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
