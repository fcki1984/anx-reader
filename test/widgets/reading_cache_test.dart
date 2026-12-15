import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final cache = ReadingCache.instance;
  late String book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-cache-ui-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = Directory('${root.path}/cache');
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final title =
        Book.mock().copyWith(id: -1, title: 'Atlas', filePath: 'atlas.epub');
    title.id = await bookDao.save(title);
    book = cacheBookHash(title);
    await cache.audio(book, 's', () async => Uint8List(5000));
    await cache.write(book, 'a', 'saved', revision: cache.revision);
    await cache.write('missing', 'b', 'retained', revision: cache.revision);
  });
  tearDown(() async {
    await cache.close();
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });
  testWidgets(
      'a narrow screen supports changing limits and clearing only selected data',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: const ReadingCachePage(),
    )));
    Future<void> wait() async {
      for (var i = 0; i < 80; i++) {
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await t.pump(const Duration(milliseconds: 100));
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty) break;
      }
      await t.pumpAndSettle();
    }

    await wait();
    expect(find.text('2 条'), findsOneWidget);
    expect(find.text('256 MB'), findsOneWidget);
    await t.tap(find.text('256 MB'));
    await t.pumpAndSettle();
    await t.tap(find.text('64 MB'));
    await wait();
    expect(find.text('64 MB'), findsOneWidget);
    await t.ensureVisible(find.text('Atlas'));
    await t.pumpAndSettle();
    await t.tap(find.byIcon(Icons.delete_outline).first);
    await t.pumpAndSettle();
    await t.tap(find.byType(CheckboxListTile).last);
    await t.tap(find.text('确认'));
    await wait();
    final usage = await t.runAsync(cache.usage);
    expect(usage![book], (audioBytes: 0, translations: 1));
    expect(usage.length, 2);
    await t.tap(find.text('清空缓存'));
    await t.pumpAndSettle();
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect((await t.runAsync(cache.usage))!.length, 2);
    await t.tap(find.text('清空缓存'));
    await t.pumpAndSettle();
    await t.tap(find.text('确认'));
    await wait();
    expect(await t.runAsync(cache.usage), isEmpty);
    expect(await t.runAsync(bookDao.selectNotDeleteBooks), hasLength(1));
    expect(t.takeException(), isNull);
  });
}
