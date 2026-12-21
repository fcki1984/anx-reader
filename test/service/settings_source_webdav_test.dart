import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/source_webdav_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;

  const source = SettingsSource.path;
  const root = 'anx/sync_v2/devices';
  const styles = {'phone': 'slide', 'pc': 'scroll', 'pad': 'none'};
  late final prefs = Prefs();
  final clients = <String, WebdavClient>{};
  final devices = <String, SharedPreferences>{};
  final stores = <String, SyncMetaStore>{};
  late SourceWebDavServer dav;

  setUp(() async {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
    dav = await SourceWebDavServer.start();
    addTearDown(dav.close);
    final dir = await Directory.systemTemp.createTemp('source_webdav_');
    addTearDown(() async {
      SyncClientFactory.resetCurrentClient();
      for (final client in clients.values) {
        client.close();
      }
      for (final store in stores.values) {
        await store.close();
      }
      devices.clear();
      stores.clear();
      clients.clear();
      await dir.delete(recursive: true);
    });
    for (final id in styles.keys) {
      final client = clients[id] =
          WebdavClient(url: dav.url, username: 'test', password: 'offline');
      SharedPreferences.setMockInitialValues({});
      await prefs.initPrefs();
      prefs.setSyncInfo(SyncProtocol.webdav, client.config);
      prefs.saveWebdavStatus(true);
      prefs.syncV2Enabled = true;
      prefs.syncGeneralSettings = true;
      prefs.syncAppearanceSettings = true;
      devices[id] = prefs.prefs;
      await prefs.prefs.setString('pageTurnStyle', styles[id]!);
      final meta = stores[id] = SyncMetaStore(
        dbPathOverride: '${dir.path}/$id.db',
        accountScope: prefs.syncAccountScope,
      );
      await meta.setKv('device_id', id);
      await meta.setDeviceName('name-$id');
    }
  });

  void use(String id) => prefs.prefs = devices[id]!;
  String? style(String id) => devices[id]!.getString('pageTurnStyle');
  List<DavRequest> writes() =>
      dav.requests.where((r) => r.path == source && r.method == 'PUT').toList();

  Future<SettingsSourceView> preview(String id) {
    use(id);
    return SettingsSource.preview(clients[id]!, stores[id]!);
  }

  Future<void> choose(String id, String? owner,
      {SettingsSourceView? shown}) async {
    use(id);
    await SettingsSource.choose(
        clients[id]!, stores[id]!, shown ?? await preview(id),
        sourceId: owner, paused: {});
  }

  Future<void> sync(String id) async {
    use(id);
    final client = clients[id]!;
    await client.mkdirAll('$root/$id');
    final hash = await SyncOptionalModules.syncSettings(
      client: client,
      metaStore: stores[id]!,
      clock: HlcClock(nodeId: id),
      localDeviceId: id,
      remoteDeviceIds: styles.keys.where((e) => e != id).toList(),
      syncGeneral: prefs.syncGeneralSettings,
      syncAppearance: prefs.syncAppearanceSettings,
      syncApiKeys: prefs.syncAiApiKeys,
    );
    // Discovery reads the manifest published by the engine after syncSettings.
    await client.writeBytesAtomic(
        '$root/$id/manifest.json',
        Uint8List.fromList(utf8.encode(jsonEncode({
          'deviceId': id,
          'deviceName': 'name-$id',
          'settingsHash': hash,
        }))));
  }

  // The competing device runs while the caller is blocked on HTTP. Switch
  // back to the caller's independent local preferences before replying.
  Future<void> winRace(String winner, String caller) async {
    try {
      await choose(winner, winner);
    } finally {
      use(caller);
    }
  }

  test(
      'a remote candidate is previewed without writes, then three devices follow a switch',
      () async {
    await sync('phone');
    dav.requests.clear();
    final shown = await preview('pc');
    expect(shown.devices.map((d) => d.id), ['pc', 'phone']);
    expect(shown.devices.last.uploadedAt, isNotNull);
    expect(shown.devices.last.values['pageTurnStyle']['value'], 'slide');
    expect(style('pc'), 'scroll');
    expect(dav.requests.map((r) => r.method).toSet(), {'PROPFIND', 'GET'});

    await choose('pc', 'phone', shown: shown);
    expect(writes().single.noneMatch, '*');
    expect(writes().single.match, isNull);
    await sync('pc');
    await sync('pad');
    expect(style('pc'), 'slide');
    expect(style('pad'), 'slide');
    expect(dav.document('$root/pc/settings.json')['entries'], isEmpty);

    final stale = await preview('phone');
    await devices['pad']!.setString('pageTurnStyle', 'none');
    await choose('pad', 'pad');
    expect(writes().last.match, stale.revision);
    expect(writes().last.noneMatch, isNull);
    await expectLater(choose('phone', null, shown: stale),
        throwsA(isA<SyncPreconditionFailedException>()));
    await devices['phone']!.setString('pageTurnStyle', 'scroll');
    await sync('phone');
    await sync('pc');
    expect(style('phone'), 'none');
    expect(style('pc'), 'none');
    expect(dav.document('$root/phone/settings.json')['entries'], isEmpty);
    expect(writes(), hasLength(2));
    expect(dav.document(source)['deviceId'], 'pad');

    final pad = await preview('pc');
    await devices['pad']!.setString('pageTurnStyle', 'scroll');
    await sync('pad');
    expect(writes().last.match, pad.revision);
    await sync('pc');
    expect(style('pc'), 'scroll');
    final latest = await preview('pc');
    await choose('pc', null, shown: latest);
    expect(writes().last.match, latest.revision);
    expect(dav.document(source)['deviceId'], isNull);
    expect(dav.files.keys.where((k) => k.contains('/.')), isEmpty);
  });

  for (final create in [true, false]) {
    test(
        '${create ? "If-None-Match" : "If-Match"} 412 reloads the winner and never retries unconditionally',
        () async {
      if (!create) await choose('phone', 'phone');
      final shown = await preview('pc');
      dav.requests.clear();
      dav.beforeSourcePut = () => winRace('pad', 'pc');
      await expectLater(choose('pc', 'pc', shown: shown),
          throwsA(isA<SyncPreconditionFailedException>()));
      final attempts = writes();
      expect(attempts.map((r) => r.status), [create ? 201 : 204, 412]);
      for (final attempt in attempts) {
        expect(attempt.match, shown.revision);
        expect(attempt.noneMatch, create ? '*' : null);
      }
      final afterConflict =
          dav.requests.skip(dav.requests.indexOf(attempts.last) + 1);
      expect(afterConflict.where((r) => r.path == source).map((r) => r.method),
          containsAllInOrder(['GET', 'PROPFIND', 'GET']));
      expect(await SettingsSource.cachedName(stores['pc']!), 'name-pad');
      expect(dav.document(source)['deviceId'], 'pad');
      expect(style('pc'), 'scroll');
      await sync('pc');
      expect(style('pc'), 'none');
      expect(writes(), hasLength(2));
    });
  }

  test(
      'a change between GET and PROPFIND cannot pair old values with a new ETag',
      () async {
    await choose('phone', 'phone');
    dav.beforeSourceProps = () => winRace('pad', 'pc');
    await expectLater(
        preview('pc'), throwsA(isA<SyncPreconditionFailedException>()));
    expect(style('pc'), 'scroll');
    expect((await preview('pc')).sourceId, 'pad');
  });

  test('a candidate must still match its remote snapshot at confirmation',
      () async {
    await sync('phone');
    final old = await preview('pc');
    await devices['phone']!.setString('pageTurnStyle', 'none');
    await sync('phone');
    dav.requests.clear();
    await expectLater(choose('pc', 'phone', shown: old),
        throwsA(isA<SyncPreconditionFailedException>()));
    expect(dav.requests.map((r) => r.method).toSet(), {'GET', 'PROPFIND'});
    expect(dav.files.containsKey(source), isFalse);
    expect(style('pc'), 'scroll');
    final fresh = await preview('pc');
    expect(fresh.devices.last.values['pageTurnStyle']['value'], 'none');
    await choose('pc', 'phone', shown: fresh);
    await sync('pc');
    expect(style('pc'), 'none');
  });

  test('a former owner publishing late cannot replace a new source', () async {
    await choose('phone', 'phone');
    await devices['phone']!.setString('pageTurnStyle', 'scroll');
    dav.beforeSourcePut = () => winRace('pad', 'phone');
    await expectLater(
        sync('phone'), throwsA(isA<SyncPreconditionFailedException>()));
    expect(writes().map((r) => r.status), [201, 204, 412]);
    expect(dav.document(source)['deviceId'], 'pad');
    expect(dav.files, isNot(contains('$root/phone/settings.json')));
    await sync('phone');
    expect(style('phone'), 'none');
    expect(writes(), hasLength(3));
  });

  for (final mode in DavMode.values.where((m) => m != DavMode.normal)) {
    test('$mode refuses the initial choice without creating a source',
        () async {
      dav.mode = mode;
      await expectLater(choose('phone', 'phone'), throwsUnsupportedError);
      expect(writes(), isEmpty);
      expect(dav.files, isEmpty);
      expect(await SettingsSource.cachedName(stores['phone']!), isNull);
    });
  }

  test('a previously selected source without a strong ETag is never applied',
      () async {
    await choose('phone', 'phone');
    final original = dav.files[source]!;
    dav.requests.clear();
    for (final mode in [DavMode.noTag, DavMode.weakTag]) {
      dav.mode = mode;
      await expectLater(sync('pc'), throwsUnsupportedError);
      await expectLater(preview('pc'), throwsUnsupportedError);
      expect(style('pc'), 'scroll');
      expect(await SettingsSource.cachedName(stores['pc']!), isNull);
    }
    expect(dav.files, {source: original});
    expect(writes(), isEmpty);
    dav.mode = DavMode.normal;
    await sync('pc');
    expect(style('pc'), 'slide');
  });

  test('a new connection must verify conditional writes before publishing',
      () async {
    await choose('pc', 'pc');
    final original = dav.files[source]!;
    clients['pc']!.close();
    clients['pc'] =
        WebdavClient(url: dav.url, username: 'test', password: 'offline');
    await devices['pc']!.setString('pageTurnStyle', 'none');
    dav.requests.clear();
    dav.mode = DavMode.ignoreUpdate;
    await expectLater(sync('pc'), throwsUnsupportedError);
    expect(writes(), isEmpty);
    expect(dav.files, {source: original});
    dav.mode = DavMode.normal;
    await sync('pc');
    expect(writes().single.match, isNotNull);
    await sync('pad');
    expect(style('pad'), 'none');
  });

  test('a failed release invalidates the previous capability check', () async {
    await choose('phone', 'phone');
    final original = dav.files[source]!;
    dav.requests.clear();
    dav.mode = DavMode.ignoreUpdate;
    await expectLater(choose('phone', null), throwsUnsupportedError);
    await expectLater(choose('pc', 'pc'), throwsUnsupportedError);
    expect(writes(), isEmpty);
    expect(dav.files, {source: original});
    await devices['phone']!.setString('pageTurnStyle', 'none');
    await expectLater(sync('phone'), throwsUnsupportedError);
    expect(writes(), isEmpty);
    expect(dav.files, {source: original});
    dav.mode = DavMode.normal;
    await sync('phone');
    await sync('pc');
    expect(style('pc'), 'none');
  });
}
