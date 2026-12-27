import 'dart:typed_data';
import 'dart:ui';

import 'package:anx_sync_core/pdf_ocr_geometry.dart' as shared;

import 'ocr_types.dart';

Rect _rect(shared.Rect box) =>
    Rect.fromLTRB(box.left, box.top, box.right, box.bottom);
shared.Rect _shared(Rect box) =>
    shared.Rect.fromLTRB(box.left, box.top, box.right, box.bottom);

List<OcrLine> fromSharedLines(List<shared.OcrLine> lines) => [
      for (final line in lines)
        OcrLine(
            text: line.text,
            box: _rect(line.box),
            charBoxes: line.charBoxes.map(_rect).toList()),
    ];

List<OcrLine> locateOcrCharacters((Uint8List, List<OcrLine>) input) {
  final (png, lines) = input;
  final source = [
    for (final line in lines)
      shared.OcrLine(
          text: line.text,
          box: _shared(line.box),
          charBoxes: line.charBoxes.map(_shared).toList())
  ];
  final result = shared.locateOcrCharacters((png, source));
  return [
    for (final (index, line) in result.indexed)
      if (identical(line, source[index]))
        lines[index]
      else
        fromSharedLines([line]).single
  ];
}
