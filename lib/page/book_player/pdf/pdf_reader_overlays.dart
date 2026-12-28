import 'package:anx_reader/widgets/reading_page/semantic_index.dart';
import 'dart:math' as math;

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_navigation.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:flutter/material.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pdfrx/pdfrx.dart';

Future<String?> requestPdfPassword(BuildContext context) {
  var input = '';
  return showDialog<String>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      title: Text(L10n.of(ctx).pdfEnterPasswordTitle),
      content: TextField(
        onChanged: (value) => input = value,
        autofocus: true,
        obscureText: true,
        decoration: InputDecoration(
          hintText: L10n.of(ctx).pdfPasswordHint,
        ),
        onSubmitted: (v) => Navigator.pop(ctx, v),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, null),
          child: Text(L10n.of(ctx).commonCancel),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, input),
          child: Text(L10n.of(ctx).commonOk),
        ),
      ],
    ),
  );
}

/// Subtle bottom reading status strip shown when the main chrome is hidden.
class PdfBottomPageIndicator extends StatelessWidget {
  const PdfBottomPageIndicator({
    super.key,
    required this.chapterTitle,
    required this.currentPage,
    required this.totalPages,
    required this.percentage,
    required this.colorMode,
    required this.rotationQuarterTurns,
    required this.horizontalScrollLock,
  });

  final String chapterTitle;
  final int currentPage;
  final int totalPages;
  final double percentage;
  final PdfColorMode colorMode;
  final int rotationQuarterTurns;
  final bool horizontalScrollLock;

  @override
  Widget build(BuildContext context) {
    final textColor =
        colorMode == PdfColorMode.darkInvert ? Colors.white54 : Colors.black45;
    return Positioned(
      left: 16,
      right: 16,
      bottom: MediaQuery.paddingOf(context).bottom + 6,
      child: IgnorePointer(
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Text(
                chapterTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: textColor),
              ),
            ),
            const SizedBox(width: 12),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (rotationQuarterTurns != 0) ...[
                  Icon(Icons.rotate_right, size: 12, color: textColor),
                  const SizedBox(width: 4),
                ],
                if (horizontalScrollLock) ...[
                  Icon(Icons.swap_vert, size: 12, color: textColor),
                  const SizedBox(width: 4),
                ],
                Text(
                  '$currentPage / $totalPages  (${(percentage * 100).toStringAsFixed(1)}%)',
                  style: TextStyle(fontSize: 11, color: textColor),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Floating back/forward navigation pill shown after TOC/link/search jumps.
class PdfHistoryCapsule extends StatelessWidget {
  const PdfHistoryCapsule({
    super.key,
    this.visible = true,
    required this.canGoBack,
    required this.canGoForward,
    required this.onBack,
    required this.onForward,
    required this.onDismiss,
  });

  final bool visible;
  final bool canGoBack;
  final bool canGoForward;
  final VoidCallback onBack;
  final VoidCallback onForward;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 16,
      bottom: MediaQuery.paddingOf(context).bottom + 32,
      child: IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
              opacity: visible ? 1 : 0,
              duration: MediaQuery.disableAnimationsOf(context)
                  ? Duration.zero
                  : const Duration(milliseconds: 140),
              child: Material(
                elevation: 3,
                borderRadius: BorderRadius.circular(24),
                color: Theme.of(context)
                    .colorScheme
                    .surfaceContainerHigh
                    .withValues(alpha: 0.92),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (canGoBack)
                      IconButton(
                        icon: const Icon(Icons.arrow_back, size: 18),
                        visualDensity: VisualDensity.compact,
                        onPressed: onBack,
                      ),
                    if (canGoForward)
                      IconButton(
                        icon: const Icon(Icons.arrow_forward, size: 18),
                        visualDensity: VisualDensity.compact,
                        onPressed: onForward,
                      ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 16),
                      visualDensity: VisualDensity.compact,
                      onPressed: onDismiss,
                    ),
                  ],
                ),
              ))),
    );
  }
}

/// Keep both toolbars above a fixed document viewport. Moving their actual
/// hit regions also lets the reader take over as soon as the scrim closes.
class PdfReaderChrome extends StatelessWidget {
  const PdfReaderChrome(
      {super.key,
      required this.visible,
      required this.onDismiss,
      required this.top,
      required this.bottom});
  final bool visible;
  final VoidCallback onDismiss;
  final Widget top;
  final Widget bottom;

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.disableAnimationsOf(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: visible ? 1 : 0),
      duration: reduced ? Duration.zero : const Duration(milliseconds: 170),
      curve: Curves.easeOutCubic,
      builder: (context, progress, _) {
        final amount = reduced ? (visible ? 1.0 : 0.0) : progress;
        return Offstage(
          offstage: amount == 0,
          child: IgnorePointer(
            ignoring: !visible,
            child: Stack(children: [
              Positioned.fill(
                  child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onDismiss,
                child: ColoredBox(
                    color: Colors.black.withAlpha((30 * amount).round())),
              )),
              Column(children: [
                FractionalTranslation(
                    translation: Offset(0, amount - 1), child: top),
                Expanded(
                    child: Align(
                        alignment: Alignment.bottomCenter,
                        child: FractionalTranslation(
                            translation: Offset(0, 1 - amount),
                            child: bottom))),
              ]),
            ]),
          ),
        );
      },
    );
  }
}

/// Top AppBar inside the PDF reader chrome, with adaptive desktop zoom pill,
/// quick rotate, thumbnails, marquee capture, AI chat, copy, bookmark & info.
class PdfTopAppBar extends StatelessWidget {
  const PdfTopAppBar({
    super.key,
    required this.title,
    required this.isDocumentReady,
    required this.currentZoom,
    required this.currentBookmarkExists,
    required this.onBack,
    required this.onZoomOut,
    required this.onResetZoom,
    required this.onZoomIn,
    required this.onRotateClockwise,
    required this.onOpenThumbnails,
    required this.onStartRegionCapture,
    this.onRecognizeText,
    this.indexBook,
    required this.onFindInBook,
    required this.onToggleAiChat,
    required this.onCopyChapterContent,
    required this.onToggleBookmark,
    required this.onOpenBookDetails,
  });

  final String title;
  final bool isDocumentReady;
  final double currentZoom;
  final bool currentBookmarkExists;
  final VoidCallback onBack;
  final VoidCallback onZoomOut;
  final VoidCallback onResetZoom;
  final VoidCallback onZoomIn;
  final VoidCallback onRotateClockwise;
  final VoidCallback onOpenThumbnails;
  final VoidCallback onStartRegionCapture;
  final VoidCallback? onRecognizeText;
  final Book? indexBook;
  final VoidCallback onFindInBook;
  final VoidCallback onToggleAiChat;
  final VoidCallback onCopyChapterContent;
  final VoidCallback onToggleBookmark;
  final VoidCallback onOpenBookDetails;

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final isWide = MediaQuery.sizeOf(context).width >= 720;

    return AppBar(
      title: Text(title, overflow: TextOverflow.ellipsis),
      leading: IconButton(
        icon: const Icon(Icons.arrow_back),
        onPressed: onBack,
      ),
      actions: [
        if (isWide) ...[
          IconButton(
            tooltip: '${l10n.pdfZoom} (-)',
            icon: const Icon(Icons.zoom_out, size: 20),
            onPressed: isDocumentReady ? onZoomOut : null,
          ),
          TextButton(
            onPressed: isDocumentReady ? onResetZoom : null,
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              minimumSize: const Size(48, 32),
            ),
            child: Text(PdfZoomHelper.formatZoomPercent(currentZoom)),
          ),
          IconButton(
            tooltip: '${l10n.pdfZoom} (+)',
            icon: const Icon(Icons.zoom_in, size: 20),
            onPressed: isDocumentReady ? onZoomIn : null,
          ),
          IconButton(
            tooltip: l10n.pdfRotatePage,
            icon: const Icon(Icons.rotate_right, size: 20),
            onPressed: isDocumentReady ? onRotateClockwise : null,
          ),
          IconButton(
            tooltip: l10n.pdfThumbnails,
            icon: const Icon(Icons.grid_view_outlined),
            onPressed: isDocumentReady ? onOpenThumbnails : null,
          ),
        ],
        IconButton(
          tooltip: l10n.pdfAreaNoteAction,
          icon: const Icon(Icons.crop),
          onPressed: isDocumentReady ? onStartRegionCapture : null,
        ),
        IconButton(
          tooltip: l10n.readerFind,
          icon: const Icon(Icons.search),
          onPressed: isDocumentReady ? onFindInBook : null,
        ),
        if (EnvVar.enableAIFeature) ...[
          IconButton(
            tooltip: l10n.aiChat,
            icon: const Icon(Icons.auto_awesome),
            onPressed: onToggleAiChat,
          ),
        ],
        if (isWide)
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: l10n.readingPageCopyChapterContent,
            onPressed: isDocumentReady ? onCopyChapterContent : null,
          ),
        IconButton(
          tooltip: l10n.readingPageBookmark,
          onPressed: isDocumentReady ? onToggleBookmark : null,
          icon: Icon(
            currentBookmarkExists ? Icons.bookmark : Icons.bookmark_border,
          ),
        ),
        PopupMenuButton<String>(
          popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
              ? AnimationStyle.noAnimation
              : null,
          icon: const Icon(EvaIcons.more_vertical),
          onSelected: (value) {
            switch (value) {
              case 'index':
                if (isDocumentReady && indexBook != null) {
                  showReaderIndex(context, indexBook!);
                }
              case 'ocr':
                if (isDocumentReady) onRecognizeText?.call();
              case 'thumbnails':
                if (isDocumentReady) onOpenThumbnails();
              case 'rotate':
                if (isDocumentReady) onRotateClockwise();
              case 'copy':
                if (isDocumentReady) onCopyChapterContent();
              case 'details':
                onOpenBookDetails();
            }
          },
          itemBuilder: (ctx) => [
            if (indexBook != null)
              PopupMenuItem(
                value: 'index',
                enabled: isDocumentReady,
                child: ReaderIndex(book: indexBook!),
              ),
            if (onRecognizeText != null)
              PopupMenuItem(
                value: 'ocr',
                enabled: isDocumentReady,
                child: Row(
                  children: [
                    const Icon(Icons.document_scanner_outlined, size: 18),
                    const SizedBox(width: 10),
                    Flexible(child: Text(l10n.pdfOcrTitle)),
                  ],
                ),
              ),
            if (!isWide) ...[
              PopupMenuItem(
                value: 'thumbnails',
                enabled: isDocumentReady,
                child: Row(
                  children: [
                    const Icon(Icons.grid_view_outlined, size: 18),
                    const SizedBox(width: 10),
                    Text(l10n.pdfThumbnails),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'rotate',
                enabled: isDocumentReady,
                child: Row(
                  children: [
                    const Icon(Icons.rotate_right, size: 18),
                    const SizedBox(width: 10),
                    Text(l10n.pdfRotatePage),
                  ],
                ),
              ),
              PopupMenuItem(
                value: 'copy',
                enabled: isDocumentReady,
                child: Row(
                  children: [
                    const Icon(Icons.copy, size: 18),
                    const SizedBox(width: 10),
                    Text(l10n.readingPageCopyChapterContent),
                  ],
                ),
              ),
            ],
            PopupMenuItem(
              value: 'details',
              child: Row(
                children: [
                  const Icon(Icons.info_outline, size: 18),
                  const SizedBox(width: 10),
                  Text(l10n.readingPageBookDetails),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// Bridges `PdfViewerParams.buildContextMenu` to [PdfContextMenuOverlay],
/// asynchronously resolving the structured-text selection ranges (`PdfPageTextRange`)
/// into a canonical `pdf-sel:v1:...` anchor and surrounding context text.
class PdfSelectionMenuHost extends StatefulWidget {
  const PdfSelectionMenuHost({
    super.key,
    required this.params,
    required this.clearSelection,
    required this.results,
    required this.quarterTurns,
    required this.controller,
    required this.book,
    required this.chapterTitle,
    required this.onNoteSaved,
    required this.onNoteDeleted,
    required this.onAskAi,
    required this.onNarrateFromHere,
  });

  final PdfViewerContextMenuBuilderParams params;
  final VoidCallback clearSelection;
  final PdfSelectionResults results;
  final int quarterTurns;
  final PdfViewerController controller;
  final Book book;
  final String chapterTitle;
  final ValueChanged<BookNote> onNoteSaved;
  final ValueChanged<BookNote> onNoteDeleted;
  final ValueChanged<AiReadingQuoteContext> onAskAi;
  final Future<void> Function(String anchorCfi) onNarrateFromHere;

  @override
  State<PdfSelectionMenuHost> createState() => _PdfSelectionMenuHostState();
}

class _PdfSelectionMenuHostState extends State<PdfSelectionMenuHost> {
  String _selectedText = '';
  String _anchorCfi = '';
  String? _contextText;
  bool _isCrossPageSelection = false;
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _resolveSelection();
  }

  @override
  void didUpdateWidget(covariant PdfSelectionMenuHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.params.anchorA != widget.params.anchorA ||
        oldWidget.params.anchorB != widget.params.anchorB) {
      _resolveSelection();
    }
  }

  Future<void> _resolveSelection() async {
    final delegate = widget.params.textSelectionDelegate;
    if (!delegate.hasSelectedText) {
      if (mounted) setState(() => _loaded = true);
      return;
    }

    try {
      final ranges = await delegate.getSelectedTextRanges();
      final text = (await delegate.getSelectedText()).trim();
      String anchor = '';
      String? contextText;
      bool isCrossPage = false;

      if (ranges.isNotEmpty) {
        final first = ranges.first;
        final last = ranges.last;
        final pageSpan = (last.pageNumber - first.pageNumber).abs() + 1;
        isCrossPage = pageSpan > PdfAnnotationManager.maxCrossPageSpan;
        if (!isCrossPage) {
          anchor = PdfLocator.encodeSelectionAnchor(
            startPage: first.pageNumber,
            startOffset: first.start,
            endPage: last.pageNumber,
            endOffset: last.end,
          );
        }

        final fullText = first.pageText.fullText;
        final ctxStart = math.max(0, first.start - 120);
        final ctxEnd = math.min(
          fullText.length,
          (first.pageNumber == last.pageNumber ? last.end : first.end) + 120,
        );
        contextText = fullText
            .substring(ctxStart, ctxEnd)
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
      }

      if (!mounted) return;
      setState(() {
        _selectedText = text;
        _anchorCfi = anchor;
        _contextText = contextText;
        _isCrossPageSelection = isCrossPage;
        _loaded = true;
      });
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_loaded || _selectedText.isEmpty || !widget.controller.isReady) {
      return const SizedBox.shrink();
    }

    // PDFium reports selection bounds in the rotated viewer. Anchor the
    // upright toolbar to the screen-space bounds, just like saved notes.
    // During layout RotatedBox has not yet installed its paint transform.
    // Use the viewer dimensions instead of reading last frame's transform.
    final size = widget.controller.viewSize;
    Offset toViewport(Offset p) => switch (widget.quarterTurns % 4) {
          1 => Offset(size.height - p.dy, p.dx),
          2 => Offset(size.width - p.dx, size.height - p.dy),
          3 => Offset(p.dy, size.width - p.dx),
          _ => p,
        };
    final a = widget.params.a;
    final b = widget.params.b;
    final Rect selection;
    if (a != null && b != null) {
      final doc = a.rect.expandToInclude(b.rect);
      selection = Rect.fromPoints(
        toViewport(widget.controller.documentToLocal(doc.topLeft)),
        toViewport(widget.controller.documentToLocal(doc.bottomRight)),
      );
    } else {
      final start = toViewport(widget.params.anchorA);
      final end = widget.params.anchorB;
      selection = Rect.fromPoints(
          start, end == null ? start + const Offset(0, 20) : toViewport(end));
    }

    return RotatedBox(
      quarterTurns: -widget.quarterTurns,
      child: LayoutBuilder(
          builder: (ctx, constraints) => PdfContextMenuOverlay(
                key: ValueKey((_anchorCfi, _selectedText)),
                results: widget.results,
                book: widget.book,
                chapterTitle: widget.chapterTitle,
                selectedText: _selectedText,
                anchorCfi: _anchorCfi,
                anchorPoint: selection.topCenter,
                selectionBottomY: selection.bottom,
                viewportSize: constraints.biggest,
                // Let pdfrx keep receiving handle-drag & tap-outside gestures cleanly.
                dismissOnBackgroundTap: false,
                contextText: _contextText,
                allowCopy: widget.params.textSelectionDelegate.isCopyAllowed,
                isCrossPageSelection: _isCrossPageSelection,
                onNoteSaved: widget.onNoteSaved,
                onNoteDeleted: widget.onNoteDeleted,
                onAskAi: widget.onAskAi,
                onNarrateFromHere: widget.onNarrateFromHere,
                onDismiss: () {
                  widget.params.dismissContextMenu();
                  widget.clearSelection();
                },
              )),
    );
  }
}
