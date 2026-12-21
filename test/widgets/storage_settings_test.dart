import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/advanced.dart';
import 'package:anx_reader/page/settings_page/narrate.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/storege.dart';
import 'package:anx_reader/page/settings_page/subpage/log_page.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/get_path/log_file.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:flutter/material.dart';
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
    await t.pumpAndSettle();
    expect(find.textContaining('服务器信息'), findsOneWidget);
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(find.byType(LogPage), findsOneWidget);
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Downloads(root);
    addTearDown(() => PathProviderPlatform.instance = original);
    await t.tap(find.byIcon(Icons.more_vert));
    await t.pumpAndSettle();
    await t.tap(find.text('导出日志'));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(FilledButton, '导出日志'));
    await waitFor(t, find.textContaining('已保存'));
    final exported = root
        .listSync()
        .whereType<File>()
        .singleWhere((file) => file.path.endsWith('.txt'));
    expect(exported.readAsStringSync(), contains('[credential]'));
    expect(exported.readAsStringSync(), isNot(contains('hidden')));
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
    expect(find.textContaining('明文密钥'), findsOneWidget);
    expect(find.textContaining('接收设置不会打开联网搜索'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
