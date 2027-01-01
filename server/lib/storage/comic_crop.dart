import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'comic_archive.dart';

/// The confirmation is in the rotated viewer's coordinates. Read only the
/// selected pixels into a fresh frame, dropping metadata and thumbnails.
/// Resize that frame, never the whole page before taking a crop.
Future<Uint8List> comicCrop(
        Uint8List page, int turns, List<int> size, List<int> box) =>
    Isolate.run(() {
      img.Decoder.defaultMaxPixels = ComicArchiveService.maxScanPixels;
      final decoded = img.decodeImage(page, frame: 0);
      if (decoded == null) throw const FormatException();
      final image = decoded.exif.imageIfd.hasOrientation
          ? img.bakeOrientation(decoded)
          : decoded;
      final w = image.width, h = image.height;
      final width = turns.isOdd ? h : w, height = turns.isOdd ? w : h;
      final [sw, sh] = size;
      final [l, t, r, b] = box;
      if (sw < 1 ||
          sh < 1 ||
          l < 0 ||
          t < 0 ||
          r > sw ||
          b > sh ||
          l >= r ||
          t >= b ||
          turns < 0 ||
          turns > 3) {
        throw const FormatException();
      }
      // Older Web clients confirmed the exact display preview dimensions.
      // Permit only that known scale, rounding inwards at the selection edge.
      if (sw != width || sh != height) {
        final preview = comicDisplaySize(width, height);
        if (sw != preview.width || sh != preview.height) {
          throw const FormatException();
        }
      }
      final left = (l * width + sw - 1) ~/ sw;
      final top = (t * height + sh - 1) ~/ sh;
      final right = r * width ~/ sw, bottom = b * height ~/ sh;
      if (left >= right || top >= bottom) throw const FormatException();
      final (x, y, x2, y2) = switch (turns) {
        1 => (top, h - right, bottom, h - left),
        2 => (w - right, h - bottom, w - left, h - top),
        3 => (w - bottom, left, w - top, right),
        _ => (left, top, right, bottom),
      };
      final pixels = img.Image(width: x2 - x, height: y2 - y);
      img.fill(pixels, color: img.ColorRgb8(255, 255, 255));
      img.compositeImage(pixels, image,
          srcX: x, srcY: y, srcW: pixels.width, srcH: pixels.height);
      final output = comicDisplaySize(pixels.width, pixels.height);
      final scaled =
          output.width == pixels.width && output.height == pixels.height
              ? pixels
              : img.copyResize(pixels,
                  width: output.width,
                  height: output.height,
                  interpolation: img.Interpolation.average);
      return img.encodePng(
          turns == 0 ? scaled : img.copyRotate(scaled, angle: turns * 90));
    });
