import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_reader/service/reading_cache.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/storage_info.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Directory cache;
  late ProviderContainer container;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('storage-info-');
    cache = Directory('${root.path}/cache')..createSync();
    testDocumentsPathOverride = '${root.path}/documents';
    testCacheDirOverride = cache;
    await Directory(testDocumentsPathOverride!).create(recursive: true);
    container = ProviderContainer();
  });

  tearDown(() async {
    container.dispose();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test('local cleanup cannot erase a cloud reading cache', () async {
    final other =
        File('${cache.path}/anx-cloud/other/${ReadingCache.fileName}');
    await other.create(recursive: true);
    await other.writeAsString('offline');
    final notifier = container.read(storageInfoProvider.notifier);
    expect(await notifier.clearCache(), 0);
    expect(await other.readAsString(), 'offline');
  });

  test('cleanup survives leaving storage and runs once across a quick reopen',
      () async {
    final temp = File('${cache.path}/temporary.bin');
    await temp.writeAsBytes([1, 2, 3]);
    final subscription = container.listen(storageInfoProvider, (_, __) {});
    await container.read(storageInfoProvider.future);
    final notifier = container.read(storageInfoProvider.notifier);
    final task = notifier.clearCache();
    subscription.close();
    await container.pump();
    final reopened = container.listen(storageInfoProvider, (_, __) {});
    addTearDown(reopened.close);
    final sameTask = container.read(storageInfoProvider.notifier).clearCache();
    expect(await Future.wait([task, sameTask]), [3, 3]);
    expect(sameTask, same(task));
    expect(
        (await container.read(storageInfoProvider.future)).clearableCacheSize,
        0);
    expect(await temp.exists(), isFalse);
  });

  test('ordinary cleanup preserves reading cache and reports freed bytes',
      () async {
    final reading = File('${cache.path}/epub_translations.db');
    await reading.writeAsBytes(List.filled(37, 1));
    final temporary = File('${cache.path}/temporary.bin');
    await temporary.writeAsBytes(List.filled(19, 2));
    await File('${cache.path}/ai_history.json').writeAsString('[]');
    final oldImage = File('${cache.path}/ai_history_images/old.png')
      ..parent.createSync(recursive: true);
    await oldImage.writeAsBytes([8, 7, 6]);

    final notifier = container.read(storageInfoProvider.notifier);
    final freed = await notifier.clearCache();

    expect(freed, 19);
    expect(await reading.readAsBytes(), List.filled(37, 1));
    expect(await temporary.exists(), isFalse);
    expect(
      await File('$testDocumentsPathOverride/ai_history_images/old.png')
          .readAsBytes(),
      [8, 7, 6],
    );
    final info = await container.read(storageInfoProvider.future);
    // The originals remain protected even after migration (37 + 2 + 3).
    expect(info.cacheSize, 42);
    expect(await oldImage.readAsBytes(), [8, 7, 6]);
    expect(info.clearableCacheSize, 0);
  });

  test('two books remain available offline after cleanup, clear audio for one',
      () async {
    final store = ReadingCache(path: '${cache.path}/${ReadingCache.fileName}');
    addTearDown(store.close);
    for (final book in ['a', 'b']) {
      await store.write(book, 'digest', 'translation-$book',
          revision: store.revision);
      await store.audio(
          book, 'clip', () async => Uint8List.fromList(book.codeUnits));
    }
    await File('${cache.path}/temp-file').writeAsBytes([1, 2, 3]);
    final notifier = container.read(storageInfoProvider.notifier);
    expect(await notifier.clearCache(), 3);
    await store.close();
    for (final book in ['a', 'b']) {
      expect(await store.read(book, 'digest', null), 'translation-$book');
      expect(
          await store.audio(
              book, 'clip', () async => throw StateError('offline')),
          book.codeUnits);
    }
    await store.clear(book: 'a', kind: ReadingCacheKind.audio);
    expect(await store.usage(), {
      'a': (translations: 1, audioBytes: 0),
      'b': (translations: 1, audioBytes: 1),
    });
  });

  test('migration failure leaves legacy session images and cache untouched',
      () async {
    final legacyHistory = File('${cache.path}/ai_history.json');
    await legacyHistory.writeAsString(jsonEncode([]));
    final image = File('${cache.path}/ai_history_images/old.png')
      ..parent.createSync(recursive: true);
    await image.writeAsBytes([1, 2, 3, 4]);
    final temporary = File('${cache.path}/temporary.bin');
    await temporary.writeAsBytes([5, 6]);
    // Make the destination unusable so importing history and its images fails.
    final blockedDocuments = File('${root.path}/blocked')
      ..writeAsStringSync('x');
    testDocumentsPathOverride = blockedDocuments.path;

    final freed =
        await container.read(storageInfoProvider.notifier).clearCache();

    expect(freed, isNull);
    expect(await legacyHistory.readAsString(), jsonEncode([]));
    expect(await image.readAsBytes(), [1, 2, 3, 4]);
    expect(await temporary.readAsBytes(), [5, 6]);
  });
}
