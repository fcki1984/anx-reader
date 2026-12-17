import 'dart:math' as math;

import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter/material.dart';

/// Geometry is in PDF page coordinates, before reader rotation or zoom.
class OcrSelection {
  OcrSelection._(this.page, this._glyphs, this.start, this.end);

  final int page;
  final List<({int line, String text, Rect box})> _glyphs;
  int start;
  int end;

  static OcrSelection? hitTest(int page, List<OcrLine> lines, Offset point) {
    final glyphs = <({int line, String text, Rect box})>[];
    int? first;
    int? last;
    for (final (index, line) in lines.indexed) {
      final runes = line.text.runes.toList();
      final box = line.box;
      if (runes.isEmpty || box.isEmpty) continue;
      if (first == null && box.contains(point)) {
        first = glyphs.length;
        last = first + runes.length - 1;
      }
      final vertical = box.height > box.width * 2;
      for (int i = 0; i < runes.length; i++) {
        final a = i / runes.length;
        final b = (i + 1) / runes.length;
        final rect = line.charBoxes.length == runes.length
            ? line.charBoxes[i]
            : vertical
                ? Rect.fromPoints(box.topLeft.translate(0, box.height * a),
                    box.topRight.translate(0, box.height * b))
                : Rect.fromPoints(box.topLeft.translate(box.width * a, 0),
                    box.bottomLeft.translate(box.width * b, 0));
        glyphs
            .add((line: index, text: String.fromCharCode(runes[i]), box: rect));
      }
    }
    return first == null ? null : OcrSelection._(page, glyphs, first, last!);
  }

  String get text {
    final buffer = StringBuffer();
    for (int i = start; i <= end; i++) {
      if (i > start && _glyphs[i - 1].line != _glyphs[i].line) buffer.writeln();
      buffer.write(_glyphs[i].text);
    }
    return buffer.toString();
  }

  List<Rect> get boxes {
    final result = <Rect>[];
    for (int i = start; i <= end; i++) {
      final glyph = _glyphs[i];
      if (i == start || glyph.line != _glyphs[i - 1].line) {
        result.add(glyph.box);
      } else {
        result.last = result.last.expandToInclude(glyph.box);
      }
    }
    return result;
  }

  void move(
      {required bool leading, required Offset point, required Size pageSize}) {
    double distance = double.infinity;
    for (var i = 0; i < _glyphs.length; i++) {
      final box = _glyphs[i].box;
      // A point inside a wide glyph can be closer to a narrow neighbor's
      // center. Prefer the actual ink box before comparing distances.
      final diff = box.contains(point) ? Offset.zero : box.center - point;
      final d = diff.scale(pageSize.width, pageSize.height).distanceSquared;
      if (d >= distance) continue;
      distance = d;
      if (leading) {
        start = math.min(i, end);
      } else {
        end = math.max(i, start);
      }
    }
  }
}

class PdfOcrSelectionOverlay extends StatefulWidget {
  const PdfOcrSelectionOverlay({
    super.key,
    required this.selection,
    required this.pageSize,
    required this.toScreen,
    required this.toPage,
    required this.buildMenu,
    required this.onDismiss,
  });

  final OcrSelection selection;
  final Size pageSize;
  final Offset Function(Offset point) toScreen;
  final Offset Function(Offset point) toPage;
  final Widget Function(String text, Rect pageBounds, Rect screenBounds)
      buildMenu;
  final VoidCallback onDismiss;

  @override
  State<PdfOcrSelectionOverlay> createState() => _PdfOcrSelectionOverlayState();
}

class _PdfOcrSelectionOverlayState extends State<PdfOcrSelectionOverlay> {
  Offset? _drag;
  Rect _project(Rect box) => Rect.fromPoints(
      widget.toScreen(box.topLeft), widget.toScreen(box.bottomRight));

  @override
  Widget build(BuildContext context) {
    final selection = widget.selection;
    final boxes = selection.boxes;
    final bounds = boxes.reduce((a, b) => a.expandToInclude(b));
    final color = Theme.of(context).colorScheme.primary;
    final size = MediaQuery.sizeOf(context);
    return Stack(fit: StackFit.expand, children: [
      Positioned.fill(
        child: GestureDetector(
            behavior: HitTestBehavior.opaque, onTap: widget.onDismiss),
      ),
      for (final box in boxes)
        Positioned.fromRect(
          rect: _project(box),
          child: IgnorePointer(
              child: ColoredBox(color: color.withValues(alpha: .3))),
        ),
      if (_drag == null)
        widget.buildMenu(selection.text, bounds, _project(bounds)),
      for (final leading in [true, false])
        _handle(
          leading,
          leading
              ? widget.toScreen(boxes.first.topLeft)
              : widget.toScreen(boxes.last.bottomRight),
          size,
          color,
        ),
    ]);
  }

  Widget _handle(bool leading, Offset anchor, Size size, Color color) {
    return Positioned(
      key: ValueKey(leading),
      left: (anchor.dx - 22).clamp(0, math.max(0, size.width - 44)).toDouble(),
      top: (anchor.dy - (leading ? 31 : 13))
          .clamp(0, math.max(0, size.height - 44))
          .toDouble(),
      width: 44,
      height: 44,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: (_) => setState(() {
          _drag = widget.toScreen(leading
              ? widget.selection._glyphs[widget.selection.start].box.center
              : widget.selection._glyphs[widget.selection.end].box.center);
        }),
        onPanUpdate: (details) => setState(() {
          _drag = _drag! + details.delta;
          widget.selection.move(
              leading: leading,
              point: widget.toPage(_drag!),
              pageSize: widget.pageSize);
        }),
        onPanCancel: () => setState(() => _drag = null),
        onPanEnd: (_) => setState(() => _drag = null),
        child: Center(child: Icon(Icons.circle, size: 18, color: color)),
      ),
    );
  }
}
