import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show LibraryRestartGate, navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  late Directory root;
  // Sync is registered as a keep-alive singleton. Attach it once for this
  // isolate and close its stores between the disposable local libraries.
  final container = ProviderContainer();
  tearDownAll(container.dispose);
  late Sync sync;

  setUp(() async {
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-local-backup-');
    testDocumentsPathOverride = (await root.createTemp('local-')).path;
    testCacheDirOverride = await root.createTemp('cache-');
    testTempDirOverride = await root.createTemp('stage-');
    await initBasePath();
    await Directory(path.join(documentPath, 'databases')).create();
    final db = await DBHelper().initDB();
    final book = Book.mock().copyWith(
        id: 1, title: 'Saved', md5: 'abc123', filePath: 'file/synthetic.epub');
    await db.insert('tb_books', {'id': 1, ...book.toMap()});
    sync = container.read(syncProvider.notifier);
  });

  tearDown(() async {
    await sync.closeSyncV2StoreForTesting();
    await DBHelper.close();
    LibraryWorkspace.simulateRestart();
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<String> save() async {
    await DatabaseSyncManager.retainBeforeRestore();
    await (await DBHelper().database)
        .update('tb_books', {'title': 'Current'}, where: 'id=1');
    return (await sync.getAvailableBackups()).single;
  }

  Future<String> current() async =>
      (await (await DBHelper().database).query('tb_books')).single['title']
          as String;

  Future<L10n> show(WidgetTester tester,
      {ValueNotifier<bool>? visible,
      bool restartGate = false,
      Locale locale = const Locale('zh', 'CN')}) async {
    await tester.binding.setSurfaceSize(const Size(340, 670));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        navigatorKey: navigatorKey,
        builder: restartGate
            ? (_, child) => LibraryRestartGate(child: child!)
            : null,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: locale,
        home: Scaffold(
            body: visible == null
                ? const SyncSetting()
                : ValueListenableBuilder<bool>(
                    valueListenable: visible,
                    builder: (_, value, child) =>
                        TickerMode(enabled: value, child: child!),
                    child: const SyncSetting(),
                  )),
      ),
    ));
    await tester.pumpAndSettle();
    final ctx = tester.element(find.byType(SyncSetting));
    AnxToast.fToast.init(ctx);
    return L10n.of(ctx);
  }

  Future<void> waitFor(WidgetTester tester, Finder target) async {
    for (var i = 0; i < 180 && target.evaluate().isEmpty; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 80));
    }
    await tester.pumpAndSettle();
    expect(target, findsOneWidget);
  }

  Future<void> tap(WidgetTester tester, Finder control) async {
    await tester.ensureVisible(control);
    await tester.pumpAndSettle();
    await tester.tap(control);
    await tester.pump();
  }

  Future<void> openPreview(WidgetTester tester, L10n t) async {
    await tap(tester, find.text(t.restoreBackup));
    await waitFor(tester, find.text(t.databaseBackupManagement));
    await tap(tester, find.widgetWithText(ElevatedButton, t.restore));
    await waitFor(tester, find.text(t.confirmRestore));
    expect(find.text(t.restoreWarning), findsOneWidget);
    expect(find.text(t.backupDatabaseOnly), findsOneWidget);
  }

  testWidgets(
      'local settings offer only cloud sign-in and local backup actions',
      (tester) async {
    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW'),
    ]) {
      final t = await show(tester, locale: locale);
      expect(find.text(t.cloudLocal), findsOneWidget);
      expect(find.text(t.cloudSeparate), findsOneWidget);
      expect(find.byType(Switch), findsNothing);
      final titles = tester
          .widgetList<SettingsTile>(find.byType(SettingsTile))
          .map((tile) => (tile.title as Text).data);
      expect(titles, [
        t.cloudConnect,
        t.restoreBackup,
        t.exportAndImportExport,
        t.exportAndImportImport,
      ]);
      expect(find.byIcon(Icons.cloud_off_outlined), findsNothing);
      expect(find.text(t.settingsSyncWebdavSyncNow), findsNothing);
      expect(find.text(t.settingsSyncAutoSync), findsNothing);
      expect(tester.takeException(), isNull);
    }
    expect(LibraryWorkspace.cloud, isFalse);
    expect(await tester.runAsync(current), 'Saved');
  });

  testWidgets('cancelling cloud sign-in stays in the same local library',
      (tester) async {
    final t = await show(tester);
    await tap(tester, find.text(t.cloudConnect));
    await waitFor(tester, find.text(t.cloudPreview));
    expect(find.text(t.settingsSyncWebdavUrl), findsOneWidget);
    expect(find.text(t.settingsSyncWebdavPassword), findsOneWidget);
    await tap(tester, find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(t.cloudConnect), findsOneWidget);
    expect(LibraryWorkspace.cloud, isFalse);
    expect(LibraryWorkspace.transferBlocked, isFalse);
    expect(await tester.runAsync(current), 'Saved');
    expect(tester.takeException(), isNull);
  });

  testWidgets('cloud login fields live until the restart transition finishes',
      (tester) async {
    final original = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = original);
    final requests = <String>[];
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        final data = jsonDecode(await utf8.decoder.bind(req).join());
        requests.add('${req.uri.path} ${data['mode']}');
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'libraryId': 'shelf',
            'generation': 'first',
            if (data['mode'] == 'preview') ...{
              'supportsOnlineVisit': true,
              'bookCount': 1,
              'fileBytes': 123,
              'sampleTitles': ['Trial'],
            } else ...{
              'token': 'synthetic',
              'deviceId': data['deviceId'],
            },
          }));
        await req.response.close();
      });
      return server;
    }))!;
    addTearDown(() => server.close(force: true));

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(340, 670);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final t = await show(tester, restartGate: true);
    await tap(tester, find.text(t.cloudConnect));
    await waitFor(tester, find.text(t.cloudPreview));
    final fields = find.byType(TextField);
    await tester.enterText(fields.first, 'http://127.0.0.1:${server.port}');
    await tester.enterText(fields.last, 'synthetic');
    tester.view.viewInsets = const FakeViewPadding(bottom: 360);
    addTearDown(tester.view.resetViewInsets);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(fields.last.hitTestable(), findsOneWidget);
    expect(find.byTooltip(t.settingsSyncWebdavTestConnection), findsOneWidget);
    expect(find.text(t.cloudPreview).hitTestable(), findsOneWidget);
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    await tap(tester, find.text(t.cloudPreview));
    // The form's loading indicator keeps animating behind the preview.
    Future<void> waitForDialog(String label) async {
      for (var i = 0; i < 100 && find.text(label).evaluate().isEmpty; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(find.text(label), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 300));
    }

    await waitForDialog(t.cloudOpenNext);
    expect(requests, ['/api/auth/login preview']);
    await tester.tap(find.text(t.cloudOpenNext));
    await waitForDialog(t.cloudReopen);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(requests, ['/api/auth/login preview', '/api/auth/login device']);
    expect(find.byType(TextField, skipOffstage: false), findsNothing);
    expect(LibraryWorkspace.restartRequired.value, isTrue);
    expect(LibraryWorkspace.cloud, isFalse);
    expect(await tester.runAsync(current), 'Saved');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty list closes without creating a backup', (tester) async {
    final t = await show(tester);
    await tap(tester, find.text(t.restoreBackup));
    await waitFor(tester, find.text(t.noBackupsAvailable));
    await tap(tester, find.text(t.commonCancel));
    await tester.pumpAndSettle();
    expect(find.text(t.databaseBackupManagement), findsNothing);
    expect(await tester.runAsync(sync.getAvailableBackups), isEmpty);
  });

  testWidgets(
      'cancel returns to list and explicit restore keeps a safety snapshot',
      (tester) async {
    final backup = (await tester.runAsync(save))!;
    final t = await show(tester);
    await openPreview(tester, t);
    await tap(tester, find.text(t.commonCancel));
    await waitFor(tester, find.text(t.databaseBackupManagement));
    expect(await tester.runAsync(current), 'Current');
    expect(await tester.runAsync(sync.getAvailableBackups), [backup]);
    await tap(tester, find.widgetWithText(ElevatedButton, t.restore));
    await waitFor(tester, find.text(t.confirmRestore));
    await tap(tester, find.widgetWithText(FilledButton, t.restore));
    await waitFor(tester, find.text(t.restoreSuccess));
    expect(await tester.runAsync(current), 'Saved');
    final backups = (await tester.runAsync(sync.getAvailableBackups))!;
    expect(backups, hasLength(2));
    expect(backups.last, backup);
    await tester.runAsync(() async {
      final recovery = await databaseFactoryFfi.openDatabase(backups.first,
          options: OpenDatabaseOptions(singleInstance: false, readOnly: true));
      try {
        expect((await recovery.query('tb_books')).single['title'], 'Current');
      } finally {
        await recovery.close();
      }
    });
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  for (final mode in ['hidden', 'switching']) {
    testWidgets('confirmation expires when owner becomes $mode',
        (tester) async {
      final backup = (await tester.runAsync(save))!;
      final visible = ValueNotifier(true);
      addTearDown(visible.dispose);
      final t = await show(tester, visible: visible);
      await openPreview(tester, t);
      if (mode == 'hidden') {
        visible.value = false;
      } else {
        LibraryWorkspace.restartRequired.value = true;
      }
      await tester.pump();
      await tap(tester, find.widgetWithText(FilledButton, t.restore));
      await tester.pumpAndSettle();
      expect(find.text(t.confirmRestore), findsNothing);
      expect(find.text(t.databaseBackupManagement), findsNothing);
      expect(await tester.runAsync(current), 'Current');
      expect(await tester.runAsync(DatabaseSyncManager.getAvailableBackups),
          [backup]);
    });
  }

  test('ZIP and database restore share an exclusive hold, released on failure',
      () async {
    final backup = await save();
    final entered = Completer<void>(), finish = Completer<void>();
    final first = sync.restoreLibrary(() async {
      entered.complete();
      await finish.future;
      throw const FormatException('synthetic');
    });
    await entered.future;
    expect(LibraryWorkspace.beginChange(busy: false), isFalse);
    await expectLater(sync.restoreDatabaseBackup(backup),
        throwsA(isA<LibraryRestoreUnavailable>()));
    await expectLater(
        sync.restoreLibrary(() async => fail('overlapping restore')),
        throwsA(isA<LibraryRestoreUnavailable>()));
    finish.complete();
    await expectLater(first, throwsFormatException);
    final store = SyncMetaStore();
    try {
      expect(await store.restoreGeneration, isNull);
    } finally {
      await store.close();
    }
    expect(sync.busyWithLibrary, isFalse);
    expect(LibraryWorkspace.transferBlocked, isFalse);
    expect(await current(), 'Current');
    expect(await sync.getAvailableBackups(), hasLength(2));
    await sync.restoreDatabaseBackup(backup);
    expect(await current(), 'Saved');
  });

  test('a removed file or an unlisted path cannot be restored', () async {
    final backup = await save();
    final other =
        await File(backup).rename(path.join(root.path, 'unlisted.db'));
    await expectLater(sync.restoreDatabaseBackup(backup), throwsStateError);
    await expectLater(sync.restoreDatabaseBackup(other.path), throwsStateError);
    expect(await current(), 'Current');
    expect(await sync.getAvailableBackups(), isEmpty);
  });

  test(
      'reject before snapshots during preparation, scheduled switch and cloud use',
      () async {
    final backup = await save();
    Future<void> blocked() async {
      final denied = throwsA(isA<LibraryRestoreUnavailable>());
      await expectLater(sync.getAvailableBackups(), denied);
      await expectLater(sync.restoreDatabaseBackup(backup), denied);
      await expectLater(
          sync.restoreLibrary(() async => fail('cloud restore')), denied);
    }

    expect(LibraryWorkspace.beginChange(busy: false), isTrue);
    await blocked();
    LibraryWorkspace.finishChange();
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://library.invalid',
      'libraryId': 'fixture',
      'generation': 'a',
      'deviceId': 'phone',
      'token': 'fixture',
    });
    await blocked();
    expect(await DatabaseSyncManager.getAvailableBackups(), [backup]);
    expect(await current(), 'Current');
    LibraryWorkspace.simulateRestart();
    final cloud = LibraryWorkspace.open(await SharedPreferences.getInstance());
    await cloud.setBool('cloudSyncEnabled', false);
    await Prefs().initPrefs();
    expect(LibraryWorkspace.cloud, isTrue);
    expect(Prefs().cloudSyncEnabled, isFalse);
    await blocked();
  });
}
