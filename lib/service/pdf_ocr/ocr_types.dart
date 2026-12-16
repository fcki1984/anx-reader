import 'dart:ui';

/// A recognized line in page coordinates, normalized to the unit square.
class OcrLine {
  const OcrLine(
      {required this.text, required this.box, this.charBoxes = const []});

  final String text;
  final Rect box;
  final List<Rect> charBoxes;
}
