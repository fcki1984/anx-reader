import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('desktop staging isolates a missing file and a pathless picker item',
      () async {
    final root = await Directory.systemTemp.createTemp('anx-stage-');
    testTempDirOverride = root;
    addTearDown(() async {
      testTempDirOverride = null;
      await root.delete(recursive: true);
    });
    final source = File(p.join(root.path, 'original.epub'))
      ..writeAsStringSync('source');
    final batch = await prepareBookImports([
      (path: null, name: 'pathless.mobi'),
      (path: source.path, name: 'original.epub'),
      (path: p.join(root.path, 'missing.txt'), name: 'missing.txt'),
    ], stage: true);
    expect(batch.unavailable, ['pathless.mobi', 'missing.txt']);
    expect(batch.files.single.readAsStringSync(), 'source');
    await releaseImportCopies(batch.files);
    expect(root.listSync().map((entry) => entry.path), [source.path]);
    expect(source.readAsStringSync(), 'source');
  });

  test(
      'simultaneous imports with the same filename keep both originals and separate working copies',
      () async {
    final root = Directory.systemTemp.createTempSync('anx-import-test-');
    testTempDirOverride = root;
    addTearDown(() {
      testTempDirOverride = null;
      root.deleteSync(recursive: true);
    });
    final originals = [
      for (final name in ['a', 'b'])
        File(p.join(root.path, name, 'same.epub'))
          ..createSync(recursive: true)
          ..writeAsStringSync(name),
    ];
    final other = File(p.join(root.path, 'same.epub'))
      ..writeAsStringSync('unrelated');
    final copies = await Future.wait(originals.map((source) =>
        stageBookImport(sourcePath: source.path, fileName: 'same.epub')));
    expect(copies.map((file) => file.path).toSet(), hasLength(2));
    expect(
        copies.map((file) => p.basename(file.path)), everyElement('same.epub'));
    expect(copies.map((file) => file.readAsStringSync()), ['a', 'b']);
    await releaseImportCopies([...copies, ...originals]);
    expect(
        copies.every((c) => !c.existsSync() && !c.parent.existsSync()), isTrue);
    expect(originals.map((file) => file.readAsStringSync()), ['a', 'b']);
    expect(other.readAsStringSync(), 'unrelated');
  });

  test(
      'switching books immediately clears the outline and ignores a late result from the old book',
      () {
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final reading = scope.read(currentReadingProvider.notifier);
    final first = Book.mock().copyWith(id: 1);
    final second = Book.mock().copyWith(id: 2);
    final item = TocItem(
        id: '1',
        href: 'old',
        label: 'Old chapter',
        level: 1,
        startPage: 1,
        startPercentage: 0,
        subitems: const []);
    final toc = scope.read(bookTocProvider.notifier);
    // Standalone PDF readers (including the integration harness) have no
    // CurrentReading while they load their document.
    toc.setToc([item], bookId: 1);
    expect(scope.read(bookTocProvider), [item]);
    reading.start(CurrentReadingState(book: first));
    expect(scope.read(bookTocProvider), isEmpty);
    toc.setToc([item], bookId: 1);
    reading.update(percentage: .32);
    expect(scope.read(bookTocProvider), [item]);
    reading.start(CurrentReadingState(book: second));
    expect(scope.read(bookTocProvider), isEmpty);
    toc.setToc([item], bookId: 1);
    expect(scope.read(bookTocProvider), isEmpty);
    toc.setToc([item], bookId: 2);
    expect(scope.read(bookTocProvider), [item]);
    reading.finish();
    expect(scope.read(bookTocProvider), isEmpty);
  });
}
