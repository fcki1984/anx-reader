import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'cloud_test_server.dart';
import 'cloud_wire_meter.dart';

class _LocalFiles extends PathProviderPlatform {
  _LocalFiles(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

Future<CloudSyncClient> _login(String url, String name,
    {String platform = 'android'}) async {
  final login = await CloudSyncClient.loginDevice(
      url: url,
      password: cloudTestPassword,
      deviceId: name.padRight(36, '1'),
      deviceName: name,
      platform: platform,
      useCertificateTrust: false);
  return CloudSyncClient(
      baseUrl: url,
      token: login.token,
      deviceId: login.deviceId,
      libraryId: login.libraryId,
      generation: login.generation,
      useCertificateTrust: false);
}

Future<void> webMoveByKey(
    CloudSyncClient web, String bookKey, int percent) async {
  final key = Uri.encodeComponent(bookKey);
  final result =
      await http.patch(Uri.parse('${web.baseUrl}/api/books/$key/progress'),
          headers: {
            'Authorization': 'Bearer ${web.token}',
            'X-Anx-Library': web.libraryId,
            'X-Anx-Generation': web.generation,
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'lastReadPosition': 'epubcfi(/6/$percent!/4/6/1:12)',
            'readingPercentage': percent / 100,
          }));
  expect(result.statusCode, 200);
}

Future<void> waitForSync(Future<bool> Function() check) async {
  final limit = DateTime.now().add(const Duration(seconds: 12));
  while (DateTime.now().isBefore(limit)) {
    if (await check()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('Timed out waiting for automatic sync');
}

Future<(ProviderContainer, CloudWireMeter, CloudSyncClient, CloudSyncClient)>
    openCloudShelf({String platform = 'android'}) async {
  final root = await Directory.systemTemp.createTemp('anx_daily_');
  addTearDown(() => root.delete(recursive: true));
  final (server, url) = await startCloudTestServer(root, 'cloud');
  addTearDown(() => stopCloudTestServer(server));
  final meter = await CloudWireMeter.open(url);
  addTearDown(meter.close);
  final device = await _login(meter.url, 'daily', platform: platform);
  final web = await _login(url, 'other');
  addTearDown(web.close);
  addTearDown(device.close);
  final original = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _LocalFiles(root);
  testDocumentsPathOverride = root.path;
  testCacheDirOverride = root;
  SharedPreferences.setMockInitialValues({});
  await LibraryWorkspace.scheduleCloud(device.config);
  LibraryWorkspace.simulateRestart();
  await Prefs().initPrefs();
  await initBasePath();
  SyncClientFactory.initializeCurrentClient();
  final client = SyncClientFactory.currentClient!;
  final container = ProviderContainer();
  final sync = container.read(syncProvider.notifier);
  addTearDown(() async {
    sync.stopEventStream();
    await sync.waitUntilSyncQueueIdleForTesting();
    await sync.closeSyncV2StoreForTesting();
    container.dispose();
    await DBHelper.close();
    SyncClientFactory.resetCurrentClient();
    SyncChangeMonitor.instance.resetForTesting();
    SyncDirtyTracker.instance.resetForTesting();
    PathProviderPlatform.instance = original;
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
  });

  return (container, meter, client, web);
}
