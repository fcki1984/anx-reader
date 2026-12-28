import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/page/settings_page/reading_sync.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/widgets/bookshelf/sync_download_preview.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _files = SyncStatusModel(remoteOnly: [
  1,
  2,
  3
], nonExistent: [
  4
], both: [
  5
], localOnly: [
  6
], downloading: [], uploading: [], remoteDetails: {
  1: SyncBookFile(title: 'EPUB', bytes: 4096, comic: false),
  2: SyncBookFile(title: 'CBZ', bytes: 32768, comic: true),
  3: SyncBookFile(title: 'PDF', bytes: null, comic: false),
  4: SyncBookFile(title: 'MISSING', bytes: null, comic: false),
});

class _Directory extends SyncStatus {
  @override
  Future<SyncStatusModel> build() async => _files;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  testWidgets(
      'sync grants, stale preference choices and batch download guards on a narrow phone',
      (tester) async {
    int? free;
    int requests = 0;
    int catalogReads = 0;
    int? selected;
    final issue = PreferenceIssue(
        PreferenceGroup.shelf, 'bookSort', ['offline choice', 'cloud choice'],
        (i) async {
      selected = i;
    });
    final container = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        if (req.uri.path == '/api/services/config' && req.method == 'GET') {
          catalogReads++;
          req.response.headers.contentType = ContentType.json;
          req.response.write('{"revision":7,"ai":{"providers":['
              '{"id":"web","name":"Reading","model":"small",'
              '"baseUrl":"https://example.invalid/v1","enabled":true}]}}');
          await req.response.close();
          return;
        }
        requests++;
        req.response.statusCode = 503;
        await req.response.close();
      });
      SharedPreferences.setMockInitialValues({});
      await LibraryWorkspace.scheduleCloud({
        'url': 'http://127.0.0.1:${server.port}',
        'libraryId': 'lib',
        'generation': 'a',
        'deviceId': 'phone',
        'token': 'fixture'
      });
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
      Prefs().autoSync = false;
      Prefs().syncComicFiles = false;
      SyncClientFactory.initializeCurrentClient();
      final container = ProviderContainer(overrides: [
        syncStatusProvider.overrideWith(_Directory.new),
        availableBookBytesProvider.overrideWith((ref) async => free),
        preferenceIssuesProvider.overrideWith((ref) async => [issue]),
      ]);
      await container.read(syncStatusProvider.future);
      container.read(syncProvider.notifier);
      addTearDown(() async {
        container.dispose();
        SyncClientFactory.resetCurrentClient();
        await server.close(force: true);
        SharedPreferences.setMockInitialValues({});
        LibraryWorkspace.simulateRestart();
        await Prefs().initPrefs();
      });
      return container;
    }))!;
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Future<void> show(Widget body, Locale locale) async {
      await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
              key: UniqueKey(),
              locale: locale,
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              home: Scaffold(body: body))));
      await tester.pumpAndSettle();
    }

    Future<void> tap(Finder control) async {
      if (control.evaluate().isEmpty) {
        await tester.scrollUntilVisible(control, 190,
            scrollable: find.byType(Scrollable).last);
      }
      await tester.ensureVisible(control);
      await tester.pumpAndSettle();
      await tester.tap(control);
      await tester.pumpAndSettle();
    }

    var network = 'mobile';
    const connectivity =
        MethodChannel('dev.fluttercommunity.plus/connectivity');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(connectivity, (call) async {
      expect(call.method, 'check');
      return [network];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(connectivity, null));
    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW')
    ]) {
      await show(const SyncSetting(), locale);
      final t = L10n.of(tester.element(find.byType(SyncSetting)));
      final sync = container.read(syncProvider.notifier);
      final oldClient = SyncClientFactory.currentClient;
      expect(Prefs().onlySyncWhenWifi, isFalse);
      await tap(find.text(t.webdavOnlyWifi));
      expect(Prefs().onlySyncWhenWifi, isTrue);
      expect(SyncClientFactory.currentClient, isNot(same(oldClient)));
      network = 'mobile';
      expect(await sync.shouldSync(), isFalse);
      expect(await sync.shouldSync(isManual: true), isFalse);
      network = 'none';
      expect(await sync.shouldSync(isManual: true), isFalse);
      network = 'wifi';
      expect(await sync.shouldSync(), isTrue);
      expect(await sync.shouldSync(isManual: true), isTrue);
      await tap(find.text(t.webdavOnlyWifi));
      final toast = Prefs().syncCompletedToast;
      await tap(find.text(t.settingsSyncCompletedToast));
      expect(Prefs().syncCompletedToast, !toast);
      await tap(find.text(t.settingsSyncCompletedToast));
      expect(Prefs().syncCompletedToast, toast);
      await tap(find.text(t.syncComicFilesTitle));
      expect(Prefs().syncComicFiles, isTrue);
      await tap(find.text(t.syncComicFilesTitle));
      expect(Prefs().syncComicFiles, isFalse);
      await tap(find.text(t.syncV2AiHistoryTitle));
      expect(Prefs().syncAiHistory, isFalse);
      await tap(find.text(t.syncV2AiHistoryTitle));
      expect(Prefs().syncAiHistory, isTrue);
      // Service discovery can complete while the settings page is idle.
      // Its subtitle must reflect the change without closing and reopening it.
      await tester.scrollUntilVisible(find.text(t.cloudServicesTitle), -140,
          scrollable: find.byType(Scrollable).last);
      await tester.ensureVisible(find.text(t.cloudServicesTitle));
      await tester.pumpAndSettle();
      expect(find.text(t.cloudServicesAbout), findsOneWidget);
      final adopted = await tester.runAsync(() =>
          CloudServiceProfile.reconcile(enabled: {'ai'}, current: () => true));
      expect(adopted, {'ai'});
      await tester.pumpAndSettle();
      expect(find.text(t.syncPreferenceAi), findsOneWidget);
      expect(find.text(t.cloudServicesAbout), findsNothing);
      await CloudServiceProfile.disable('ai');
      await tester.pumpAndSettle();
      expect(find.textContaining(t.cloudServicesDisabled), findsOneWidget);
      await CloudServiceProfile.resume('ai');
      await tester.pumpAndSettle();
      expect(find.text(t.cloudServicesAbout), findsOneWidget);
      await show(const PreferenceSyncPage(), locale);
      expect(syncPreferenceGroups, hasLength(9));
      expect(Prefs().syncGeneralSettings, isFalse);
      expect(Prefs().syncAppearanceSettings, isTrue);
      for (final title in [t.syncGeneralGroup, t.syncAppearanceGroup]) {
        final was = Prefs().syncGeneralSettings;
        final appearance = Prefs().syncAppearanceSettings;
        await tap(find.text(title));
        expect(Prefs().syncGeneralSettings,
            title == t.syncGeneralGroup ? !was : was);
        expect(Prefs().syncAppearanceSettings,
            title == t.syncAppearanceGroup ? !appearance : appearance);
        await tap(find.text(title));
      }
      for (final group in syncPreferenceGroups) {
        final control = find.byKey(ValueKey('preference-${group.name}'));
        final client = SyncClientFactory.currentClient;
        expect(PreferenceAccess.current().enabled(group), isTrue);
        await tap(control);
        expect(PreferenceAccess.current().enabled(group), isFalse);
        expect(SyncClientFactory.currentClient, isNot(same(client)));
        await tap(control);
        expect(PreferenceAccess.current().enabled(group), isTrue);
      }
      expect(PreferenceAccess.current().enabled(PreferenceGroup.credentials),
          isFalse);
      await show(const ReadingSyncPage(), locale);
      for (final kind in [
        ReadingData.roles,
        ReadingData.skills,
        ReadingData.chapters,
        ReadingData.replacements,
        ReadingData.glossaries,
        ReadingData.corrections
      ]) {
        final control = find.text(kind.label(t));
        expect(ReadingData.enabled, contains(kind));
        await tap(control);
        expect(ReadingData.enabled, isNot(contains(kind)));
        await tap(control);
        expect(ReadingData.enabled, contains(kind));
      }
      final memory = find.text(t.syncReadingMemories);
      await tap(memory);
      await tap(find.text(t.commonCancel));
      expect(ReadingData.enabled, isNot(contains(ReadingData.memories)));
      await tap(memory);
      await tap(find.text(t.syncReadingConfirm));
      expect(ReadingData.enabled, contains(ReadingData.memories));
      await tap(memory);
      expect(ReadingData.enabled, isNot(contains(ReadingData.memories)));
      await show(PreferenceReview(issue: issue, busy: false), locale);
      await tap(find.byType(PreferenceReview));
      await tap(find.text('offline choice'));
      await PreferenceAccess.current().setEnabled(PreferenceGroup.shelf, false);
      await PreferenceAccess.current().setEnabled(PreferenceGroup.shelf, true);
      await tester.pumpAndSettle();
      expect(find.text(t.syncReadingStale), findsOneWidget);
      expect(find.text(t.syncReadingChoose), findsNothing);
      expect(selected, isNull);
      await tap(find.text(t.thoughtReviewLater));
      await tap(find.byType(PreferenceReview));
      await tap(find.text('cloud choice'));
      await tap(find.text(t.syncReadingChoose));
      expect(selected, 1);
      selected = null;
      final preview = BookDownloadPreview(_files, false);
      expect(preview.ready, [1, 3]);
      expect(preview.skippedComics, [2]);
      expect(preview.bytes, 4096);
      expect(preview.unknown, 1);
      await show(
          Consumer(
              builder: (context, ref, _) => TextButton(
                  onPressed: () => previewBookDownloads(context, ref, preview),
                  child: const Text('preview'))),
          locale);
      free = 4095;
      await tap(find.text('preview'));
      expect(find.text(t.syncBatchFull), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNull);
      await tap(find.text(t.commonCancel));
      free = null;
      await tap(find.text('preview'));
      expect(find.text(t.syncBatchUnknownSpace), findsOneWidget);
      expect(find.text(t.syncBatchCaution), findsOneWidget);
      expect(tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
          isNotNull);
      await tap(find.textContaining(t.syncBatchSkippedComics));
      expect(find.text('CBZ'), findsOneWidget);
      await tap(find.textContaining(t.syncBatchSkippedMissing));
      expect(find.text('MISSING'), findsOneWidget);
      await tap(find.text(t.commonCancel));
      free = 4096;
      await tap(find.text('preview'));
      expect(find.text(t.syncBatchFull), findsNothing);
      Prefs().syncComicFiles = true;
      await tester.pumpAndSettle();
      expect(find.text(t.syncBatchChanged), findsOneWidget);
      expect(find.text(t.commonDownload), findsNothing);
      await tap(find.text(t.commonCancel));
      Prefs().syncComicFiles = false;
      expect(requests, 0);
      expect(tester.takeException(), isNull);
    }
    await tap(find.text('preview'));
    container.read(cloudAuthRevokedProvider.notifier).state = true;
    await tester.pumpAndSettle();
    final t = L10n.of(tester.element(find.byType(AlertDialog)));
    expect(find.text(t.commonDownload), findsNothing);
    expect(find.text(t.syncBatchChanged), findsOneWidget);
    await tap(find.text(t.commonCancel));
    container.read(cloudAuthRevokedProvider.notifier).state = false;
    await tap(find.text('preview'));
    await LibraryWorkspace.scheduleLocal();
    await tester.pumpAndSettle();
    expect(
        find.text(
            L10n.of(tester.element(find.byType(AlertDialog))).commonDownload),
        findsNothing);
    expect(requests, 0);
    expect(catalogReads, 4);
  });
}
