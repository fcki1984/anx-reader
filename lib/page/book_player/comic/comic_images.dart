import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:flutter/foundation.dart';

/// Owns the decoded frames for one open comic. RawImage borrows these handles.
/// Decode serially so that a fling cannot unpack a whole run of pages at once.
class ComicImages {
  ComicImages(this.archive, {required this.onLoad});

  final ComicArchive archive;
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
      if (_pages[index] == page) {
        page.complete(image);
        onLoad();
      } else {
        image?.dispose();
      }
    });
    return page;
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

  void dispose() {
    for (final frame in _pages.values) {
      frame.dispose();
    }
    _pages.clear();
    unawaited(archive.close());
  }
}

class ComicFrame extends ChangeNotifier {
  ui.Image? image;
  bool loaded = false;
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
