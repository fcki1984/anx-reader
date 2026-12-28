import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/widgets/bookshelf/sync_button.dart';
import 'package:anx_reader/widgets/bookshelf/sync_status_bottom_sheet.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _EmptyLibrary extends SyncStatus {
  @override
  Future<SyncStatusModel> build() async => const SyncStatusModel(
      localOnly: [],
      remoteOnly: [],
      both: [],
      nonExistent: [],
      downloading: [],
      uploading: []);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  Future<ProviderContainer> open(String url) async {
    final root = await Directory.systemTemp.createTemp('access-lost-');
    testDocumentsPathOverride = root.path;
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': url,
      'libraryId': 'original',
      'generation': 'initial',
      'deviceId': 'phone',
      'token': 'fixture',
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    final container = ProviderContainer(overrides: [
      syncStatusProvider.overrideWith(_EmptyLibrary.new),
      syncV2ReportProvider.overrideWith((ref) async => SyncV2Report(
          completedAt: DateTime(2026),
          modules: const {SyncV2Module.library: SyncV2Status.completed})),
      deletionReviewProvider.overrideWith((ref) async => null),
      pendingThoughtsProvider.overrideWith((ref) async => []),
      preferenceIssuesProvider.overrideWith((ref) async => []),
      readingConflictsProvider.overrideWith((ref) async => []),
    ]);
    final sync = container.read(syncProvider.notifier);
    addTearDown(() async {
      await sync.closeSyncV2StoreForTesting();
      container.dispose();
      SyncClientFactory.resetCurrentClient();
      testDocumentsPathOverride = null;
      await root.delete(recursive: true);
      SharedPreferences.setMockInitialValues({});
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    return container;
  }

  for (final code in [401, 403, 409]) {
    test('events HTTP $code requires sign-in', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      var conflict = false;
      server.listen((request) async {
        await request.drain<void>();
        request.response.statusCode = code;
        request.response.headers.contentType = ContentType.json;
        request.response.write(conflict
            ? '{"error":"conversation_changed"}'
            : '{"error":"library_changed"}');
        await request.response.close();
      });
      final client = CloudSyncClient(
          baseUrl: 'http://127.0.0.1:${server.port}',
          token: 'test',
          deviceId: 'test',
          useCertificateTrust: false);
      addTearDown(client.close);
      final rejected = Completer<void>();
      final stream = client.subscribeEvents(
          since: 0,
          onEvent: (_) => fail('access lost'),
          onAuthRevoked: rejected.complete);
      addTearDown(stream.close);
      await rejected.future.timeout(const Duration(seconds: 5));
      await expectLater(
          client.status(), throwsA(isA<CloudAuthRevokedException>()));
      if (code == 409) {
        conflict = true;
        await expectLater(
            client.status(),
            throwsA(predicate<Object>(
                (e) => SyncFailure.classify(e) == SyncFailure.conflict)));
      }
    });
  }

  testWidgets(
      'sync progress and lost access take priority over a stale success',
      (tester) async {
    final container =
        (await tester.runAsync(() => open('https://example.test')))!;
    final sync = container.read(syncProvider.notifier);
    await tester.runAsync(sync.getLocalDeviceName);
    await tester.binding.setSurfaceSize(const Size(320, 540));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> show(Widget body) async {
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            locale: const Locale('zh', 'CN'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(body: body),
          )));
      await tester.pumpAndSettle();
    }

    await show(const SyncSetting());
    final t = L10n.of(tester.element(find.byType(SyncSetting)));
    expect(find.text(t.cloudConnected), findsOneWidget);
    await show(SyncStatusBottomSheet(dbPath: testDocumentsPathOverride!));
    expect(find.text(t.webdavSyncComplete), findsOneWidget);
    sync.changeState(Sync.initialState.copyWith(isSyncing: true));
    await tester.pump();
    expect(find.text(t.webdavSyncing), findsOneWidget);
    expect(find.text(t.webdavSyncComplete, skipOffstage: false), findsNothing);
    expect(find.text(t.syncV2NoHistory), findsNothing);
    expect(find.text(t.syncNow), findsNothing);
    sync.changeState(Sync.initialState);
    await tester.pumpAndSettle();
    expect(find.text(t.webdavSyncing), findsNothing);
    expect(find.text(t.webdavSyncComplete), findsOneWidget);
    expect(find.text(t.syncNow), findsOneWidget);

    await show(const SyncSetting());
    container.read(cloudAuthRevokedProvider.notifier).state = true;
    await tester.pumpAndSettle();
    expect(find.text(t.cloudConnected), findsNothing);
    expect(find.text(t.cloudAccessLost), findsOneWidget);
    expect(find.text(t.cloudChange), findsOneWidget);
    await show(const SyncButton());
    expect(find.byIcon(Icons.cloud_off_outlined), findsOneWidget);
    await show(SyncStatusBottomSheet(dbPath: testDocumentsPathOverride!));
    expect(find.text(t.webdavSyncComplete), findsNothing);
    expect(find.text(t.cloudAccessLost), findsOneWidget);
    await tester.tap(find.text(t.cloudChange));
    for (var i = 0;
        i < 80 && find.byType(AlertDialog).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    await tester.pumpAndSettle();
    expect(find.text('https://example.test'), findsOneWidget);
    expect(find.text(t.settingsSyncWebdavPassword), findsOneWidget);
    expect(Prefs().cloudSyncConfig['generation'], 'initial');
  });
}
