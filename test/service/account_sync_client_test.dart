import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../support/settings_webdav.dart';

const _account = {
  'url': 'https://reader.invalid/dav',
  'username': 'A',
  'password': 'first',
};
const _other = {
  'url': 'https://other.invalid/dav',
  'username': 'B',
  'password': 'second',
};

class _AccountClient extends SettingsWebDav {
  _AccountClient(this.config);
  @override
  final Map<String, dynamic> config;
}

class _PausedClient extends _AccountClient {
  _PausedClient(super.config);
  final reply = Completer<Uint8List>();
  late ProgressCallback? progress;
  int reads = 0;

  @override
  Future<Uint8List?> readBytes(String remotePath) {
    reads++;
    return reply.future;
  }

  @override
  Future<RemoteTransferMetadata?> downloadFile(
    String remotePath,
    String localPath, {
    ProgressCallback? onProgress,
  }) async {
    progress = onProgress;
    await reply.future;
    return const RemoteTransferMetadata(eTag: 'late');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Prefs prefs;
  void select(Map<String, dynamic>? config) =>
      prefs.setSyncInfo(SyncProtocol.webdav, config);
  SyncClientBase current() => SyncClientFactory.currentClient!;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = Prefs();
    await prefs.initPrefs();
    prefs.saveWebdavStatus(true);
    select(_account);
    addTearDown(SyncClientFactory.resetCurrentClient);
  });

  test(
      'saved connection is stable until a credential, protocol or account changes',
      () async {
    SyncClientFactory.initializeCurrentClient();
    final a = current();
    final scope = prefs.syncAccountScope;
    prefs.ttsRate = 1.4;
    select(_account);
    expect(current(), same(a));
    expect(SyncClientFactory.isCurrentClientReady, true);
    a.updateConfig({'password': 'rotated'});
    final rotated = current();
    expect(rotated, isNot(same(a)));
    expect(rotated.config['password'], 'rotated');
    expect(rotated.config['username'], 'A');
    expect(prefs.syncAccountScope, scope);
    expect(a.config, _account);
    expect(a.isConfigured, false);
    expect(() => a.updateConfig(_other), throwsStateError);
    await expectLater(a.ping(), throwsStateError);
    SyncClientFactory.updateCurrentClientConfig(_other);
    expect(current().config, _other);
    expect(rotated.config['url'], _account['url']);
    expect(rotated.config['password'], 'rotated');
    final b = current();
    SyncClientFactory.switchProtocol(SyncProtocol.ftp);
    expect(SyncClientFactory.currentClient, isNull);
    SyncClientFactory.switchProtocol(SyncProtocol.webdav);
    expect(current(), isNot(same(b)));
    expect(current().config, _other);
    select(null);
    SyncClientFactory.initializeCurrentClient();
    expect(SyncClientFactory.isCurrentClientReady, false);
    expect(SyncClientFactory.currentClient, isNull);
  });

  test('late data, progress and errors cannot cross A to B to A', () async {
    final fake = _PausedClient(_account);
    SyncClientFactory.setClientForTesting(fake);
    final old = current();
    final counts = <int>[];
    final result = old.readBytes('settings.json');
    final download = old.downloadFile('book.epub', 'unused',
        onProgress: (done, _) => counts.add(done));
    fake.progress!(1, 2);
    select(_other);
    select(_account);
    expect(current(), isNot(same(old)));
    fake.progress!(2, 2);
    expect(counts, [1]);
    final pending = Future.wait([
      expectLater(result, throwsStateError),
      expectLater(download, throwsStateError),
    ]);
    fake.reply.complete(Uint8List.fromList([42]));
    await pending;
    await expectLater(old.readBytes('new.json'), throwsStateError);
    await expectLater(
        old.writeBytesAtomic('x', Uint8List(1)), throwsStateError);
    expect(fake.reads, 1);
    expect(fake.files, isEmpty);
    expect(await current().readBytes('new.json'), [42]);

    final late = _PausedClient(_account);
    SyncClientFactory.setClientForTesting(late);
    final stale = current().readBytes('response.json');
    select(null);
    expect(SyncClientFactory.currentClient, isNull);
    late.reply.completeError(const SocketException('old server'));
    await expectLater(stale, throwsStateError);
  });

  test('replacing a transport or disabling sync invalidates pending requests',
      () async {
    final fake = _PausedClient(_account);
    SyncClientFactory.setClientForTesting(fake);
    final before = current();
    final stale = before.readBytes('v1');
    SyncClientFactory.setClientForTesting(_PausedClient(_account));
    expect(current(), isNot(same(before)));
    fake.reply.complete(Uint8List(0));
    await expectLater(stale, throwsStateError);
    final active = current();
    prefs.saveWebdavStatus(false);
    await expectLater(current().readBytes('disabled'), throwsStateError);
    prefs.saveWebdavStatus(true);
    await expectLater(active.readBytes('v2'), throwsStateError);
    expect(current(), isNot(same(active)));
  });

  test('only revocations retire a session, including all six reading groups',
      () async {
    final fake = _PausedClient(_account);
    SyncClientFactory.setClientForTesting(fake);
    final original = current();
    prefs.syncGeneralSettings = true;
    prefs.syncAiApiKeys = true;
    prefs.syncAppearanceSettings = true;
    prefs.syncAiHistory = true;
    prefs.syncComicFiles = true;
    await VectorSettings.enable(true);
    await VectorSettings.setFlag('upload', true);
    for (final kind in ReadingData.values) {
      await kind.enable(ReadingData.account!, true);
    }
    prefs.ttsRate = 1.1;
    expect(current(), same(original));

    Future<void> revoke(FutureOr<void> Function() disable) async {
      final old = current();
      await disable();
      expect(current(), isNot(same(old)));
      await expectLater(
          old.writeBytesAtomic('old', Uint8List(1)), throwsStateError);
      await current().writeBytesAtomic('state.json', Uint8List(1));
      expect(fake.files.keys, ['state.json']);
    }

    await revoke(() => prefs.syncAiApiKeys = false);
    await revoke(() => prefs.syncGeneralSettings = false);
    await revoke(() => prefs.syncAppearanceSettings = false);
    await revoke(() => prefs.syncAiHistory = false);
    await revoke(() => prefs.syncCalibreBridgeEnabled = false);
    await revoke(() => prefs.syncComicFiles = false);
    await revoke(() => VectorSettings.setFlag('upload', false));
    await revoke(() => VectorSettings.setFlag('download', false));
    await revoke(() => VectorSettings.enable(false));
    for (final kind in ReadingData.values) {
      await revoke(() => kind.enable(ReadingData.account!, false));
    }
    final fresh = current();
    prefs.syncAiHistory = false;
    prefs.syncAiApiKeys = false;
    expect(current(), same(fresh));
    await revoke(() => prefs.syncV2Enabled = false);
  });

  test('a delayed settings payload cannot upload after credential revocation',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final dir = await Directory.systemTemp.createTemp('permission-snapshot-');
    final meta = SyncMetaStore(dbPathOverride: '${dir.path}/meta.db');
    addTearDown(() async {
      await meta.close();
      await dir.delete(recursive: true);
    });
    // Pause the snapshot, leaving reads of the account's source policy live.
    final fake = _AccountClient(_account);
    SyncClientFactory.setClientForTesting(fake);
    prefs.syncGeneralSettings = true;
    prefs.syncAiApiKeys = true;
    final reading = Completer<void>();
    final resume = Completer<void>();
    final clock = HlcClock(nodeId: 'local');
    Future<String?> publish() => SyncOptionalModules.syncSettings(
          client: current(),
          metaStore: meta,
          clock: clock,
          localDeviceId: 'local',
          remoteDeviceIds: const [],
          syncGeneral: prefs.syncGeneralSettings,
          syncAppearance: prefs.syncAppearanceSettings,
          syncApiKeys: prefs.syncAiApiKeys,
          readLocalPrefsBackup: () async {
            if (!reading.isCompleted) reading.complete();
            await resume.future;
            return {
              'aiConfig_test': {'type': 'string', 'value': 'private-key'},
              'aiReadingPersona': {'type': 'string', 'value': 'reader'},
            };
          },
        );
    final pending = publish();
    await reading.future.timeout(const Duration(seconds: 5));
    prefs.syncAiApiKeys = false;
    prefs.syncAiApiKeys = true;
    resume.complete();
    await expectLater(pending, throwsStateError);
    expect(fake.files, isEmpty);
    prefs.syncAiApiKeys = false;
    await publish();
    expect(fake.payload('local'), contains('reader'));
    expect(fake.payload('local'), isNot(contains('private-key')));
    prefs.syncAiApiKeys = true;
    await publish();
    expect(fake.payload('local'), contains('private-key'));
  });

  test('a reused test transport cannot silently redirect an active request',
      () async {
    final fake = _PausedClient({..._account});
    SyncClientFactory.setClientForTesting(fake);
    final old = current();
    final stale = old.readBytes('started');
    fake.config.addAll(_other);
    fake.reply.complete(Uint8List(0));
    await expectLater(stale, throwsStateError);
    await expectLater(old.readBytes('next'), throwsStateError);
    expect(fake.reads, 1);
    expect(old.config, _account);
    select(_other);
    expect(current().config, _other);
    expect(await current().readBytes('new'), isEmpty);
  });

  test('a pending vector opt-in never follows a new account or a later opt-out',
      () async {
    final pending = VectorSettings.enable(true);
    select(_other);
    await pending;
    expect(VectorSettings.enabled, false);
    select(_account);
    expect(VectorSettings.enabled, false);
    final stale = VectorSettings.enable(true);
    await VectorSettings.enable(false);
    await stale;
    expect(VectorSettings.enabled, false);
  });

  test(
      'vector transfer keeps its own permission and cannot reuse a stale login',
      () async {
    expect(VectorSettings.client, throwsStateError);
    await VectorSettings.enable(true);
    expect(VectorSettings.upload, false);
    final vector = VectorSettings.client();
    expect(vector, same(current()));
    select(_other);
    expect(VectorSettings.enabled, false);
    expect(VectorSettings.client, throwsStateError);
    select(_account);
    expect(VectorSettings.enabled, true);
    expect(VectorSettings.upload, false);
    expect(VectorSettings.client(), isNot(same(vector)));
    await expectLater(vector.readBytes('vectors.bin'), throwsStateError);
    await VectorSettings.enable(false);
    expect(VectorSettings.client, throwsStateError);
  });

  for (final changeLogin in [true, false]) {
    test(
        changeLogin
            ? 'real WebDAV never retries an old PUT or carries credentials to a new URL'
            : 'real WebDAV cancels an outstanding PUT retry on credential revocation',
        () async {
      final old = HttpOverrides.current;
      HttpOverrides.global = null;
      final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await http.close(force: true);
        HttpOverrides.global = old;
      });
      final url = 'http://127.0.0.1:${http.port}';
      final a = {..._account, 'url': '$url/a'};
      final b = {..._other, 'url': '$url/b'};
      final requests = <(String, String, String?)>[];
      final failed = Completer<void>();
      http.listen((request) async {
        await request.drain<void>();
        final response = request.response;
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        final root = request.uri.pathSegments.first;
        requests.add((root, request.method, auth));
        if (auth == null) {
          response.statusCode = 401;
          response.headers.set('www-authenticate', 'Basic realm="dav"');
        } else if (root == 'a' && request.method == 'PUT') {
          response.statusCode = 503;
        } else if (request.method == 'GET') {
          response.add([42]);
        } else {
          response.statusCode = 201;
        }
        await response.close();
        if (response.statusCode == 503 && !failed.isCompleted) {
          failed.complete();
        }
      });
      select(a);
      prefs.syncGeneralSettings = true;
      prefs.syncAiApiKeys = true;
      SyncClientFactory.initializeCurrentClient();
      final original = current();
      final upload = expectLater(
          original.writeBytesAtomic('settings.json', Uint8List.fromList([1])),
          throwsStateError);
      await failed.future.timeout(const Duration(seconds: 5));
      // Switch while the 503 retry timer is pending.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (changeLogin) {
        select(b);
      } else {
        prefs.syncAiApiKeys = false;
      }
      expect(await current().readBytes('settings.json'), [42]);
      await upload;
      await expectLater(original.readBytes('settings.json'), throwsStateError);
      String basic(String secret) =>
          'Basic ${base64Encode(utf8.encode(secret))}';
      expect(requests.where((e) => e.$3 != null), [
        ('a', 'OPTIONS', basic('A:first')),
        ('a', 'PUT', basic('A:first')),
        if (changeLogin)
          ('b', 'GET', basic('B:second'))
        else
          ('a', 'GET', basic('A:first')),
      ]);
      expect(requests.where((e) => e.$2 == 'MOVE'), isEmpty);
      expect(requests.where((e) => e.$1 == 'b' && e.$2 != 'GET'), isEmpty);
    });
  }
}
