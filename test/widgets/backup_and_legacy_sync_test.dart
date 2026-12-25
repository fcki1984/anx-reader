import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/notes/export_notes.dart';
import 'package:anx_reader/service/notes/import_notes.dart';
import 'package:flutter/services.dart';
import 'package:anx_reader/page/settings_page/sync.dart'
    show SyncSetting, runBackupStep;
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
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:anx_reader/widgets/settings/webdav_switch.dart';
import 'package:file_picker/file_picker.dart';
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
    syncV2HistoryProvider.overrideWith((ref, _) async => []),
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
                        .showBackupManagementDialog(context),
                    child: const Text('Backups'),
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

  testWidgets('leaving during the backup lookup does not open a dialog on Home',
      (tester) async {
    final cache = Directory.systemTemp.createTempSync('anx-backup-exit-');
    testCacheDirOverride = cache;
    addTearDown(() {
      testCacheDirOverride = null;
      cache.deleteSync(recursive: true);
    });
    final t = await openSettings(tester);
    tester
        .widget<TextButton>(find.widgetWithText(TextButton, 'Backups'))
        .onPressed!();
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    expect(find.text('Home'), findsOneWidget);
    expect(find.text(t.databaseBackupManagement), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'backup picker ignores duplicate taps, releases on cancel and retries after failure',
      (tester) async {
    final picker = _BackupPicker();
    FilePicker.platform = picker;
    final t = await openSettings(tester);
    navigatorKey.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: SyncSetting())));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text(t.exportAndImportImport), 400);
    final tile = find.widgetWithText(SettingsTile, t.exportAndImportImport);
    void start() =>
        tester.widget<SettingsTile>(tile).onPressed!(tester.element(tile));
    start();
    start();
    expect(picker.requests, 1);
    picker.result.complete(null);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    picker.result = Completer<FilePickerResult?>();
    start();
    picker.result.completeError(StateError('picker failed'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.textContaining('picker failed'), findsOneWidget);
    picker.result = Completer<FilePickerResult?>();
    start();
    expect(picker.requests, 3);
    navigatorKey.currentState!.pop();
    await tester.pumpAndSettle();
    picker.result.complete(null);
    await tester.pumpAndSettle();
    expect(find.text('Backups'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'backup progress follows reduced motion while the task stays active',
      (tester) async {
    final t = await openSettings(tester);
    final owner = tester.element(find.text('Backups'));
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearAccessibilityFeaturesTestValue);
    final work = Completer<void>();
    final ready = runBackupStep(owner, t.importing, () => work.future);
    await tester.pump();
    for (final reduced in [false, true, false]) {
      platform.accessibilityFeaturesTestValue =
          FakeAccessibilityFeatures(disableAnimations: reduced);
      await tester.pump();
      expect(find.text(t.importing), findsOneWidget);
      expect(find.byType(CircularProgressIndicator),
          reduced ? findsNothing : findsOneWidget);
    }
    work.complete();
    await tester.pumpAndSettle();
    expect(await ready, isTrue);
    expect(find.text('Backups'), findsOneWidget);
  });

  testWidgets('backup completion closes only its own progress and honors Back',
      (tester) async {
    final t = await openSettings(tester);
    final owner = tester.element(find.text('Backups'));
    final navigator = Navigator.of(owner);
    for (final leave in ['normal', 'back', 'covered']) {
      final work = Completer<void>();
      final ready = runBackupStep(owner, t.exporting, () => work.future);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));
      expect(find.text(t.exporting), findsOneWidget);
      if (leave == 'back') {
        await tester.binding.handlePopRoute();
      }
      if (leave != 'normal') {
        showDialog<void>(
          context: owner,
          builder: (_) => const AlertDialog(title: Text('New dialog')),
        );
      }
      work.complete();
      await tester.pumpAndSettle();
      expect(await ready, leave == 'normal');
      expect(find.text(t.exporting), findsNothing);
      if (leave != 'normal') {
        expect(find.text('New dialog'), findsOneWidget);
        navigator.pop();
        await tester.pumpAndSettle();
      }
      expect(find.text('Backups'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
      'manual sync runs once after leaving, then accepts one offline retry',
      (tester) async {
    useLocalSyncStore();
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
    Prefs().saveWebdavStatus(true);
    Prefs().onlySyncWhenWifi = false;
    Prefs().syncCompletedToast = false;
    SyncClientFactory.setClientForTesting(client);
    final t = await openSettings(tester);
    final sync = container.read(syncProvider.notifier);
    for (var attempt = 1; attempt <= 2; attempt++) {
      navigatorKey.currentState!.push(MaterialPageRoute<void>(
          builder: (_) => const Scaffold(body: SyncSetting())));
      await tester.pumpAndSettle();
      final tile =
          find.widgetWithText(SettingsTile, t.settingsSyncWebdavSyncNow);
      final start = tester.widget<SettingsTile>(tile).onPressed!;
      final context = tester.element(tile);
      final delayed = Completer<void>();
      client.firstPing = delayed.future;
      late Future<void> task;
      await tester.runAsync(() async {
        task = start(context);
        await start(context);
        for (var i = 0; client.requests < attempt && i < 80; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      expect(client.requests, attempt);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        delayed.completeError(StateError('offline'));
        await task;
        await sync.waitUntilSyncQueueIdleForTesting();
      });
      await tester.pump();
      expect(find.text(t.syncV2Failed), findsOneWidget);
      expect(find.text('Backups'), findsOneWidget);
      expect(client.requests, attempt);
      expect(container.read(syncProvider).isSyncing, isFalse);
      AnxToast.fToast.removeQueuedCustomToasts();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
      'a failed backup lookup is distinct from an empty list and can retry',
      (tester) async {
    final cache = Directory.systemTemp.createTempSync('anx-backup-list-');
    testCacheDirOverride = Directory(p.join(cache.path, 'missing'));
    addTearDown(() {
      testCacheDirOverride = null;
      cache.deleteSync(recursive: true);
    });
    final t = await openSettings(tester);
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();
    expect(find.text(t.commonFailed), findsOneWidget);
    expect(find.text(t.noBackupsAvailable), findsNothing);
    AnxToast.fToast.removeQueuedCustomToasts();
    testCacheDirOverride = cache;
    await tester.tap(find.text('Backups'));
    await tester.pumpAndSettle();
    expect(find.text(t.noBackupsAvailable), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a pending notes picker cannot reopen the import on another page',
      (tester) async {
    final picker = _BackupPicker();
    FilePicker.platform = picker;
    final t = await openSettings(tester);
    final owner = tester.element(find.text('Backups'));
    final book = Book.mock();
    final task = importNotesJsonForBook(owner, book);
    await importNotesJsonForBook(owner, book);
    await tester.pumpAndSettle();
    await tester.tap(find.text(t.commonConfirm));
    await tester.pumpAndSettle();
    expect(picker.requests, 1);
    navigatorKey.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Reading'))));
    await tester.pumpAndSettle();
    picker.result.complete(FilePickerResult([
      PlatformFile(
          name: 'notes.json', size: 2, bytes: Uint8List.fromList([123, 125]))
    ]));
    expect(await task, isNull);
    await tester.pumpAndSettle();
    expect(find.text('Reading'), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text(t.notesJsonImportInvalid), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hidden home tab cannot open a delayed backup dialog',
      (tester) async {
    final cache = Directory.systemTemp.createTempSync('anx-backup-tab-');
    testCacheDirOverride = cache;
    addTearDown(() {
      testCacheDirOverride = null;
      cache.deleteSync(recursive: true);
    });
    final t = await openSettings(tester);
    final route = MaterialPageRoute<void>(
        builder: (_) => const Scaffold(
            body: TickerMode(enabled: false, child: Text('Hidden settings'))));
    navigatorKey.currentState!.push(route);
    await tester.pumpAndSettle();
    final owner = tester.element(find.text('Hidden settings'));
    expect(ModalRoute.of(owner)?.isCurrent, isTrue);
    final task =
        container.read(syncProvider.notifier).showBackupManagementDialog(owner);
    await tester.pumpAndSettle();
    expect(find.text(t.databaseBackupManagement), findsNothing);
    await task;
  });

  testWidgets('failed notes export reports once and releases the next request',
      (tester) async {
    final t = await openSettings(tester);
    final book = Book.mock();
    final notes = [
      BookNote(
          bookId: book.id,
          chapter: 'One',
          cfi: 'a',
          content: 'Test',
          type: 'highlight',
          color: 'abcdef',
          updateTime: DateTime(2026))
    ];
    final messenger = tester.binding.defaultBinaryMessenger;
    var writes = 0;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.setData') return null;
      if (++writes == 1) throw PlatformException(code: 'clipboard-unavailable');
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await Future.wait([
      for (var i = 0; i < 2; i++) exportNotes(book, notes, ExportType.copy)
    ]);
    await tester.pumpAndSettle();
    expect(writes, 1);
    expect(find.textContaining(t.commonFailed), findsOneWidget);
    await exportNotes(book, notes, ExportType.copy);
    await tester.pumpAndSettle();
    expect(writes, 2);
    expect(find.text(t.notesPageCopied), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('WebDAV switch starts v2 without offering whole database uploads',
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
    expect(find.textContaining('database7.db'), findsNothing);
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
  });

  testWidgets(
      'WebDAV switch ignores a late check after account or login changes',
      (tester) async {
    final client = _PingClient();
    Prefs().setSyncInfo(SyncProtocol.webdav, client.config);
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
    expect(find.textContaining('database7.db'), findsNothing);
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
    expect(find.textContaining('database7.db'), findsNothing);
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
    for (var i = 0; i < 80 && reset.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
    }
    await tester.pumpAndSettle();
    bool enabled(Finder finder) =>
        tester.widget<OutlinedButton>(finder).onPressed != null;
    expect(enabled(reset), isTrue);
    Prefs().saveWebdavStatus(false);
    await tester.pump();
    expect(enabled(reset), isFalse);
    expect(await sync.resetSyncV2Metadata(), isFalse);
    Prefs().saveWebdavStatus(true);
    sync.changeState(Sync.initialState.copyWith(isSyncing: true));
    await tester.pump();
    expect(enabled(reset), isFalse);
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

class _BackupPicker extends FilePicker {
  int requests = 0;
  var result = Completer<FilePickerResult?>();

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) {
    requests++;
    return result.future;
  }
}
