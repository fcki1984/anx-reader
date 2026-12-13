import 'package:anx_reader/enums/bgimg_alignment.dart';
import 'package:anx_reader/enums/bgimg_type.dart';
import 'package:anx_reader/models/bgimg.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:flutter/material.dart';

/// Named papers can follow app colors or keep one palette across app changes.
/// The selected ReadTheme still carries concrete colors for earlier clients.
class ReadingPaper {
  static const app = 'app';
  static const _prefix = 'assets/images/bgimg/paper_';
  static const plain = BgimgModel(
      type: BgimgType.none, path: 'none', alignment: BgimgAlignment.center);

  final String id;
  final Color seed;
  final ReaderPalette? palette;
  const ReadingPaper._(this.id, this.seed, this.palette);

  factory ReadingPaper.match(Color seed) =>
      ReadingPaper._(app, seed, ReaderPalette.fromSeed(seed));

  factory ReadingPaper.fixed(ReaderPalette palette) =>
      ReadingPaper._(palette.name, Color(palette.seed), palette);

  static ReadingPaper? resolve(String? id, Color seed) {
    if (id == app) return ReadingPaper.match(seed);
    final value = ReaderPalette.values.where((p) => p.name == id).firstOrNull;
    return value == null ? null : ReadingPaper.fixed(value);
  }

  static bool isTexture(BgimgModel image) =>
      image.type == BgimgType.assets && image.path.startsWith(_prefix);

  BgimgModel get texture {
    final name = palette?.name;
    if (name == null) return plain;
    return BgimgModel(
        type: BgimgType.assets,
        path: '$_prefix$name.jpg',
        nightPath: '$_prefix${name}_night.jpg',
        alignment: BgimgAlignment.center);
  }

  ReadTheme colors(bool dark) {
    final colors = palette;
    if (colors != null) {
      return ReadTheme(
        paper: id,
        backgroundColor: (dark ? colors.nightBackground : colors.background)
            .toRadixString(16),
        textColor: (dark ? colors.nightInk : colors.ink).toRadixString(16),
        backgroundImagePath: '',
      );
    }
    final generated = ColorScheme.fromSeed(
        seedColor: seed, brightness: dark ? Brightness.dark : Brightness.light);
    return ReadTheme(
      paper: id,
      backgroundColor: generated.surface.toARGB32().toRadixString(16),
      textColor: generated.onSurface.toARGB32().toRadixString(16),
      backgroundImagePath: '',
    );
  }
}
