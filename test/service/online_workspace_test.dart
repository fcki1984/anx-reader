import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_copy.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/webView/library_webview.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

const _next = '__anxLibrary.next';
const _login = {
  'url': 'https://reader.invalid',
  'libraryId': 'shelf',
  'generation': 'first',
  'deviceId': 'phone',
  'token': 'synthetic-new-login',
};
final _scope = LibraryWorkspace.identity(_login)!;

// Use the actual application selector before opening any preferences. Older
// sync-engine tests intentionally omit this call to model a writable replica.
Future<void> _launch({bool retainOldClient = false}) async {
  await DBHelper.close();
  if (!retainOldClient) SyncClientFactory.resetCurrentClient();
  LibraryWorkspace.simulateRestart();
  documentPath = '';
  await LibraryWorkspace.startApplication();
  await Prefs().initPrefs();
  if (LibraryWorkspace.onlineLibrary) {
    await InitializationCheck.init();
  } else {
    await initBasePath();
  }
}

Future<void> _expectLockedReplica() async {
  expect(LibraryWorkspace.onlineLibrary, isTrue);
  expect(Prefs().cloudSyncEnabled, isFalse);
  expect(Prefs().beginDate, isNull);
  expect(SyncClientFactory.currentClient, isNull);
  SyncClientFactory.initializeCurrentClient();
  expect(SyncClientFactory.currentClient, isNull);
  expect(SyncClientFactory.isCurrentClientReady, isFalse);
  await expectLater(DBHelper().database, throwsStateError);
  await expectLater(DBHelper().initDB(), throwsStateError);
  await expectLater(DBHelper.prepareUploadSnapshot(), throwsStateError);
  expect(documentPath, isEmpty);
}

class _Profiles extends InAppWebViewPlatform {
  final host = _Host();
  @override
  PlatformWebViewEnvironment createPlatformWebViewEnvironmentStatic() => host;
}

class _Host extends PlatformWebViewEnvironment {
  _Host()
      : super.implementation(const PlatformWebViewEnvironmentCreationParams());
  final paths = <String?>[];
  @override
  Future<String?> getAvailableVersion(
          {String? browserExecutableFolder}) async =>
      '123.0.0.1';
  @override
  Future<PlatformWebViewEnvironment> create(
      {WebViewEnvironmentSettings? settings}) async {
    paths.add(settings?.userDataFolder);
    return this;
  }

  @override
  Future<void> dispose() async {}
}

Future<Map<String, String>> _hashes(Iterable<Directory> roots) async {
  final hashes = <String, String>{};
  for (final root in roots) {
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        hashes[entity.path] =
            (await sha256.bind(entity.openRead()).first).toString();
      }
    }
  }
  return hashes;
}

void main() {
  test('online login requires a browser-compatible server origin', () {
    for (final address in [
      'https://reader.example.com/',
      'https://reader.example.com:8443',
      'http://localhost:3000',
      'http://[::1]:8123',
      'http://127.0.0.1:8080'
    ]) {
      expect(CloudSyncClient.isOnlineServerUrl(address), isTrue,
          reason: address);
    }
    for (final address in [
      'http://reader.example.com',
      'https://reader.example.com/prefix',
      'https://reader.example.com/#',
      'https://me@reader.example.com',
      '//reader.example.com'
    ]) {
      expect(CloudSyncClient.isOnlineServerUrl(address), isFalse,
          reason: address);
    }
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, documents, temp, cache;
  setUp(() async {
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    root = await Directory.systemTemp.createTemp('online-workspace-');
    documents = await root.createTemp('documents-');
    temp = await root.createTemp('webview-');
    cache = await root.createTemp('cache-');
    testDocumentsPathOverride = documents.path;
    testTempDirOverride = temp;
    testCacheDirOverride = cache;
  });
  tearDown(() async {
    await DBHelper.close();
    SyncClientFactory.resetCurrentClient();
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    documentPath = '';
    testDocumentsPathOverride = null;
    testTempDirOverride = testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test(
      'new installs are offline and only an explicit restart switches libraries',
      () async {
    await _launch();
    expect(LibraryWorkspace.onlineLibrary, isFalse);
    expect(LibraryWorkspace.scope, isNull);
    expect(Prefs().beginDate, isNotNull);
    expect(Prefs().cloudSyncEnabled, isFalse);
    expect(documentPath, documents.path);
    expect((await getAnxTempDir()).path, temp.path);
    await expectLater(LibraryWorkspace.startApplication(), throwsStateError);
    await Prefs().prefs.setString('draft', 'local-only');
    final db = await DBHelper().database;
    await db
        .insert('tb_books', {'title': 'Offline', 'last_read_position': '8'});
    final device = await LibraryWorkspace.deviceId();
    await LibraryWorkspace.scheduleCloud(_login, deviceName: 'Phone');
    expect(LibraryWorkspace.switching, isTrue);
    expect(LibraryWorkspace.onlineLibrary, isFalse);
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect((await db.query('tb_books')).single['last_read_position'], '8');

    await _launch();
    await _expectLockedReplica();
    expect(Prefs().cloudSyncConfig, _login);
    expect(Prefs().prefs.getString('draft'), isNull);
    expect(Prefs().prefs.containsKey('cloudSyncEnabled'), isFalse);
    expect(await LibraryWorkspace.deviceId(), device);
    expect(await LibraryWorkspace.deviceName(_scope), 'Phone');
    expect(LibraryWorkspace.owns(_login), isTrue);
    await LibraryWorkspace.scheduleLocal();
    expect(LibraryWorkspace.onlineLibrary, isTrue);
    expect(LibraryWorkspace.owns(_login), isFalse);
    await expectLater(DBHelper().database, throwsStateError);
    await _launch();
    expect(LibraryWorkspace.onlineLibrary, isFalse);
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect(Prefs().prefs.getString('draft'), 'local-only');
    final reopened = await DBHelper().database;
    expect(
        (await reopened.query('tb_books')).single['last_read_position'], '8');
    expect((await SharedPreferences.getInstance()).containsKey(_next), isFalse);
  });

  test(
      'upgrade keeps a real dirty replica, queue and old credentials untouched',
      () async {
    final overrides = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = overrides);
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <String>[];
    final config = {..._login, 'url': 'http://127.0.0.1:${server.port}'};
    final scope = LibraryWorkspace.identity(config)!;
    final old = {...config, 'deviceId': 'old', 'token': 'synthetic-old'};
    var identity = <String, String>{};
    server.listen((request) async {
      requests.add('${request.method} ${request.uri.path}');
      expect(
          request.headers.value('Authorization'), 'Bearer ${config['token']}');
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(request.uri.path == '/api/auth/me'
          ? {
              'libraryId': 'shelf',
              'generation': 'first',
              'deviceId': 'phone',
              'latestSeq': 25,
              ...identity,
            }
          : {
              'books': [
                {'bookKey': 'live', 'lastReadPosition': '25'}
              ]
            }));
      await request.response.close();
    });

    // Create the pre-upgrade fixture with its old profile and schema. Every
    // restart after this fixture goes through startApplication().
    await LibraryWorkspace.scheduleCloud(old);
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await initBasePath();
    expect(Prefs().cloudSyncEnabled, isTrue);
    await Prefs().prefs.setString('draft', 'never upload this draft');
    await Prefs().prefs.setBool('autoSync', true);
    final db = await DBHelper().database;
    final id = await db.insert('tb_books', {
      'title': 'Stale',
      'file_path': 'file/old.epub',
      'last_read_position': '24',
    });
    await db.insert('tb_notes', {
      'book_id': id,
      'content': 'pending note',
      'type': 'highlight',
    });
    await File(getBasePath('file/old.epub')).writeAsString('old bytes');
    final queue = SyncMetaStore(accountScope: scope);
    await queue.setKv('pending', 'pending local edit');
    await queue.setKv('cloud_last_seq', '24');
    await queue.close();
    await DBHelper.close();
    final oldRoots = [
      for (final dir in [documents, temp, cache])
        Directory(p.join(dir.path, 'anx-cloud', scope)),
    ];
    for (final dir in oldRoots.skip(1)) {
      await dir.create(recursive: true);
      await File(p.join(dir.path, 'same.cache')).writeAsString('legacy');
    }
    final before = await _hashes(oldRoots);
    expect(before.keys.map(p.basename),
        containsAll(['app_database.db', 'sync_meta.db', 'old.epub']));
    final raw = await SharedPreferences.getInstance();
    Map<String, Object?> legacy() => {
          for (final key in raw.getKeys())
            if (key.startsWith('__anxLibrary.$scope.')) key: raw.get(key),
        };
    final oldValues = legacy();
    expect(oldValues['__anxLibrary.$scope.anxCloudInfo'], jsonEncode(old));

    SyncClientFactory.initializeCurrentClient();
    final oldClient = SyncClientFactory.currentClient!;
    expect(oldClient.config, old);
    await _launch(retainOldClient: true);
    await expectLater(oldClient.me(), throwsStateError);
    expect(oldClient.requestCount, 0);
    await _expectLockedReplica();
    expect(LibraryWorkspace.scope, scope);
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect(Prefs().prefs.getKeys(), isEmpty);
    expect(requests, isEmpty);
    await LibraryWorkspace.scheduleCloud(config);
    await _launch();
    await _expectLockedReplica();
    expect(Prefs().cloudSyncConfig, config);
    expect(Prefs().prefs.getString('draft'), isNull);
    expect(Prefs().prefs.getKeys(), isNot(contains('autoSync')));
    expect(jsonEncode(await Prefs().buildLibraryBackupPrefsMap()),
        isNot(contains('synthetic')));
    for (final pair in [
      (documents, await getAnxDocumentsPath()),
      (cache, (await getAnxCacheDir()).path),
      (temp, (await getAnxTempDir()).path),
    ]) {
      expect(pair.$2, p.join(pair.$1.path, 'anx-online', scope));
      expect(await Directory(pair.$2).list().toList(), isEmpty);
    }

    // Even a stale opt-in or an explicit call into the old provider must
    // neither start an event socket nor upload anything during an online visit.
    await Prefs().prefs.setBool('cloudSyncEnabled', true);
    await _expectLockedReplica();
    final container = ProviderContainer();
    try {
      final sync = container.read(syncProvider.notifier);
      await sync.init();
      await sync.startEventStream();
      await sync.syncData(SyncDirection.both, null);
      await sync.syncData(SyncDirection.upload, null,
          trigger: SyncTrigger.manual);
      expect(container.read(syncProvider).isSyncing, isFalse);
      expect(sync.lastCloudResult, isNull);
    } finally {
      container.dispose();
    }
    expect(requests, isEmpty);
    final selected = Prefs().cloudSyncConfig;
    final client = CloudSyncClient(
      baseUrl: selected['url'],
      deviceId: selected['deviceId'],
      token: selected['token'],
      libraryId: selected['libraryId'],
      generation: selected['generation'],
      isCurrent: () => LibraryWorkspace.owns(selected),
      useCertificateTrust: false,
    );
    addTearDown(client.close);
    final connection = OnlineConnection(client, refresh: (seq, current) async {
      final live = await client.listBooks();
      expect(live.single.record.lastReadPosition, '25');
      expect(seq, 25);
      expect(current(), isTrue);
    });
    addTearDown(connection.dispose);
    expect(await connection.connect(), isTrue);
    connection.disconnect();
    expect(await connection.connect(), isTrue);
    expect(requests, [
      for (var i = 0; i < 2; i++) ...['GET /api/auth/me', 'GET /api/books'],
    ]);
    connection.dispose();
    for (final field in ['deviceId', 'generation']) {
      identity = {field: 'replaced'};
      requests.clear();
      final rejected = OnlineConnection(client, refresh: (_, __) async {
        await client.listBooks();
      });
      addTearDown(rejected.dispose);
      expect(await rejected.connect(), isFalse);
      expect(rejected.state, OnlineConnectionState.revoked);
      expect(await rejected.connect(), isFalse);
      expect(requests, ['GET /api/auth/me']);
      await _expectLockedReplica();
    }
    await Prefs().clearCloudSyncSession();
    await Prefs().prefs.clear();
    await LibraryWorkspace.scheduleLocal();
    await _launch();
    expect(Prefs().cloudSyncConfig, isEmpty);
    expect(legacy(), oldValues);
    expect(await _hashes(oldRoots), before);
  });

  test(
      'a malformed replacement cannot overwrite the selected login or device name',
      () async {
    await _launch();
    await LibraryWorkspace.scheduleCloud(_login, deviceName: 'Phone');
    await _launch();
    final raw = await SharedPreferences.getInstance();
    Map<String, Object?> saved() =>
        {for (final key in raw.getKeys()) key: raw.get(key)};
    final before = saved();
    for (final key in _login.keys) {
      for (final bad in <Object?>[null, '   ', 42, true]) {
        await expectLater(
            LibraryWorkspace.scheduleCloud(
                <String, dynamic>{..._login, key: bad},
                deviceName: 'Replacement'),
            throwsFormatException,
            reason: 'invalid $key');
        expect(LibraryWorkspace.switching, isFalse);
        expect(saved(), before);
      }
    }
    await _launch();
    expect(Prefs().cloudSyncConfig, _login);
    expect(await LibraryWorkspace.deviceName(_scope), 'Phone');
  });

  test(
      'a corrupt or mistyped selector stays locked until a deliberate local choice',
      () async {
    for (final damaged in <Object>[
      '',
      '../shelf',
      'f' * 63,
      'F' * 64,
      42,
      true
    ]) {
      SharedPreferences.setMockInitialValues({
        _next: damaged,
        'draft': 'local',
        'anxCloudInfo': jsonEncode(_login),
        '__anxLibrary.online.$_scope.anxCloudInfo': jsonEncode(_login),
      });
      await _launch();
      await _expectLockedReplica();
      expect(LibraryWorkspace.owns(_login), isFalse);
      expect(Prefs().cloudSyncConfig, isEmpty);
      expect(Prefs().prefs.containsKey('draft'), isFalse);
      expect((await SharedPreferences.getInstance()).get(_next), damaged);
      await LibraryWorkspace.scheduleLocal();
      await _launch();
      expect(LibraryWorkspace.onlineLibrary, isFalse);
      expect(Prefs().prefs.getString('draft'), 'local');
    }
  });

  test('unusable online login records cannot select local or old credentials',
      () async {
    for (final value in <Object?>[null, 8, '{', '[]', 'null', 'true']) {
      SharedPreferences.setMockInitialValues({
        _next: _scope,
        'anxCloudInfo': jsonEncode(_login),
        '__anxLibrary.$_scope.anxCloudInfo': jsonEncode(_login),
        '__anxLibrary.$_scope.cloudSyncEnabled': true,
        '__anxLibrary.online.$_scope.cloudSyncEnabled': true,
        if (value != null) '__anxLibrary.online.$_scope.anxCloudInfo': value,
      });
      await _launch();
      expect(LibraryWorkspace.scope, _scope);
      expect(Prefs().cloudSyncConfig, isEmpty);
      await _expectLockedReplica();
    }
    for (final entry in ['url', 'libraryId', 'generation']) {
      final wrong = {
        ..._login,
        entry: entry == 'url' ? 'https://other.invalid' : 'other'
      };
      SharedPreferences.setMockInitialValues({
        _next: _scope,
        '__anxLibrary.online.$_scope.anxCloudInfo': jsonEncode(wrong),
      });
      await _launch();
      expect(LibraryWorkspace.owns(Prefs().cloudSyncConfig), isFalse);
      await _expectLockedReplica();
    }
  });

  test(
      'device replacement changes credentials, a new generation changes profiles',
      () async {
    await _launch();
    await LibraryWorkspace.scheduleCloud(_login, deviceName: 'Phone');
    await _launch();
    final oldDir = (await getAnxTempDir()).path;
    final cacheFile = File(p.join(oldDir, 'old-browser-state'));
    await cacheFile.writeAsString('same library');
    final replacement = {
      ..._login,
      'token': 'new-token',
      'deviceId': 'desktop'
    };
    await LibraryWorkspace.scheduleCloud(replacement, deviceName: 'Desktop');
    expect(LibraryWorkspace.owns(_login), isFalse);
    await _launch();
    expect(LibraryWorkspace.scope, _scope);
    expect(Prefs().cloudSyncConfig, replacement);
    expect(await LibraryWorkspace.deviceName(_scope), 'Desktop');
    expect((await getAnxTempDir()).path, oldDir);
    final next = {
      ...replacement,
      'generation': 'second',
      'token': 'next-token'
    };
    await LibraryWorkspace.scheduleCloud(next, deviceName: 'Restored');
    await _launch();
    final second = LibraryWorkspace.scope!;
    expect(second, isNot(_scope));
    expect(Prefs().cloudSyncConfig, next);
    expect(LibraryWorkspace.owns(replacement), isFalse);
    expect(await LibraryWorkspace.deviceName(second), 'Restored');
    expect(await LibraryWorkspace.deviceName(_scope), 'Desktop');
    expect(
        (await getAnxTempDir()).path, p.join(temp.path, 'anx-online', second));
    expect(await (await getAnxTempDir()).list().toList(), isEmpty);
    expect(await cacheFile.readAsString(), 'same library');
    await Prefs().clearCloudSyncSession();
    await _launch();
    expect(LibraryWorkspace.scope, second);
    expect(Prefs().cloudSyncConfig, isEmpty);
    await _expectLockedReplica();
    final raw = await SharedPreferences.getInstance();
    expect(
        jsonDecode(raw.getString('__anxLibrary.online.$_scope.anxCloudInfo')!),
        replacement);
  });

  test('online visits block the old sync journal and warm local handles',
      () async {
    await _launch();
    final db = await DBHelper().database;
    final warm = SyncMetaStore();
    addTearDown(warm.close);
    await warm.setKv('pending', 'local');
    await LibraryWorkspace.scheduleCloud(_login);
    // Keep references alive deliberately to also exercise the cached getters.
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.startApplication();
    await Prefs().initPrefs();
    expect(db.isOpen, isTrue);
    await expectLater(DBHelper().database, throwsStateError);
    await expectLater(
        LibraryCopy.preview(
            db, documents.path, {..._login, 'copyCatalog': const []}),
        throwsFormatException);
    await expectLater(warm.getKv('pending'), throwsStateError);
    await expectLater(warm.setKv('pending', 'changed'), throwsStateError);
    final fresh = SyncMetaStore(accountScope: _scope);
    addTearDown(fresh.close);
    await expectLater(fresh.getKv('pending'), throwsStateError);
    await expectLater(fresh.setKv('pending', 'queued'), throwsStateError);
    expect(
        Directory(p.join(documents.path, 'anx-online', _scope, 'databases'))
            .existsSync(),
        isFalse);
    await LibraryWorkspace.scheduleLocal();
    await _launch();
    expect(await warm.getKv('pending'), 'local');
  });

  test('local cache cleanup excludes both old replicas and online profiles',
      () async {
    await _launch();
    final temporary = File(p.join(cache.path, 'local.tmp'));
    await temporary.writeAsBytes([1, 2, 3]);
    final protected = <File>[];
    for (final name in ['anx-cloud', 'anx-online']) {
      final other = File(p.join(cache.path, name, _scope, 'same.tmp'));
      await other.create(recursive: true);
      protected.add(await other.writeAsString('preserve'));
    }
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final subscription = container.listen(storageInfoProvider, (_, __) {});
    addTearDown(subscription.close);
    final sizes = await container.read(storageInfoProvider.future);
    expect(sizes.cacheSize, 3);
    expect(sizes.clearableCacheSize, 3);
    final storage = container.read(storageInfoProvider.notifier);
    expect(await storage.clearCache(), 3);
    expect(temporary.existsSync(), isFalse);
    for (final file in protected) {
      expect(await file.readAsString(), 'preserve');
    }
  });

  test(
      'WebView2 receives an online directory distinct from local and the replica',
      () async {
    final previous = InAppWebViewPlatform.instance;
    final platform = _Profiles();
    InAppWebViewPlatform.instance = platform;
    addTearDown(() {
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
    final old = File(p.join(temp.path, 'anx-cloud', _scope, 'Cookies'));
    await old.create(recursive: true);
    await old.writeAsString('previous WebView2');
    await _launch();
    final local = WindowsWebView();
    await local.ensureReady();
    await LibraryWorkspace.scheduleCloud(_login);
    expect(local.ready, isNull);
    await local.close();
    await _launch();
    final online = WindowsWebView();
    await online.ensureReady();
    expect(online.ready, isNotNull);
    await LibraryWorkspace.scheduleLocal();
    expect(online.ready, isNull);
    await online.close();
    await _launch();
    final back = WindowsWebView();
    await back.ensureReady();
    await back.close();
    expect(platform.host.paths, [
      temp.path,
      p.join(temp.path, 'anx-online', _scope),
      temp.path,
    ]);
    expect(await old.readAsString(), 'previous WebView2');
  });

  // Android chooses the suffix before Dart or any plugin is available. Guard
  // both Kotlin startup branches here. Native runtime checks remain separate.
  test('Android startup selects a new suffix on both WebView implementations',
      () async {
    final kotlin = await File(
      'android/app/src/main/kotlin/com/anxcye/anx_reader/AnxApplication.kt',
    ).readAsString();
    final suffixes =
        RegExp(r'setDataDirectorySuffix\(\s*(?:base,\s*)?"([^"]+)"\)')
            .allMatches(kotlin)
            .map((match) => match[1])
            .toList();
    expect(suffixes, [r'anx_online_$target', r'anx_online_$target']);
    expect(kotlin, contains('flutter.__anxLibrary.next'));
    expect(kotlin, isNot(contains('remove("flutter.__anxLibrary.next")')));
    expect(kotlin, contains('isolatedWebViewScope = target'));
  });
}
