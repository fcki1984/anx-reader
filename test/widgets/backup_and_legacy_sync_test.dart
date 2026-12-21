import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/settings_page/sync.dart' show SyncSetting;
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/sync_connection_tester.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/webdav_client.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/sync_test_helper.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webdav/test_webdav.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/webdav_switch.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  // The production Sync notifier is a singleton across routes.
  final container = ProviderContainer(overrides: [
    // The test uses the real local metadata store. The historical report
    // drawer is covered separately and must not start native IO in fake time.
    syncV2ReportProvider.overrideWith((ref) async => null),
    syncV2HistoryProvider.overrideWith((ref) async => []),
  ]);
  tearDownAll(container.dispose);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    addTearDown(SyncClientFactory.resetCurrentClient);
  });

  Future<L10n> openSettings(WidgetTester tester) async {
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        navigatorKey: navigatorKey,
        home: const Scaffold(body: Text('Home')),
      ),
    ));
    await tester.pumpAndSettle();
    navigatorKey.currentState!.push(MaterialPageRoute<void>(
      builder: (context) => Scaffold(
        body: Consumer(
            builder: (context, ref, _) => Column(children: [
                  TextButton(
                    onPressed: () => ref
                        .read(syncProvider.notifier)
                        .showBackupManagementDialog(),
                    child: const Text('Backups'),
                  ),
                  TextButton(
                    onPressed: () => chooseDirection(ref),
                    child: const Text('Override'),
                  ),
                  StatefulBuilder(
                    builder: (context, setState) =>
                        webdavSwitch(context, setState, ref),
                  ),
                  TextButton(
                    onPressed: () => showSyncDiagnosticsSheet(context, ref),
                    child: const Text('Diagnostics'),
                  ),
                ])),
      ),
    ));
    await tester.pumpAndSettle();
    AnxToast.fToast.init(tester.element(find.text('Backups')));
    addTearDown(AnxToast.fToast.removeQueuedCustomToasts);
    return L10n.of(navigatorKey.currentContext!);
  }

  void useLocalSyncStore() {
    final root = Directory.systemTemp.createTempSync('anx-diagnostics-');
    testDocumentsPathOverride = root.path;
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final sync = container.read(syncProvider.notifier);
    sync.resetSyncCoordinationForTesting();
    addTearDown(() async {
      await sync.closeSyncV2StoreForTesting();
      sync.resetSyncCoordinationForTesting();
      testDocumentsPathOverride = null;
      await root.delete(recursive: true);
    });
  }

  testWidgets('sync mode changes require current account confirmation',
      (tester) async {
    useLocalSyncStore();
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().saveWebdavStatus(true);
    SyncClientFactory.setClientForTesting(client);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        navigatorKey: navigatorKey,
        home: const Scaffold(body: SyncSetting()),
      ),
    ));
    await tester.pumpAndSettle();
    final t = L10n.of(navigatorKey.currentContext!);
    Future<void> toggle(String action, {bool changed = false}) async {
      final tile = find.text(t.syncV2EnableTitle);
      await tester.scrollUntilVisible(tile, 300,
          scrollable: find.byType(Scrollable).first);
      await tester.pumpAndSettle();
      await tester.tap(tile);
      await tester.pumpAndSettle();
      expect(
          find.text(Prefs().syncV2Enabled
              ? t.syncModeLegacyExplanation
              : t.syncModeV2Explanation),
          findsOneWidget);
      if (changed) {
        Prefs().setSyncInfo(
            SyncProtocol.webdav, {...client.config, 'username': 'other'});
      }
      await tester.tap(find.text(action));
      await tester.pumpAndSettle();
    }

    await toggle(t.commonCancel);
    expect(Prefs().syncV2Enabled, isTrue);
    await toggle(t.commonConfirm);
    expect(Prefs().syncV2Enabled, isFalse);
    await toggle(t.commonConfirm);
    expect(Prefs().syncV2Enabled, isTrue);
    await toggle(t.commonConfirm, changed: true);
    expect(Prefs().syncV2Enabled, isTrue);
    expect(client.requests, 0);
  });

  testWidgets(
      'WebDAV switch opens legacy directions only in compatibility mode',
      (tester) async {
    useLocalSyncStore();
    final client = _PingClient()..firstPing = Future.value();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().onlySyncWhenWifi = false;
    Prefs().syncCompletedToast = false;
    SyncClientFactory.setClientForTesting(client);
    final t = await openSettings(tester);
    final toggle =
        find.widgetWithText(SettingsTile, t.settingsSyncEnableWebdav);
    await tester.runAsync(() async {
      await tester.widget<SettingsTile>(toggle).onToggle!(true);
    });
    await tester.pumpAndSettle();
    expect(find.text(t.syncV2LegacyManualTitle), findsNothing);
    expect(Prefs().webdavStatus, isTrue);
    // Initial check succeeded, then a regular v2 run encountered the offline
    // transport. Its report proves the second call wasn't a legacy upload.
    expect(client.requests, 2);
    expect(container.read(syncProvider.notifier).lastSyncError, isNotNull);
    expect(find.text(t.syncV2Failed), findsOneWidget);
    AnxToast.fToast.removeQueuedCustomToasts();
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.settingsSyncEnableWebdav));
    await tester.pumpAndSettle();
    expect(Prefs().webdavStatus, isFalse);
    Prefs().syncV2Enabled = false;
    client.firstPing = Future.value();
    await tester.tap(find.text(t.settingsSyncEnableWebdav));
    await tester.pumpAndSettle();
    expect(find.text(t.syncV2LegacyManualTitle), findsOneWidget);
    expect(client.requests, 3);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  });

  testWidgets(
      'WebDAV switch ignores a late check after account or login changes',
      (tester) async {
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().syncV2Enabled = false;
    SyncClientFactory.setClientForTesting(client);
    final t = await openSettings(tester);
    final toggle = find.text(t.settingsSyncEnableWebdav);
    final delayed = Completer<void>();
    client.firstPing = delayed.future;
    await tester.tap(toggle);
    await tester.pump();
    expect(client.requests, 1);
    Prefs().setSyncInfo(
        SyncProtocol.webdav, {...client.config, 'username': 'different'});
    delayed.completeError(StateError('late failure'));
    await tester.pumpAndSettle();
    expect(Prefs().webdavStatus, isTrue);
    expect(find.text(t.syncV2LegacyManualTitle), findsNothing);
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    await tester.tap(toggle);
    await tester.pump();
    final lateSuccess = Completer<void>();
    client.firstPing = lateSuccess.future;
    await tester.tap(toggle);
    await tester.pump();
    expect(client.requests, 2);
    Prefs().saveWebdavStatus(false);
    Prefs().saveWebdavStatus(true);
    lateSuccess.complete();
    await tester.pumpAndSettle();
    expect(Prefs().webdavStatus, isTrue);
    expect(find.text(t.syncV2LegacyManualTitle), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('diagnostics respect switches and busy state and confirm reset',
      (tester) async {
    useLocalSyncStore();
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().saveWebdavStatus(true);
    Prefs().onlySyncWhenWifi = false;
    Prefs().syncCompletedToast = false;
    SyncClientFactory.setClientForTesting(client);
    final sync = container.read(syncProvider.notifier);
    final store = SyncMetaStore(accountScope: Prefs().syncAccountScope);
    addTearDown(store.close);
    const cache = 'v2_last_uploaded_state_hash';
    const pending = 'pending_deletion_review';
    await tester.runAsync(() async {
      await store.setKv(cache, 'cached');
      await store.setKv(pending, 'pending');
      await sync.getLocalDeviceId();
    });
    final t = await openSettings(tester);
    await tester.tap(find.text('Diagnostics'));
    final reset = find.widgetWithText(OutlinedButton, t.syncV2ResetMetadata);
    final rescan =
        find.widgetWithText(OutlinedButton, t.syncV2CalibreRescanTitle);
    for (var i = 0; i < 80 && reset.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    await tester.pumpAndSettle();
    bool enabled(Finder finder) =>
        tester.widget<OutlinedButton>(finder).onPressed != null;
    expect(enabled(reset), isTrue);
    expect(enabled(rescan), isTrue);
    Prefs().syncCalibreBridgeEnabled = false;
    await tester.pump();
    expect(enabled(reset), isTrue);
    expect(enabled(rescan), isFalse);
    await sync.forceCalibreBridgeRescan(null);
    Prefs().syncCalibreBridgeEnabled = true;
    Prefs().syncV2Enabled = false;
    await tester.pump();
    expect(enabled(reset), isFalse);
    expect(enabled(rescan), isFalse);
    expect(await sync.resetSyncV2Metadata(), isFalse);
    await sync.forceCalibreBridgeRescan(null);
    Prefs().syncV2Enabled = true;
    Prefs().saveWebdavStatus(false);
    await tester.pump();
    expect(enabled(reset), isFalse);
    expect(enabled(rescan), isFalse);
    expect(await sync.resetSyncV2Metadata(), isFalse);
    await sync.forceCalibreBridgeRescan(null);
    Prefs().saveWebdavStatus(true);
    sync.changeState(Sync.initialState.copyWith(isSyncing: true));
    await tester.pump();
    expect(enabled(reset), isFalse);
    expect(enabled(rescan), isFalse);
    sync.changeState(Sync.initialState);
    await tester.pump();
    await tester.ensureVisible(reset);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(find.text(t.syncV2ResetMetadataWarning), findsOneWidget);
    await tester.tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(enabled(reset), isTrue);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    Prefs().saveWebdavStatus(false);
    Prefs().saveWebdavStatus(true);
    await tester.tap(find.widgetWithText(FilledButton, t.syncV2ResetMetadata));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      expect(await store.getKv(cache), 'cached');
      final first = sync.resetSyncV2Metadata();
      expect(await sync.resetSyncV2Metadata(), isFalse);
      await sync.forceCalibreBridgeRescan(null);
      expect(await first, isTrue);
      expect(await store.getKv(cache), isNull);
      expect(await store.getKv(pending), 'pending');
    });
    expect(client.requests, 0);
    expect(container.read(syncProvider).isSyncing, isFalse);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Cancel and system back leave the backup settings route intact',
      (tester) async {
    final cache = Directory.systemTemp.createTempSync('anx-backup-dialog-');
    testCacheDirOverride = cache;
    addTearDown(() {
      testCacheDirOverride = null;
      cache.deleteSync(recursive: true);
    });
    final t = await openSettings(tester);
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();
    expect(find.text(t.noBackupsAvailable), findsOneWidget);
    await tester.tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(find.text('Backups'), findsOneWidget);
    expect(find.text(t.databaseBackupManagement), findsNothing);

    for (final suffix in ['', '-wal', '-shm']) {
      File(p.join(cache.path, 'backup_database_2026-12-01.db$suffix'))
          .createSync();
    }
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();
    expect(find.text('2026-12-01'), findsOneWidget);
    expect(find.text(t.restore), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Backups'), findsOneWidget);
    expect(find.text(t.databaseBackupManagement), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'ZIP export and database restore show missing originals before confirmation',
      (tester) async {
    final root = Directory.systemTemp.createTempSync('anx-backup-preview-');
    final cache = root.createTempSync('cache-');
    testCacheDirOverride = cache;
    testDocumentsPathOverride = root.path;
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await root.delete(recursive: true);
    });
    await tester.runAsync(() async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
      await initBasePath();
      await Directory(p.join(root.path, 'databases')).create();
      final db = await DBHelper().initDB();
      await db.insert('tb_books',
          {'title': 'Remote book', 'file_path': 'file/remote.epub'});
      final snapshot = await DBHelper.prepareUploadSnapshot();
      await File(snapshot)
          .rename(p.join(cache.path, 'backup_database_2026-12-01.db'));
    });
    final observer = _DialogObserver();
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        locale: const Locale('zh', 'CN'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        navigatorKey: navigatorKey,
        navigatorObservers: [observer],
        home: const Scaffold(body: SyncSetting()),
      ),
    ));
    await tester.pumpAndSettle();
    final t = L10n.of(navigatorKey.currentContext!);
    Future<void> preview(VoidCallback action) async {
      await tester.runAsync(() async {
        observer.next = Completer<void>();
        action();
        await observer.next!.future.timeout(const Duration(seconds: 5));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining(t.backupFileSummary(1, 0)), findsOneWidget);
      expect(find.textContaining(t.backupMissingFiles), findsOneWidget);
      expect(find.textContaining('Remote book'), findsOneWidget);
    }

    await tester.ensureVisible(find.text(t.restoreBackup));
    await tester.tap(find.text(t.restoreBackup));
    await tester.pumpAndSettle();
    final restore = tester
        .widget<ElevatedButton>(find.widgetWithText(ElevatedButton, t.restore));
    await preview(restore.onPressed!);
    expect(find.text(t.backupDatabaseOnly), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text(t.databaseBackupManagement), findsOneWidget);
    await tester.tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(t.exportAndImportExport), 420);
    final export = find.widgetWithText(SettingsTile, t.exportAndImportExport);
    final tile = tester.widget<SettingsTile>(export);
    await preview(() => tile.onPressed!(tester.element(export)));
    expect(find.textContaining(t.backupExportScope), findsOneWidget);
    await tester.tap(find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(cache.listSync(), hasLength(1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('both legacy directions require confirmation before any request',
      (tester) async {
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().saveWebdavStatus(true);
    SyncClientFactory.setClientForTesting(client);
    Prefs().onlySyncWhenWifi = false;
    final t = await openSettings(tester);
    for (final (label, warning) in [
      (t.webdavUpload, t.legacyUploadWarning),
      (t.webdavDownload, t.legacyDownloadWarning),
    ]) {
      await tester.tap(find.text('Override'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
      expect(find.text(warning), findsOneWidget);
      await tester.tap(find.text(t.commonCancel));
      await tester.pumpAndSettle();
      expect(find.text('Override'), findsOneWidget);
      expect(client.requests, 0);
    }
    // A confirmation opened for one account cannot authorize the other.
    await tester.tap(find.text('Override'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.webdavUpload));
    await tester.pumpAndSettle();
    Prefs()
        .setSyncInfo(SyncProtocol.webdav, {...client.config, 'username': 'B'});
    await tester.tap(find.widgetWithText(FilledButton, t.webdavUpload));
    await tester.pumpAndSettle();
    expect(client.requests, 0);
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    SyncClientFactory.setClientForTesting(client);
    await tester.tap(find.text('Override'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.webdavDownload));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, t.webdavDownload));
    await tester.pumpAndSettle();
    expect(client.requests, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WebDAV test uses its own dialog even after back',
      (tester) async {
    final t = await openSettings(tester);
    final context = tester.element(find.text('Backups'));
    final navigator = Navigator.of(context);
    for (final check in [
      SyncTestHelper.handleTestConnection,
      SyncTestHelper.handleFullTestConnection,
    ]) {
      var callbacks = 0;
      // Back dismisses the progress dialog while the result is still pending.
      await check(context,
          protocol: SyncProtocol.webdav,
          config: const {},
          onTestStart: () => navigator.pop(),
          onTestComplete: (_, __) => callbacks++);
      await tester.pumpAndSettle();
      expect(find.text('Backups'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      expect(callbacks, 0);

      await check(context, protocol: SyncProtocol.webdav, config: const {},
          onTestComplete: (success, message) {
        expect(success, isFalse);
        expect(message, t.configurationInformationIsIncomplete);
        callbacks++;
      });
      await tester.pumpAndSettle();
      expect(callbacks, 1);
      expect(find.text(t.configurationInformationIsIncomplete), findsOneWidget);
      await tester.tap(find.text(t.commonOk));
      await tester.pumpAndSettle();
      expect(find.text('Backups'), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'full WebDAV test uses only its own probe and keeps the configured library',
      (tester) async {
    final t = await openSettings(tester);
    final oldClient = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, oldClient.config);
    Prefs().saveWebdavStatus(true);
    SyncClientFactory.setClientForTesting(oldClient);
    final savedClient = SyncClientFactory.currentClient;
    await tester.runAsync(() async {
      final old = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final logs = <String>[];
      final listener = AnxLog.log.onRecord.listen((e) => logs.add(e.message));
      try {
        final calls = <(String, String)>[];
        final paths = <String>{};
        final data = <String, List<int>>{};
        var fail = '';
        var status = 200;
        server.listen((request) async {
          final path = request.uri.path;
          final method = request.method;
          final response = request.response;
          try {
            final bytes =
                await request.fold<List<int>>([], (a, b) => a..addAll(b));
            if (method == 'OPTIONS') {
              response.headers.set('DAV', '1, 2');
            } else if (method == 'MKCOL') {
              expect(path, '/dav/anx/.test/');
              response.statusCode = 405;
            } else {
              expect(
                  path, matches(RegExp(r'^/dav/anx/\.test/[0-9a-f-]+\.txt$')));
              calls.add((method, path));
              if (method == fail) {
                response.statusCode = status;
                response.reasonPhrase = 'private-server-message';
              } else if (method == 'PUT') {
                expect(request.headers.value('if-none-match'), '*');
                expect(paths.add(path), isTrue);
                data[path] = bytes;
                response.statusCode = 201;
              } else if (method == 'GET') {
                response.add(data[path]!);
              } else if (method == 'DELETE') {
                expect(data.remove(path), isNotNull);
                response.statusCode = 204;
              } else {
                throw StateError('unexpected request');
              }
            }
          } finally {
            await response.close();
          }
        });
        for (final (errorAt, code, message) in [
          ('', 200, t.connectionSuccessful),
          ('PUT', 401, t.testUnauthorized),
          ('PUT', 403, t.testForbidden),
          ('GET', 404, t.testNotFound),
          ('GET', 403, t.testForbidden),
          ('DELETE', 403, t.testForbidden),
        ]) {
          calls.clear();
          fail = errorAt;
          status = code;
          final result = await SyncConnectionTester.testFullConnection(
            protocol: SyncProtocol.webdav,
            config: {
              'url': 'http://127.0.0.1:${server.port}/dav',
              'username': 'temporary-account',
              'password': 'temporary-password',
            },
          );
          expect(result.message, message);
          expect(result.isSuccess, code == 200);
          expect(calls.map((e) => e.$1),
              errorAt == 'PUT' ? ['PUT'] : ['PUT', 'GET', 'DELETE']);
          expect(calls.map((e) => e.$2).toSet(), hasLength(1));
          if (errorAt != 'DELETE') expect(data, isEmpty);
          expect(SyncClientFactory.currentClient, same(savedClient));
          expect(Prefs().getSyncInfo(SyncProtocol.webdav), oldClient.config);
        }
        expect(logs.join(), isNot(contains('temporary-password')));
        expect(logs.join(), isNot(contains('private-server-message')));
      } finally {
        await listener.cancel();
        await server.close(force: true);
        HttpOverrides.global = old;
      }
    });
    expect(tester.takeException(), isNull);
  });
}

class _DialogObserver extends NavigatorObserver {
  Completer<void>? next;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is DialogRoute && next?.isCompleted == false) next!.complete();
  }
}

class _PingClient extends WebdavClient {
  _PingClient()
      : super(
            url: 'https://saved.invalid',
            username: 'saved',
            password: 'stored');
  int requests = 0;
  Future<void>? firstPing;

  @override
  Future<void> ping() async {
    requests++;
    final answer = firstPing;
    firstPing = null;
    if (answer != null) return answer;
    throw StateError('offline');
  }
}
