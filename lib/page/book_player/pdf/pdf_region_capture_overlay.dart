import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_recognition.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/save_img.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Fullscreen interactive marquee selection overlay for capturing a rectangular
/// region of the current PDF viewport (ideal for scanned/image-only PDF notes,
/// persistent area highlights, formulas, diagrams, and multimodal Vision AI).
class PdfRegionCaptureOverlay extends StatefulWidget {
  const PdfRegionCaptureOverlay({
    super.key,
    required this.repaintBoundaryKey,
    required this.bookTitle,
    required this.currentPage,
    required this.allowCopyText,
    required this.extractTextInViewportRect,
    this.resolveRegionAnchor,
    required this.onAskAi,
    this.onSaveRegionNote,
    required this.onClose,
  });

  final GlobalKey repaintBoundaryKey;
  final String bookTitle;
  final int currentPage;
  final bool allowCopyText;
  final Future<String> Function(Rect viewportRect) extractTextInViewportRect;
  final PdfRegionAnchor? Function(Rect viewportRect)? resolveRegionAnchor;
  final void Function(String prompt, {Uint8List? imageBytes}) onAskAi;
  final Future<void> Function({
    required String content,
    required String readerNote,
    required int pageNumber,
    required String color,
    PdfRegionAnchor? regionAnchor,
    Uint8List? imageBytes,
  })? onSaveRegionNote;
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

      final page = widget.currentPage;
      final size = boundary.size;
      final regionAnchor = widget.resolveRegionAnchor?.call(rect);
      bool current() =>
          mounted &&
          page == widget.currentPage &&
          boundary.attached &&
          size == boundary.size &&
          rect == _selectionRect &&
          ModalRoute.isCurrentOf(context) == true;
      final pixelRatio = math.min(2.5, MediaQuery.devicePixelRatioOf(context));
      final fullImage = await boundary.toImage(pixelRatio: pixelRatio);
      Uint8List? pngBytes;
      try {
        final srcRect = Rect.fromLTRB(
          (rect.left * pixelRatio).clamp(0.0, fullImage.width.toDouble()),
          (rect.top * pixelRatio).clamp(0.0, fullImage.height.toDouble()),
          (rect.right * pixelRatio).clamp(0.0, fullImage.width.toDouble()),
          (rect.bottom * pixelRatio).clamp(0.0, fullImage.height.toDouble()),
        );
        final rawW = srcRect.width.round();
        final rawH = srcRect.height.round();
        if (rawW > 2 && rawH > 2) {
          // Cap max output dimension at 1600px so screenshots stay crisp for
          // Vision AI OCR/formulas while remaining fast & memory-safe.
          const maxDim = 1600.0;
          final scale = math.min(
            1.0,
            maxDim / math.max(rawW.toDouble(), rawH.toDouble()),
          );
          final outW = math.max(2, (rawW * scale).round());
          final outH = math.max(2, (rawH * scale).round());
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawImageRect(
            fullImage,
            srcRect,
            Rect.fromLTWH(0, 0, outW.toDouble(), outH.toDouble()),
            Paint()..filterQuality = FilterQuality.medium,
          );
          final picture = recorder.endRecording();
          final cropped =
              await picture.toImage(outW, outH).whenComplete(picture.dispose);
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

      if (!current()) return;
      if (pngBytes == null || pngBytes.isEmpty) {
        if (mounted) AnxToast.show(L10n.of(context).commonFailed);
        return;
      }

      final extractedText =
          (await widget.extractTextInViewportRect(rect)).trim();
      if (!current()) return;

      await _showCapturePreviewSheet(
        pngBytes: pngBytes,
        extractedText: extractedText,
        regionAnchor: regionAnchor,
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
    PdfRegionAnchor? regionAnchor,
  }) async {
    final l10n = L10n.of(context);
    final targetPage = regionAnchor?.pageNumber ?? widget.currentPage;
    final noteController = TextEditingController();
    final ocrController = TextEditingController(text: extractedText);
    bool hasOcrPanel = extractedText.isNotEmpty;
    String selectedColor = notesColors.contains(Prefs().annotationColor)
        ? Prefs().annotationColor
        : notesColors.first;

    try {
      await showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        builder: (ctx) => StatefulBuilder(
          builder: (ctx, setSheetState) {
            final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
            final currentText = ocrController.text.trim();

            Future<void> runOcr() async {
              final result = await recognizePdfRegion(ctx, pngBytes,
                  allowCopy: widget.allowCopyText);
              if (!ctx.mounted ||
                  result == null ||
                  ModalRoute.isCurrentOf(ctx) != true) {
                return;
              }
              setSheetState(() {
                hasOcrPanel = true;
                ocrController.text = result;
              });
            }

            return SafeArea(
              child: Padding(
                padding: EdgeInsets.fromLTRB(16, 12, 16, 16 + bottomInset),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Text(
                            '${l10n.pdfRegionCapture} · Page $targetPage',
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
                          maxHeight: MediaQuery.of(ctx).size.height * 0.28,
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: Container(
                            color: Theme.of(ctx)
                                .colorScheme
                                .surfaceContainerHighest,
                            child: InteractiveViewer(
                              child:
                                  Image.memory(pngBytes, fit: BoxFit.contain),
                            ),
                          ),
                        ),
                      ),
                      if (hasOcrPanel) ...[
                        const SizedBox(height: 10),
                        TextField(
                          controller: ocrController,
                          enableInteractiveSelection: widget.allowCopyText,
                          maxLines: 5,
                          minLines: 2,
                          onChanged: (_) => setSheetState(() {}),
                          decoration: InputDecoration(
                            isDense: true,
                            labelText: l10n.aiOcrResultLabel,
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      ],
                      if (widget.onSaveRegionNote != null) ...[
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            for (final hex in notesColors)
                              Padding(
                                padding: const EdgeInsets.only(right: 8),
                                child: GestureDetector(
                                  onTap: () => setSheetState(
                                    () => selectedColor = hex,
                                  ),
                                  child: Container(
                                    width: 26,
                                    height: 26,
                                    decoration: BoxDecoration(
                                      color: Color(int.parse('0xFF$hex')),
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: selectedColor == hex
                                            ? Theme.of(ctx)
                                                .colorScheme
                                                .onSurface
                                            : Colors.transparent,
                                        width: 2.2,
                                      ),
                                    ),
                                    child: selectedColor == hex
                                        ? const Icon(
                                            Icons.check,
                                            size: 14,
                                            color: Colors.black87,
                                          )
                                        : null,
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        TextField(
                          controller: noteController,
                          maxLines: 2,
                          minLines: 1,
                          decoration: InputDecoration(
                            isDense: true,
                            hintText: l10n.contextMenuWriteIdea,
                            border: const OutlineInputBorder(),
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
                                  .replaceAll(
                                    RegExp(r'[^\w\u4e00-\u9fa5]+'),
                                    '_',
                                  )
                                  .trim();
                              final stem =
                                  '${safeName.isEmpty ? 'pdf' : safeName}_p$targetPage';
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
                                'pdf_capture_p${targetPage}_${DateTime.now().millisecondsSinceEpoch}.png',
                              );
                              final file = File(tempPath);
                              await file.writeAsBytes(pngBytes, flush: true);
                              await shareFile(
                                file: file,
                                title: '${widget.bookTitle} - Page $targetPage',
                              );
                            },
                          ),
                          if (currentText.isNotEmpty && widget.allowCopyText)
                            OutlinedButton.icon(
                              icon: const Icon(Icons.copy, size: 18),
                              label: Text(l10n.contextMenuCopy),
                              onPressed: () async {
                                await Clipboard.setData(
                                  ClipboardData(text: currentText),
                                );
                                AnxToast.show(l10n.notesPageCopied);
                              },
                            ),
                          if (EnvVar.enableAIFeature)
                            OutlinedButton.icon(
                              icon: const Icon(Icons.document_scanner_outlined,
                                  size: 18),
                              label: Text(l10n.ocrRegionSelect),
                              onPressed: runOcr,
                            ),
                          if (widget.onSaveRegionNote != null)
                            FilledButton.tonalIcon(
                              icon:
                                  const Icon(Icons.note_add_outlined, size: 18),
                              label: Text(l10n.pdfSaveRegionNote),
                              onPressed: () async {
                                final comment = noteController.text.trim();
                                final content = currentText.isNotEmpty
                                    ? currentText
                                    : l10n.pdfRegionNoteDefaultContent(
                                        targetPage,
                                      );
                                Prefs().annotationColor = selectedColor;
                                await widget.onSaveRegionNote!(
                                  content: content,
                                  readerNote: comment,
                                  pageNumber: targetPage,
                                  color: selectedColor,
                                  regionAnchor: regionAnchor,
                                  imageBytes: pngBytes,
                                );
                                if (ctx.mounted &&
                                    ModalRoute.isCurrentOf(ctx) == true) {
                                  AnxToast.show(l10n.pdfRegionNoteSaved);
                                  Navigator.of(ctx).pop();
                                  widget.onClose();
                                }
                              },
                            ),
                          if (EnvVar.enableAIFeature)
                            FilledButton.icon(
                              icon: const Icon(Icons.auto_awesome, size: 18),
                              label: Text(l10n.navBarAI),
                              onPressed: () {
                                Navigator.of(ctx).pop();
                                widget.onClose();
                                final prompt =
                                    currentText.isNotEmpty ? currentText : '';
                                widget.onAskAi(prompt, imageBytes: pngBytes);
                              },
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );
    } finally {
      noteController.dispose();
      ocrController.dispose();
    }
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
              if (_capturing) return;
              setState(() {
                _dragStart = details.localPosition;
                _dragCurrent = details.localPosition;
              });
            },
            onPanUpdate: (details) {
              if (_capturing) return;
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
