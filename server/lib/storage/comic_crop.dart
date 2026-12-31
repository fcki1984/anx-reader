import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Only copy pixels from the confirmed rectangle, never EXIF, embedded
/// thumbnails or the source frame. Coordinates match the browser preview.
Future<Uint8List> comicCrop(
        Uint8List page, int turns, List<int> size, List<int> box) =>
    Isolate.run(() {
      img.Decoder.defaultMaxPixels = 4000000;
      final decoded = img.decodeImage(page, frame: 0);
      if (decoded == null) throw const FormatException();
      var image = img.bakeOrientation(decoded);
      if (turns != 0) image = img.copyRotate(image, angle: turns * 90);
      final [left, top, right, bottom] = box;
      if (size[0] != image.width ||
          size[1] != image.height ||
          left < 0 ||
          top < 0 ||
          right > image.width ||
          bottom > image.height ||
          left >= right ||
          top >= bottom) throw const FormatException();
      final pixels = img.Image(width: right - left, height: bottom - top);
      img.fill(pixels, color: img.ColorRgb8(255, 255, 255));
      img.compositeImage(pixels, image,
          srcX: left, srcY: top, srcW: pixels.width, srcH: pixels.height);
      return img.encodePng(pixels);
    });
