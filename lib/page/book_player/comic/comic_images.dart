import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:flutter/foundation.dart';

import 'comic_margins.dart';

/// Owns the decoded frames for one open comic. RawImage borrows these handles.
/// Decode serially so that a fling cannot unpack a whole run of pages at once.
class ComicImages {
  ComicImages(this.archive, {required this.onLoad, required this.trim});

  final ComicArchive archive;
  final bool trim;
  final VoidCallback onLoad;
  final _pages = <int, ComicFrame>{};
  Future<void> _pending = Future.value();

  int get length => archive.length;
  ui.Image? imageAt(int index) => _pages[index]?.image;

  ComicFrame request(int index) {
    final existing = _pages.remove(index);
    if (existing != null) return _pages[index] = existing;
    final page = _pages[index] = ComicFrame();
    _pending = _pending.then((_) async {
      _trim();
      if (_pages[index] != page) return;
      ui.Image? image;
      try {
        final bytes = await archive.page(index);
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        final codec = await ui.instantiateImageCodecWithSize(
          buffer,
          getTargetSize: targetSize,
        );
        try {
          image = (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } catch (_) {
        // Keep the broken page in its original position, including in strips.
      }
      if (trim && image != null && _pages[index] == page) {
        try {
          final bytes =
              await image.toByteData(format: ui.ImageByteFormat.rawRgba);
          if (bytes != null) {
            page.crop = await _crop(
                bytes.buffer.asUint8List(), image.width, image.height);
          }
        } catch (_) {
          // A failed readback must never turn a valid scan into a broken page.
        }
      }
      if (_pages[index] == page) {
        page.complete(image);
        onLoad();
      } else {
        image?.dispose();
      }
    });
    return page;
  }

  static Future<ui.Rect?> _crop(Uint8List bytes, int w, int h) async {
    final data = TransferableTypedData.fromList([bytes]);
    final edges = await Isolate.run(
        () => comicMargins(data.materialize().asUint8List(), w, h));
    if (edges == null) return null;
    return ui.Rect.fromLTRB(edges.left.toDouble(), edges.top.toDouble(),
        (w - edges.right).toDouble(), (h - edges.bottom).toDouble());
  }

  /// About 16 MiB per full-sized scan. Also limit very tall webtoon panels.
  static ui.TargetImageSize targetSize(int width, int height) {
    final scale =
        min(8192 / max(width, height), sqrt(4000000 / (width * height)));
    if (scale >= 1) return const ui.TargetImageSize();
    return ui.TargetImageSize(
      width: max(1, (width * scale).floor()),
      height: max(1, (height * scale).floor()),
    );
  }

  void _trim() {
    // The strip can contain several small images at once. Keep visible tiles
    // and at most three recently requested frames, including our prefetch.
    for (final index in _pages.keys.take(max(0, _pages.length - 3)).toList()) {
      if (!_pages[index]!.inUse) _pages.remove(index)!.dispose();
    }
  }

  void dispose({bool closeArchive = true}) {
    for (final frame in _pages.values) {
      frame.dispose();
    }
    _pages.clear();
    if (closeArchive) unawaited(archive.close());
  }
}

class ComicFrame extends ChangeNotifier {
  ui.Image? image;
  ui.Rect? crop;
  bool loaded = false;
  ui.Rect? get bounds => image == null
      ? null
      : crop ??
          ui.Rect.fromLTWH(
              0, 0, image!.width.toDouble(), image!.height.toDouble());
  bool get portrait => image != null && image!.width <= image!.height;
  bool get inUse => hasListeners;

  void complete(ui.Image? value) {
    image = value;
    loaded = true;
    notifyListeners();
  }

  @override
  void dispose() {
    image?.dispose();
    super.dispose();
  }
}
