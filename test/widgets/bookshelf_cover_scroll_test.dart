import 'dart:io';
import 'dart:math' as math;

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

// Count actual file loader calls, excluding filesystem metadata checks and
// cache hits. Decode completion and resident cache size are measured separately.
class _CoverCache extends ImageCache {
  int loads = 0;
  @override
  ImageStreamCompleter? putIfAbsent(
      Object key, ImageStreamCompleter Function() loader,
      {ImageErrorListener? onError}) {
    return super.putIfAbsent(key, () {
      if (key is FileImage || key is ResizeImageKey) loads++;
      return loader();
    }, onError: onError);
  }
}

class _Binding extends AutomatedTestWidgetsFlutterBinding {
  @override
  ImageCache createImageCache() => _CoverCache();
}

void main() {
  _Binding();
  testWidgets('scroll past 100 covers and return', (tester) async {
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetDevicePixelRatio);
    final cache = imageCache as _CoverCache;
    final original = documentPath;
    final dir = Directory.systemTemp.createTempSync('anx-cover-');
    documentPath = dir.path;
    addTearDown(() {
      documentPath = original;
      cache.clear();
      cache.clearLiveImages();
      dir.deleteSync(recursive: true);
    });
    final bytes = img.encodePng(img.Image(width: 800, height: 1200));
    final books = List.generate(100, (i) {
      final path = 'cover-$i.png';
      File(getBasePath(path)).writeAsBytesSync(bytes);
      return Book.mock()
        ..id = i + 1
        ..coverPath = path;
    });
    final controller = ScrollController();
    addTearDown(controller.dispose);
    final startRss = ProcessInfo.currentRss;
    int peakRss = startRss;
    await tester.pumpWidget(MaterialApp(
        home: Center(
            child: SizedBox(
                width: 400,
                height: 600,
                child: GridView.builder(
                  controller: controller,
                  itemCount: books.length,
                  cacheExtent: 0,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                      crossAxisCount: 4, childAspectRatio: 2 / 3),
                  itemBuilder: (_, i) => BookCover(book: books[i]),
                )))));
    Future<void> settle() async {
      await tester.pump();
      for (int count = 0; count < 200 && cache.pendingImageCount > 0; count++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(cache.pendingImageCount, 0);
      peakRss = math.max(peakRss, ProcessInfo.currentRss);
    }

    await settle();
    Future<void> scroll(double position) async {
      controller.jumpTo(position);
      await settle();
    }

    final last = controller.position.maxScrollExtent;
    for (double y = 600; y < last; y += 600) {
      await scroll(y);
    }
    await scroll(last);
    final firstPass = cache.loads;
    for (double y = last - 600; y > 0; y -= 600) {
      await scroll(y);
    }
    await scroll(0);
    debugPrint(
        '100 covers: forward=$firstPass, back=${cache.loads - firstPass}, cached=${cache.currentSize}, bytes=${cache.currentSizeBytes}, max sampled RSS delta=${peakRss - startRss}');
    expect(firstPass, 100);
    expect(cache.currentSize, 100);
    expect(cache.loads, 100);
    // 100×150 logical pixels at 3×, rounded up to 64-pixel buckets.
    // 320×480 (the original image aspect) is sufficient for each cell.
    expect(cache.currentSizeBytes, 100 * 320 * 480 * 4);
  });
}
