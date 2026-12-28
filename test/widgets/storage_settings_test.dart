import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey, LibraryRestartGate;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/advanced.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/storege.dart';
import 'package:anx_reader/page/settings_page/sync.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/page/settings_page/subpage/log_page.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:provider/provider.dart' as app_provider;
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/get_path/log_file.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:anx_reader/widgets/settings/settings_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// The default method-channel implementation rejects Linux downloads in tests.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _CleanupFailure extends StorageInfo {
  @override
  Future<int?> clearCache() async => null;
}

class _Downloads extends PathProviderPlatform {
  _Downloads(this.root);
  final Directory root;

  @override
  Future<String?> getDownloadsPath() async => root.path;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String key;
  final cache = ReadingCache.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-settings-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = await root.createTemp('cache-');
    testTempDirOverride = await root.createTemp('temp-');
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final title = Book.mock()
        .copyWith(id: -1, title: 'Atlas', filePath: 'file/atlas.epub');
    title.id = await bookDao.save(title);
    key = cacheBookHash(title);
    await File(title.fileFullPath).writeAsString('atlas');
    await File(getBasePath('file/small.epub')).writeAsString('a');
    await File('${testCacheDirOverride!.path}/temp').writeAsString('test');
    await cache.audio(key, 's', () async => Uint8List(5000));
    await cache.write(key, 'a', 'saved', revision: cache.revision);
    await cache.write('missing', 'b', 'retained', revision: cache.revision);
  });
  test('local cache usage does not include other libraries', () async {
    final storage = StorageInfo();
    final dir = testCacheDirOverride!;
    final before = await storage.calculatePathSize(dir, recursive: true);
    expect(before, greaterThan(0));
    final other = File('${dir.path}/anx-cloud/other/img')
      ..createSync(recursive: true);
    other.writeAsStringSync('private cache for another library');
    expect(await storage.calculatePathSize(dir, recursive: true), before);
  });

  tearDown(() async {
    await cache.close();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });
  Widget app(Widget home) => ProviderScope(
          child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        home: home,
      ));

  Future<void> waitFor(WidgetTester t, Finder finder) async {
    for (var i = 0; i < 80 && finder.evaluate().isEmpty; i++) {
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 12)));
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(finder, findsWidgets);
    await t.pumpAndSettle();
  }

  testWidgets(
      'short embedded storage page cleans temporary files, opens cache and shows largest path',
      (t) async {
    Prefs().eInkMode = true;
    await t.binding.setSurfaceSize(const Size(340, 188));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(app(const SettingsPageBody(
        title: 'Storage', isMobile: false, sections: StorageSettings())));
    final clear = find.text('清理 4.00 B');
    await waitFor(t, clear);
    await t.ensureVisible(clear);
    await t.pumpAndSettle();
    await t.tap(clear);
    await waitFor(t, find.text('已释放 4.00 B'));
    expect((await t.runAsync(cache.usage))![key],
        (audioBytes: 5000, translations: 1));
    await t.ensureVisible(find.byType(ReadingCacheTile));
    await t.pumpAndSettle();
    await t.tap(find.byType(ReadingCacheTile));
    await waitFor(t, find.text('朗读音频'));
    expect(t.widget<ReadingCachePage>(find.byType(ReadingCachePage)).audioFirst,
        false);
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    final largest = find.text('atlas.epub');
    // The Windows storage location section can put the lazily built file
    // list beyond the viewport and its cache on short windows.
    final sections = find
        .descendant(
          of: find.byType(StorageSettings),
          matching: find.byType(Scrollable),
        )
        .first;
    await t.scrollUntilVisible(largest, 110, scrollable: sections);
    await t.pumpAndSettle();
    expect(t.getTopLeft(largest).dy,
        lessThan(t.getTopLeft(find.text('small.epub')).dy));
    await t.tap(largest);
    await t.pumpAndSettle();
    expect(
        find.byWidgetPredicate((w) =>
            w is SelectableText && w.data == getBasePath('file/atlas.epub')),
        findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'phone shows cleanup failure on the visible page and supports retry',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 540));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(app(ProviderScope(
      overrides: [storageInfoProvider.overrideWith(_CleanupFailure.new)],
      child: const SettingsPageBody(
          title: 'Storage', isMobile: true, sections: StorageSettings()),
    )));
    final clear = find.text('清理 4.00 B');
    await waitFor(t, clear);
    await Scrollable.ensureVisible(t.element(clear), alignment: 0.5);
    await t.pumpAndSettle();
    await t.tap(clear);
    await t.pumpAndSettle();
    expect(find.textContaining('无法清理临时文件'), findsOneWidget);
    expect(
        t
            .widget<OutlinedButton>(
                find.widgetWithText(OutlinedButton, '清理 4.00 B'))
            .onPressed,
        isNotNull);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'narration shortcut selects only audio and keeps translations for both books',
      (t) async {
    await t.pumpWidget(app(const Scaffold(body: NarrateSettings())));
    await t.pumpAndSettle();
    await t.ensureVisible(find.byType(ReadingCacheTile));
    await t.pumpAndSettle();
    await t.tap(find.byType(ReadingCacheTile));
    await waitFor(t, find.text('Atlas'));
    await t.ensureVisible(find.text('Atlas'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.delete_outline).first);
    await t.pumpAndSettle();
    expect(
        t
            .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
            .map((e) => e.value),
        [true, false]);
    expect(find.textContaining('可能产生费用'), findsOneWidget);
    await t.tap(find.text('确认'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    await waitFor(t, find.text('0 B'));
    final usage = await t.runAsync(cache.usage);
    expect(usage![key], (audioBytes: 0, translations: 1));
    expect(usage['missing'], (audioBytes: 0, translations: 1));
  });

  testWidgets(
      'a log read error is visible and a retry loads the corrected file',
      (t) async {
    final file = (await t.runAsync(getLogFile))!;
    file.writeAsBytesSync([0xff, 0xff]);
    await t.pumpWidget(app(const LogPage()));
    final retry = find.textContaining('无法读取日志');
    await waitFor(t, retry);
    file.writeAsStringSync('INFO^*^2026-01-01^*^ after retry');
    await t.tap(retry);
    await waitFor(t, find.textContaining('after retry'));
    expect(retry, findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('logs show redacted lines and a review warning before export',
      (t) async {
    await t.runAsync(() async {
      await (await getLogFile())
          .writeAsString('INFO^*^2026-01-01^*^ accessKeySecret=hidden');
    });
    await t.pumpWidget(app(const LogPage()));
    await waitFor(t, find.textContaining('[credential]'));
    expect(find.textContaining('hidden'), findsNothing);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pumpAndSettle();
    await t.tap(find.text('导出日志'));
    await waitFor(t, find.textContaining('服务器信息'));
    expect(find.textContaining('自定义文本'), findsOneWidget);
    expect(find.textContaining('INFO^*^2026-01-01^*^ [credential]'),
        findsOneWidget);
    expect(find.textContaining('hidden'), findsNothing);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(find.byType(LogPage), findsOneWidget);
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Downloads(root);
    addTearDown(() => PathProviderPlatform.instance = original);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pumpAndSettle();
    await t.tap(find.text('导出日志'));
    await waitFor(t, find.textContaining('服务器信息'));
    await t.runAsync(() async {
      await (await getLogFile())
          .writeAsString('not reviewed', mode: FileMode.append);
    });
    await t.tap(find.widgetWithText(FilledButton, '导出日志'));
    await waitFor(t, find.textContaining('已保存'));
    final exported = root
        .listSync()
        .whereType<File>()
        .singleWhere((file) => file.path.endsWith('.txt'));
    expect(exported.readAsStringSync(), contains('[credential]'));
    expect(exported.readAsStringSync(), isNot(contains('hidden')));
    expect(exported.readAsStringSync(), isNot(contains('not reviewed')));
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'advanced settings explain restart cleanup, fingerprints and proxy scope',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(app(const Scaffold(body: AdvancedSetting())));
    await waitFor(t, find.text('MD5 统计'));
    expect(find.textContaining('崩溃'), findsOneWidget);
    final old = Prefs().clearLogWhenStart;
    await t.tap(find.text('启动时清空日志'));
    await t.pumpAndSettle();
    expect(Prefs().clearLogWhenStart, !old);
    await t.ensureVisible(find.text('计算缺失的MD5'));
    await t.pumpAndSettle();
    await t.tap(find.text('计算缺失的MD5'));
    await t.pumpAndSettle();
    expect(find.textContaining('不会合并或删除'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    final proxy = find.textContaining('Dart HTTP');
    await t.ensureVisible(proxy);
    await t.pumpAndSettle();
    expect(proxy, findsOneWidget);
    final l = L10n.of(t.element(find.byType(AdvancedSetting)));
    final button = find.text(l.settingsAdvancedHttpProxyConfig);
    await t.ensureVisible(button);
    await t.pumpAndSettle();
    await t.tap(button);
    await t.pumpAndSettle();
    await t.enterText(
        find.byType(TextField).first, 'user:secret@proxy.invalid');
    await t.enterText(find.byType(TextField).at(1), '65536');
    await t.tap(find.text(l.commonSave));
    await t.pumpAndSettle();
    expect(find.text(l.settingsAdvancedHttpProxyInvalidInput).hitTestable(),
        findsOneWidget);
    expect(Prefs().httpProxyHost, isNot(contains('proxy.invalid')));
    await t.enterText(find.byType(TextField).at(1), '8080');
    await t.tap(find.text(l.commonSave));
    await t.pumpAndSettle();
    expect(Prefs().httpProxyHost, 'user:secret@proxy.invalid');
    expect(Prefs().httpProxyPort, 8080);
    expect(find.text('proxy.invalid:8080'), findsOneWidget);
    expect(find.textContaining('secret'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('service data notice opens offline alongside upstream terms',
      (t) async {
    await t.pumpWidget(app(const Scaffold(body: About())));
    await t.pumpAndSettle();
    await t.tap(find.byType(About));
    await waitFor(t, find.text('本版数据去向'));
    expect(find.text('隐私政策'), findsOneWidget);
    expect(find.text('用户服务条款'), findsOneWidget);
    await t.ensureVisible(find.text('本版数据去向'));
    await t.pumpAndSettle();
    await t.tap(find.text('本版数据去向'));
    await t.pumpAndSettle();
    expect(find.textContaining('已开启同步的类别会跟随网页端已配置的服务'), findsOneWidget);
    expect(find.textContaining('设备权限和本机密钥不会上传'), findsOneWidget);
    expect(find.textContaining('云端密钥保留在服务器上'), findsOneWidget);
    expect(find.textContaining('网页服务需单独配置'), findsNothing);
    expect(find.textContaining('接收设置不会打开联网搜索'), findsOneWidget);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'restart required hides the entire old navigator and offline logout is visible',
      (t) async {
    await t.pumpWidget(app(const LibraryRestartGate(
        child: Scaffold(body: Text('old workspace')))));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(LibraryRestartGate)));
    expect(find.text('old workspace'), findsOneWidget);
    LibraryWorkspace.revokePending = true;
    await LibraryWorkspace.scheduleLocal();
    addTearDown(() async {
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    await t.pumpAndSettle();
    expect(find.text('old workspace'), findsNothing);
    expect(find.text(l.cloudReopen), findsOneWidget);
    expect(find.text(l.cloudRevokePending), findsOneWidget);
  });

  testWidgets(
      'cloud settings expose a working local Wi-Fi switch and no ZIP restore',
      (t) async {
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.test',
      'libraryId': 'widget',
      'generation': 'initial',
      'deviceId': 'phone',
      'token': 'fixture'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    addTearDown(() async {
      await LibraryWorkspace.scheduleLocal();
      LibraryWorkspace.simulateRestart();
      await Prefs().initPrefs();
    });
    await t.binding.setSurfaceSize(const Size(320, 480));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(app(const Scaffold(body: SyncSetting())));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(SyncSetting)));
    expect(find.text(l.cloudReturnLocal), findsOneWidget);
    final target = find.text(l.webdavOnlyWifi);
    await t.scrollUntilVisible(target, 160,
        scrollable: find.byType(Scrollable).first);
    await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
    await t.pumpAndSettle();
    final enabled = Prefs().onlySyncWhenWifi;
    final row =
        find.ancestor(of: target, matching: find.byType(SettingsTile)).first;
    await t.tap(find.descendant(of: row, matching: find.byType(Switch)).first);
    await t.pumpAndSettle();
    expect(Prefs().onlySyncWhenWifi, !enabled);
    await t.scrollUntilVisible(find.text(l.exportAndImportExport), 190,
        scrollable: find.byType(Scrollable).first);
    expect(find.text(l.exportAndImportImport), findsNothing);
  });

  testWidgets(
      'small phone opens every direct settings page and reaches its last section',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 480));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Downloads(root);
    addTearDown(() => PathProviderPlatform.instance = original);
    await t.runAsync(() => OcrStore.saveConfig(
        url: 'https://example.invalid', token: '', engine: OcrEngine.mineru));
    await t.pumpWidget(app_provider.ChangeNotifierProvider<Prefs>.value(
      value: Prefs(),
      child: ProviderScope(
          child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('zh', 'CN'),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: const TextScaler.linear(1.5)),
          child: child!,
        ),
        home: const SettingsPage(),
      )),
    ));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(SettingsPage)));
    for (final (title, last) in [
      (l.settingsAppearance, find.text(l.navBarNotes)),
      (l.settingsReading, find.text(l.readingPagePageTurningMethod)),
      (l.comicReadingDefaults, find.byType(Slider)),
      (l.settingsSync, find.text(l.exportAndImportImport)),
      (l.settingsNarrate, find.text(l.settingsNarrateGetVoiceList)),
      (l.settingsTranslate, find.text(l.translationTemplate)),
      (l.ocrSettingsTitle, find.text(l.ocrSettingsCache)),
      (l.settingsAi, find.text(l.commonReset)),
      (l.storage, find.text(l.storageDataFileDetails)),
      (l.settingsAdvanced, find.text(l.viewOnboarding)),
    ]) {
      final tile = find.byWidgetPredicate(
          (w) => w is SettingsPageBuilder && w.title == title);
      await t.scrollUntilVisible(tile, 190,
          scrollable: find.byType(Scrollable).first);
      await t.pumpAndSettle();
      await t.tap(tile);
      await t.pump();
      await t.pump(const Duration(milliseconds: 500));
      expect(find.byType(SettingsPageBody), findsOneWidget, reason: title);
      if (title == l.storage) await waitFor(t, find.text(l.storageTotalSize));
      if (title == l.ocrSettingsTitle) {
        await waitFor(t, find.text(l.commonSave));
      }
      await t.pumpAndSettle();
      final body = t.widget<SettingsPageBody>(find.byType(SettingsPageBody));
      final view = find
          .descendant(
              of: find.byType(body.sections.runtimeType),
              matching: find.byType(Scrollable))
          .first;
      final changes = <String, (String, bool Function())>{
        l.settingsAppearance: (
          l.reduceVibrationFeedback,
          () => Prefs().reduceVibrationFeedback
        ),
        l.settingsReading: (
          l.readingPageAutoMarkSelection,
          () => Prefs().autoMarkSelection
        ),
        l.settingsNarrate: (
          l.allowMixing,
          () => Prefs().allowMixWithOtherAudio
        ),
        l.settingsTranslate: (
          l.readingPageAutoTranslateSelection,
          () => Prefs().autoTranslateSelection
        ),
        l.settingsAi: (l.enterSendsMessage, () => Prefs().enterSendsMessage),
        l.settingsAdvanced: (
          l.settingsAdvancedClearLogWhenStart,
          () => Prefs().clearLogWhenStart
        ),
      };
      if (title == l.settingsSync) {
        expect(find.text(l.cloudConnect), findsOneWidget);
        expect(find.text(l.webdavOnlyWifi), findsNothing);
      }
      if (changes[title] case (final label, final read)) {
        final before = read();
        final row = find
            .ancestor(
                of: find.text(label),
                matching: find.byWidgetPredicate((w) =>
                    w is SettingsTile || w is ListTile || w is SwitchListTile))
            .first;
        final control =
            find.descendant(of: row, matching: find.byType(Switch)).first;
        await t.scrollUntilVisible(find.text(label), 220,
            scrollable: view, maxScrolls: 80);
        await Scrollable.ensureVisible(t.element(control), alignment: 0.5);
        await t.pumpAndSettle();
        await t.tap(control);
        await t.pumpAndSettle();
        expect(t.widget<Switch>(control).value, !before, reason: title);
        expect(read(), !before, reason: title);
      }
      if (title == l.ocrSettingsTitle) {
        await Scrollable.ensureVisible(t.element(find.text(l.commonSave)),
            alignment: 0.5);
        await t.pumpAndSettle();
        await t.tap(find.text(l.commonSave));
        await waitFor(t, find.text(l.commonSaved));
      }
      await t.scrollUntilVisible(last, 260, scrollable: view, maxScrolls: 120);
      await Scrollable.ensureVisible(t.element(last), alignment: 0.5);
      await t.pumpAndSettle();
      expect(last.hitTestable(), findsOneWidget, reason: title);
      expect(t.takeException(), isNull, reason: title);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(SettingsPageBody), findsNothing, reason: title);
    }
  });

  for (final (width, eInk) in [(360.0, false), (960.0, false), (360.0, true)]) {
    testWidgets(
        'storage copy feedback stays in its own page at $width, e-ink=$eInk',
        (t) async {
      await t.binding.setSurfaceSize(Size(width, 630));
      addTearDown(() => t.binding.setSurfaceSize(null));
      Prefs().eInkMode = eInk;
      final messenger = t.binding.defaultBinaryMessenger;
      String? copied;
      bool failCopy = false;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          if (failCopy) throw PlatformException(code: 'clipboard-unavailable');
          copied = call.arguments['text'];
        }
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await t.pumpWidget(app_provider.ChangeNotifierProvider<Prefs>.value(
          value: Prefs(), child: app(const SettingsPage())));
      await t.pumpAndSettle();
      final l = L10n.of(t.element(find.byType(SettingsPage)));
      final list = find
          .descendant(
              of: find.byType(SettingsPage), matching: find.byType(Scrollable))
          .first;
      final storage = find.widgetWithText(SettingsPageBuilder, l.storage);
      await t.scrollUntilVisible(storage, 180, scrollable: list);
      await t.pumpAndSettle();
      await t.tap(storage);
      await t.pump();
      await waitFor(t, find.text(l.storageTotalSize));
      if (eInk) {
        final route = ModalRoute.of(t.element(find.byType(StorageSettings)))!;
        expect(route.transitionDuration, Duration.zero);
        expect(route.reverseTransitionDuration, Duration.zero);
      }
      final file = find.text('atlas.epub');
      final view = find
          .descendant(
              of: find.byType(StorageSettings),
              matching: find.byType(Scrollable))
          .first;
      for (final error in [false, true]) {
        failCopy = error;
        for (var i = 0; i < 16 && file.hitTestable().evaluate().isEmpty; i++) {
          await t.drag(view, const Offset(0, -160));
          await t.pumpAndSettle();
        }
        expect(file.hitTestable(), findsOneWidget);
        await t.tap(file);
        await t.pumpAndSettle();
        await t.tap(find.widgetWithText(FilledButton, l.commonCopy));
        await t.pumpAndSettle();
        final feedback = find.text(error ? l.commonFailed : l.notesPageCopied);
        expect(feedback.hitTestable(), findsOneWidget);
        expect(
            find.ancestor(
                of: feedback, matching: find.byType(SettingsPageBody)),
            findsOneWidget);
        if (!error) {
          expect(copied, getBasePath('file/atlas.epub'));
          await t.pump(const Duration(seconds: 5));
          await t.pumpAndSettle();
        }
      }
      if (width > 600) {
        final next =
            find.widgetWithText(SettingsPageBuilder, l.settingsAdvanced);
        await t.scrollUntilVisible(next, 100, scrollable: list);
        await t.pumpAndSettle();
        await t.tap(next);
      } else {
        await t.binding.handlePopRoute();
      }
      await t.pumpAndSettle();
      expect(find.byType(StorageSettings), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(t.takeException(), isNull);
    });
  }
}
