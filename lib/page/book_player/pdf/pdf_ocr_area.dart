import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// Selection coordinates refer to the displayed page, excluding letterboxing.
class PdfOcrArea extends StatefulWidget {
  const PdfOcrArea({super.key, required this.image, required this.aspectRatio});
  final Uint8List image;
  final double aspectRatio;

  @override
  State<PdfOcrArea> createState() => _PdfOcrAreaState();
}

class _PdfOcrAreaState extends State<PdfOcrArea> {
  Offset _origin = Offset.zero;
  Rect? _area;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final area = _area;
    return Scaffold(
      appBar: AppBar(title: Text(l.pdfOcrRegion), actions: [
        TextButton(
          onPressed: area == null || area.width < .01 || area.height < .01
              ? null
              : () => Navigator.pop(context, area),
          child: Text(l.commonOk),
        ),
      ]),
      body: SafeArea(
          child: Column(children: [
        Padding(
            padding: const EdgeInsets.all(12),
            child: Text(l.pdfRegionCaptureHint)),
        Expanded(
            child: Center(
                child: AspectRatio(
          aspectRatio: widget.aspectRatio,
          child: LayoutBuilder(builder: (_, bounds) {
            Offset relative(Offset p) => Offset(
                  (p.dx / bounds.maxWidth).clamp(0, 1),
                  (p.dy / bounds.maxHeight).clamp(0, 1),
                );
            final frame = area == null
                ? null
                : Rect.fromLTRB(
                    area.left * bounds.maxWidth,
                    area.top * bounds.maxHeight,
                    area.right * bounds.maxWidth,
                    area.bottom * bounds.maxHeight);
            return GestureDetector(
              key: const ValueKey('pdf-ocr-area'),
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onPanStart: (d) => setState(() {
                _origin = relative(d.localPosition);
                _area = null;
              }),
              onPanUpdate: (d) => setState(() =>
                  _area = Rect.fromPoints(_origin, relative(d.localPosition))),
              child: Stack(fit: StackFit.expand, children: [
                Image.memory(widget.image, fit: BoxFit.fill),
                if (frame != null) ...[
                  for (final rect in [
                    Rect.fromLTWH(0, 0, bounds.maxWidth, frame.top),
                    Rect.fromLTRB(
                        0, frame.bottom, bounds.maxWidth, bounds.maxHeight),
                    Rect.fromLTRB(0, frame.top, frame.left, frame.bottom),
                    Rect.fromLTRB(
                        frame.right, frame.top, bounds.maxWidth, frame.bottom),
                  ])
                    Positioned.fromRect(
                        rect: rect,
                        child: const ColoredBox(color: Colors.black45)),
                  Positioned.fromRect(
                      rect: frame,
                      child: DecoratedBox(
                          decoration: BoxDecoration(
                              border: Border.all(
                                  width: 2,
                                  color:
                                      Theme.of(context).colorScheme.primary)))),
                ],
              ]),
            );
          }),
        ))),
      ])),
    );
  }
}
