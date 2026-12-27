import 'dart:typed_data';
import 'dart:math' as math;

import 'package:image/image.dart' as img;

/// Coordinates are relative to the rendered page or to a cropped image.
class Rect {
  const Rect.fromLTRB(this.left, this.top, this.right, this.bottom);
  const Rect.fromLTWH(double x, double y, double w, double h)
      : this.fromLTRB(x, y, x + w, y + h);
  static const zero = Rect.fromLTRB(0, 0, 0, 0);
  final double left, top, right, bottom;
  double get width => right - left;
  double get height => bottom - top;
  bool get isEmpty => width <= 0 || height <= 0;
  bool get isFinite =>
      left.isFinite && top.isFinite && right.isFinite && bottom.isFinite;
  Rect intersect(Rect other) => Rect.fromLTRB(
      math.max(left, other.left),
      math.max(top, other.top),
      math.min(right, other.right),
      math.min(bottom, other.bottom));
}

/// A recognized line in page coordinates, normalized to the unit square.
class OcrLine {
  const OcrLine(
      {required this.text, required this.box, this.charBoxes = const []});

  final String text;
  final Rect box;
  final List<Rect> charBoxes;
}

/// Remote OCR usually returns a tight line box. Approximate horizontal
/// character positions using the image we actually sent, before mapping
/// the crop back to the page. Never replace a provider's character boxes.
List<OcrLine> locateOcrCharacters((Uint8List, List<OcrLine>) input) {
  final (png, lines) = input;
  if (lines.isEmpty) return lines;
  final image = img.decodePng(png);
  if (image == null) return lines;
  return locateOnImage(image, lines);
}

List<OcrLine> locateOnImage(img.Image image, List<OcrLine> lines) {
  // Bound work even for overlapping or malformed remote line boxes.
  var remaining = image.width * image.height * 3;
  return lines.map((line) {
    final box = line.box;
    if (box.isEmpty ||
        line.charBoxes.isNotEmpty ||
        line.text.length > 512 ||
        box.width * image.width < box.height * image.height ||
        line.text.contains('\n')) {
      return line;
    }
    final left = (box.left * image.width).floor().clamp(0, image.width);
    final right = (box.right * image.width).ceil().clamp(0, image.width);
    final top = (box.top * image.height).floor().clamp(0, image.height);
    final bottom = (box.bottom * image.height).ceil().clamp(0, image.height);
    if (right <= left || bottom <= top) return line;
    remaining -= (right - left) * (bottom - top);
    if (remaining < 0) return line;
    final letters = line.text.runes.toList();
    if (letters.length < 2 || right - left < letters.length * 2) return line;
    // Find uninterrupted runs of ink by projecting each column onto the
    // baseline. A narrow letter must not take as much space as a wide one.
    final runs = <(int, int)>[];
    int? start;
    for (var x = left; x < right; x++) {
      var ink = false;
      for (var y = top; y < bottom; y++) {
        final pixel = image.getPixel(x, y);
        if ((image.numChannels < 3
                ? pixel.rNormalized
                : pixel.luminanceNormalized) <
            .62) {
          ink = true;
          break;
        }
      }
      if (ink) {
        start ??= x;
      } else if (start != null) {
        runs.add((start, x));
        start = null;
      }
    }
    if (start != null) runs.add((start, right));
    if (runs.length < 2) return line;
    Rect glyph(num x, num end) => Rect.fromLTRB(
        (x / image.width).clamp(box.left, box.right),
        box.top,
        (end / image.width).clamp(box.left, box.right),
        box.bottom);
    final boxes = <Rect>[];
    if (_han.hasMatch(line.text)) {
      // Full-width terminal punctuation often occupies just the left part
      // of its cell. Do not spread the missing half across the entire line.
      if (!_onlyCjk.hasMatch(line.text) || !_terminal.hasMatch(line.text)) {
        return line;
      }
      final pitch = (runs.last.$2 - runs.first.$1) / (letters.length - .5);
      if (pitch < (bottom - top) * .55 || pitch > (bottom - top) * 1.6) {
        return line;
      }
      for (var i = 0; i < letters.length; i++) {
        boxes.add(
            glyph(runs.first.$1 + i * pitch, runs.first.$1 + (i + 1) * pitch));
      }
    } else {
      if (!_latin.hasMatch(line.text)) return line;
      final words = line.text.split(' ');
      if (words.any((w) => w.isEmpty) || runs.length < words.length) {
        return line;
      }
      final gaps = [
        for (var i = 1; i < runs.length; i++) (i, runs[i].$1 - runs[i - 1].$2)
      ]..sort((a, b) => b.$2.compareTo(a.$2));
      final splits = gaps.take(words.length - 1).map((e) => e.$1).toList()
        ..sort();
      splits.add(runs.length);
      var begin = 0;
      for (final (index, word) in words.indexed) {
        final end = splits[index];
        final x = runs[begin].$1;
        final stop = runs[end - 1].$2;
        if (begin != 0) boxes.add(glyph(runs[begin - 1].$2, x));
        if (end - begin == word.length) {
          for (final run in runs.getRange(begin, end)) {
            boxes.add(glyph(run.$1, run.$2));
          }
        } else {
          // Ligatures and touching characters can obscure a boundary.
          // Keep the approximation within this word only.
          final widths = word
              .split('')
              .map((letter) => _narrow.hasMatch(letter)
                  ? .5
                  : 'frt'.contains(letter)
                      ? .7
                      : 1.0)
              .toList();
          final unit = (stop - x) / widths.reduce((a, b) => a + b);
          if (unit < 2) return line;
          var edge = x.toDouble();
          for (final weight in widths) {
            final next = edge + weight * unit;
            boxes.add(glyph(edge, next));
            edge = next;
          }
        }
        begin = end;
      }
    }
    if (boxes.length != letters.length || boxes.any((b) => b.isEmpty)) {
      return line;
    }
    return OcrLine(text: line.text, box: box, charBoxes: boxes);
  }).toList();
}

final _han = RegExp(r'\p{Script=Han}', unicode: true);
final _onlyCjk =
    RegExp(r'^[\p{Script=Han}\u3000-\u303f\uff01-\uff60“”‘’]+$', unicode: true);
final _terminal = RegExp(r'[。，、；：]$');
final _latin = RegExp(r'^[ -~]+$');

final _narrow = RegExp(r'[.,:;!ilI]');
