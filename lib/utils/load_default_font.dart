import 'dart:io';

import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:flutter/services.dart';

const defaultFontName = 'SourceHanSerifSC-Regular.otf';

Future<Uint8List> defaultFontBytes() async => Uint8List.sublistView(
    await rootBundle.load('assets/fonts/$defaultFontName'));

Future<void> loadDefaultFont() async {
  final fontFile = File('${getFontDir().path}/$defaultFontName');
  if (fontFile.existsSync()) return;
  final bundled = await defaultFontBytes();
  if (!fontFile.existsSync()) {
    fontFile.writeAsBytesSync(bundled);
  }
}
