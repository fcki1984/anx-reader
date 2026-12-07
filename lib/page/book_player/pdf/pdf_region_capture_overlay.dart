import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/save_img.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Fullscreen interactive marquee selection overlay for capturing a rectangular
/// region of the current PDF viewport (ideal for scanned formulas, diagrams,
/// tables, and charts).
class PdfRegionCaptureOverlay extends StatefulWidget {
  const PdfRegionCaptureOverlay({
    super.key,
    required this.repaintBoundaryKey,
    required this.bookTitle,
    required this.currentPage,
    required this.allowCopyText,
    required this.extractTextInViewportRect,
    required this.onAskAi,
    required this.onClose,
  });

  final GlobalKey repaintBoundaryKey;
  final String bookTitle;
  final int currentPage;
  final bool allowCopyText;
  final Future<String> Function(Rect viewportRect) extractTextInViewportRect;
  final ValueChanged<String> onAskAi;
  final VoidCallback onClose;

  @override
  State<PdfRegionCaptureOverlay> createState() =>
      _PdfRegionCaptureOverlayState();
}

class _PdfRegionCaptureOverlayState extends State<PdfRegionCaptureOverlay> {
  Offset? _dragStart;
  Offset? _dragCurrent;
  bool _capturing = false;

  Rect? get _selectionRect {
    if (_dragStart == null || _dragCurrent == null) return null;
    final rect = Rect.fromPoints(_dragStart!, _dragCurrent!);
    if (rect.width < 20 || rect.height < 20) return null;
    return rect;
  }

  Future<void> _captureSelectedRegion() async {
    final rect = _selectionRect;
    if (rect == null || _capturing) return;

    setState(() => _capturing = true);
    try {
      final boundary = widget.repaintBoundaryKey.currentContext
          ?.findRenderObject() as RenderRepaintBoundary?;
      if (boundary == null) {
        if (mounted) AnxToast.show(L10n.of(context).commonFailed);
        return;
      }

      final pixelRatio =
          math.min(3.0, MediaQuery.of(context).devicePixelRatio * 1.5);
      final fullImage = await boundary.toImage(pixelRatio: pixelRatio);
      Uint8List? pngBytes;
      try {
        final srcRect = Rect.fromLTRB(
          (rect.left * pixelRatio).clamp(0.0, fullImage.width.toDouble()),
          (rect.top * pixelRatio).clamp(0.0, fullImage.height.toDouble()),
          (rect.right * pixelRatio).clamp(0.0, fullImage.width.toDouble()),
          (rect.bottom * pixelRatio).clamp(0.0, fullImage.height.toDouble()),
        );
        final outW = srcRect.width.round();
        final outH = srcRect.height.round();
        if (outW > 2 && outH > 2) {
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawImageRect(
            fullImage,
            srcRect,
            Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
            Paint(),
          );
          final picture = recorder.endRecording();
          final cropped = await picture.toImage(outW, outH);
          try {
            final byteData =
                await cropped.toByteData(format: ui.ImageByteFormat.png);
            pngBytes = byteData?.buffer.asUint8List();
          } finally {
            cropped.dispose();
          }
        }
      } finally {
        fullImage.dispose();
      }

      if (pngBytes == null || pngBytes.isEmpty) {
        if (mounted) AnxToast.show(L10n.of(context).commonFailed);
        return;
      }

      final extractedText = (await widget.extractTextInViewportRect(rect)).trim();
      if (!mounted) return;

      await _showCapturePreviewSheet(
        pngBytes: pngBytes,
        extractedText: extractedText,
      );
    } finally {
      if (mounted) {
        setState(() => _capturing = false);
      }
    }
  }

  Future<void> _showCapturePreviewSheet({
    required Uint8List pngBytes,
    required String extractedText,
  }) async {
    final l10n = L10n.of(context);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    '${l10n.pdfRegionCapture} · Page ${widget.currentPage}',
                    style: Theme.of(ctx).textTheme.titleMedium,
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(ctx).size.height * 0.42,
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    color: Theme.of(ctx).colorScheme.surfaceContainerHighest,
                    child: InteractiveViewer(
                      child: Image.memory(pngBytes, fit: BoxFit.contain),
                    ),
                  ),
                ),
              ),
              if (extractedText.isNotEmpty) ...[
                const SizedBox(height: 10),
                Container(
                  constraints: const BoxConstraints(maxHeight: 96),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Theme.of(ctx).colorScheme.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      extractedText,
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.end,
                children: [
                  OutlinedButton.icon(
                    icon: const Icon(Icons.save_alt, size: 18),
                    label: Text(l10n.commonSave),
                    onPressed: () async {
                      final safeName = widget.bookTitle
                          .replaceAll(RegExp(r'[^\w\u4e00-\u9fa5]+'), '_')
                          .trim();
                      final stem =
                          '${safeName.isEmpty ? 'pdf' : safeName}_p${widget.currentPage}';
                      await SaveImg.downloadImg(pngBytes, 'png', stem);
                    },
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.share, size: 18),
                    label: Text(l10n.contextMenuShare),
                    onPressed: () async {
                      final cacheDir = await getAnxCacheDir();
                      final tempPath = p.join(
                        cacheDir.path,
                        'pdf_capture_p${widget.currentPage}_${DateTime.now().millisecondsSinceEpoch}.png',
                      );
                      final file = File(tempPath);
                      await file.writeAsBytes(pngBytes, flush: true);
                      await shareFile(
                        file: file,
                        title: '${widget.bookTitle} - Page ${widget.currentPage}',
                      );
                    },
                  ),
                  if (extractedText.isNotEmpty && widget.allowCopyText)
                    OutlinedButton.icon(
                      icon: const Icon(Icons.copy, size: 18),
                      label: Text(l10n.contextMenuCopy),
                      onPressed: () async {
                        await Clipboard.setData(
                          ClipboardData(text: extractedText),
                        );
                        AnxToast.show(l10n.notesPageCopied);
                      },
                    ),
                  if (EnvVar.enableAIFeature)
                    FilledButton.icon(
                      icon: const Icon(Icons.auto_awesome, size: 18),
                      label: Text(l10n.navBarAI),
                      onPressed: () {
                        Navigator.of(ctx).pop();
                        widget.onClose();
                        final prompt = extractedText.isNotEmpty
                            ? '[Page ${widget.currentPage}]\n$extractedText'
                            : l10n.pdfRegionCaptureAiPrompt(
                                widget.bookTitle,
                                widget.currentPage,
                              );
                        widget.onAskAi(prompt);
                      },
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final rect = _selectionRect;

    return Positioned.fill(
      child: Stack(
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onPanStart: (details) {
              setState(() {
                _dragStart = details.localPosition;
                _dragCurrent = details.localPosition;
              });
            },
            onPanUpdate: (details) {
              setState(() {
                _dragCurrent = details.localPosition;
              });
            },
            child: CustomPaint(
              painter: _MarqueeOverlayPainter(
                selectionRect: rect,
                borderColor: Theme.of(context).colorScheme.primary,
              ),
              child: const SizedBox.expand(),
            ),
          ),
          Positioned(
            top: MediaQuery.of(context).padding.top + 12,
            left: 16,
            right: 16,
            child: Material(
              elevation: 4,
              borderRadius: BorderRadius.circular(12),
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                child: Row(
                  children: [
                    const Icon(Icons.crop, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.pdfRegionCaptureHint,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                    TextButton(
                      onPressed: widget.onClose,
                      child: Text(l10n.commonCancel),
                    ),
                    FilledButton(
                      onPressed: (rect != null && !_capturing)
                          ? _captureSelectedRegion
                          : null,
                      child: _capturing
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : Text(l10n.commonConfirm),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MarqueeOverlayPainter extends CustomPainter {
  _MarqueeOverlayPainter({
    required this.selectionRect,
    required this.borderColor,
  });

  final Rect? selectionRect;
  final Color borderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final fullRect = Offset.zero & size;
    final dimPaint = Paint()..color = Colors.black.withValues(alpha: 0.42);

    if (selectionRect == null) {
      canvas.drawRect(fullRect, dimPaint);
      return;
    }

    final path = Path()
      ..addRect(fullRect)
      ..addRect(selectionRect!)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(path, dimPaint);

    final borderPaint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;
    canvas.drawRect(selectionRect!, borderPaint);
  }

  @override
  bool shouldRepaint(covariant _MarqueeOverlayPainter oldDelegate) =>
      oldDelegate.selectionRect != selectionRect ||
      oldDelegate.borderColor != borderColor;
}
