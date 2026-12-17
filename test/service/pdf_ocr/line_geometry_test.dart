import 'dart:ui';

import 'package:anx_reader/page/book_player/pdf/pdf_ocr_selection.dart';
import 'package:anx_reader/service/pdf_ocr/line_geometry.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  List<OcrLine> render(OcrLine line, List<(int, int)> runs,
      {int channels = 3}) {
    final sample = img.Image(width: 100, height: 20, numChannels: channels)
      ..clear(img.ColorRgb8(255, 255, 255));
    for (final (start, end) in runs) {
      img.fillRect(sample,
          x1: start, y1: 3, x2: end - 1, y2: 16, color: img.ColorRgb8(0, 0, 0));
    }
    return locateOcrCharacters((img.encodePng(sample), [line]));
  }

  String select(List<OcrLine> lines, double x) {
    final point = Offset(x / 100, .5);
    final s = OcrSelection.hitTest(1, lines, point)!;
    for (final leading in [true, false]) {
      s.move(leading: leading, point: point, pageSize: const Size(100, 20));
    }
    return s.text;
  }

  test('a narrow final punctuation mark does not shorten all Han cells', () {
    const row = OcrLine(text: '阅读札记。', box: Rect.fromLTRB(0, 0, .89, 1));
    for (final channels in [1, 3, 4]) {
      final lines = render(
          row, [(1, 19), (21, 39), (41, 59), (61, 79), (82, 89)],
          channels: channels);
      expect(lines.single.charBoxes, hasLength(5));
      expect(select(lines, 75), '记');
      expect(select(lines, 86), '。');
    }
  });
  test('variable width glyphs and spaces stay near the ink', () {
    const row = OcrLine(text: 'Wi il', box: Rect.fromLTRB(0, 0, .8, 1));
    final lines = render(row, [(2, 39), (41, 46), (66, 70), (75, 79)]);
    expect(select(lines, 34), 'W');
    expect(select(lines, 43), 'i');
    expect(select(lines, 55), ' ');
    expect(select(lines, 77), 'l');
  });
  test('blank input, vertical text and supplied positions remain intact', () {
    const row = OcrLine(text: 'AB', box: Rect.fromLTRB(0, 0, 1, 1));
    const vertical = OcrLine(text: '上下', box: Rect.fromLTRB(0, 0, .12, 1));
    const precise = OcrLine(
        text: 'AB',
        box: Rect.fromLTRB(0, 0, 1, 1),
        charBoxes: [Rect.fromLTRB(0, 0, .42, 1), Rect.fromLTRB(.42, 0, 1, 1)]);
    expect(render(row, []).single, same(row));
    for (final line in [vertical, precise]) {
      expect(render(line, [(0, 4), (6, 9)]).single, same(line));
    }
  });
}
