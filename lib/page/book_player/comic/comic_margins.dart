import 'dart:math';
import 'dart:typed_data';

/// Coordinates in the already decoded frame. Never crop through ink, even a
/// single edge pixel. Leave a small safety margin around the visible content.
({int left, int top, int right, int bottom})? comicMargins(
    Uint8List rgba, int width, int height) {
  if (width < 32 || height < 32 || rgba.length != width * height * 4) {
    return null;
  }
  bool white(int pixel) {
    final i = pixel * 4;
    return rgba[i] >= 249 &&
        rgba[i + 1] >= 249 &&
        rgba[i + 2] >= 249 &&
        rgba[i + 3] == 255;
  }

  int edge(int origin, int step, int stride, int length, int depth) {
    // A broad empty area may be part of the drawing or a blank page.
    for (var n = 0; n <= depth ~/ 5; n++) {
      var pixel = origin + n * step;
      for (var j = 0; j < length; j++, pixel += stride) {
        if (!white(pixel)) return max(0, n - max(2, depth ~/ 250));
      }
    }
    return -1;
  }

  final left = edge(0, 1, width, height, width);
  final right = edge(width - 1, -1, width, height, width);
  final top = edge(0, width, 1, width, height);
  final bottom = edge(width * (height - 1), -width, 1, width, height);
  if ([left, right, top, bottom].contains(-1) ||
      left + right + top + bottom == 0) {
    return null;
  }
  return (left: left, top: top, right: right, bottom: bottom);
}
