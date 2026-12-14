import 'dart:io';
import 'dart:ui' as ui;

import 'package:anx_reader/enums/bgimg_type.dart';
import 'package:anx_reader/models/bgimg.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// Sample a small copy on selection, never during layout or a page turn.
class ReadingImage {
  const ReadingImage(this.palette, this.opacity);

  final ReaderPalette palette;
  final double opacity;

  static Future<ReadingImage> match(BgimgModel image, bool night) async {
    final path = night ? image.nightPath ?? image.path : image.path;
    if (image.type == BgimgType.assets) {
      // The bundled sepia night images are fairly light. Show more of the
      // night paper underneath them to protect the contrast of the ink.
      return switch (path.split('/').last) {
        'bg1.jpg' => const ReadingImage(ReaderPalette.sea, .65),
        'bg2.jpg' => const ReadingImage(ReaderPalette.violet, .65),
        'bg3.jpg' => const ReadingImage(ReaderPalette.amber, .45),
        'bg4.jpg' => const ReadingImage(ReaderPalette.clay, .3),
        'bg5.jpg' => const ReadingImage(ReaderPalette.amber, .3),
        _ => const ReadingImage(ReaderPalette.indigo, .45),
      };
    }
    try {
      final file = File('${getBgimgDir().path}${Platform.pathSeparator}$path');
      final codec = await ui.instantiateImageCodec(await file.readAsBytes(),
          targetWidth: 24, targetHeight: 24);
      try {
        final frame = await codec.getNextFrame();
        try {
          final data = await frame.image.toByteData();
          if (data != null) return fromPixels(data.buffer.asUint8List(), night);
        } finally {
          frame.image.dispose();
        }
      } finally {
        codec.dispose();
      }
    } on Exception {
      // If the file disappeared during selection, keep a legible paper.
    }
    return const ReadingImage(ReaderPalette.pine, .3);
  }

  @visibleForTesting
  static ReadingImage fromPixels(Uint8List rgba, bool night) {
    var r = 0, g = 0, b = 0, count = 0;
    var uneven = false;
    for (var i = 0; i + 3 < rgba.length; i += 4) {
      if (rgba[i + 3] < 128) continue;
      r += rgba[i];
      g += rgba[i + 1];
      b += rgba[i + 2];
      count++;
      final luma = (rgba[i] * 3 + rgba[i + 1] * 6 + rgba[i + 2]) ~/ 10;
      if (night ? luma > 85 : luma < 170) uneven = true;
    }
    if (count == 0) return const ReadingImage(ReaderPalette.pine, .3);
    final color = HSLColor.fromColor(
        Color.fromARGB(255, r ~/ count, g ~/ count, b ~/ count));
    final palette = color.saturation < .08
        ? ReaderPalette.pine
        : switch (color.hue) {
            < 25 || >= 335 => ReaderPalette.clay,
            < 65 => ReaderPalette.amber,
            < 165 => ReaderPalette.pine,
            < 205 => ReaderPalette.sea,
            < 255 => ReaderPalette.indigo,
            _ => ReaderPalette.violet,
          };
    return ReadingImage(palette, uneven ? .3 : .8);
  }
}
