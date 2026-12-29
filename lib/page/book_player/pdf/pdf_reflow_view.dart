import 'dart:math' as math;

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

/// Lightweight geometry-bearing text fragment used for multi-column reading
/// order reconstruction before reflow paragraph joining.
class PdfReflowFragment {
  const PdfReflowFragment({
    required this.text,
    required this.left,
    required this.right,
    required this.top,
    required this.bottom,
  });

  final String text;
  final double left;
  final double right;

  /// PDF coordinate Y of top edge (`top >= bottom` in PDF space).
  final double top;

  /// PDF coordinate Y of bottom edge.
  final double bottom;

  double get centerX => (left + right) / 2;
  double get height => (top - bottom).abs();
}

/// Pure-Dart formatter that transforms fixed-layout PDF structured text into
/// comfortable reflowable paragraphs, including X-axis two-column detection
/// for academic papers so left and right columns are never interleaved.
class PdfReflowFormatter {
  const PdfReflowFormatter._();

  static final RegExp _cjkChar = RegExp(
    r'[\u3000-\u303F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uFF00-\uFFEF]',
  );
  static final RegExp _sentenceEnd = RegExp(r'[.!?。！？；;:：]$');

  /// Extracts paragraphs from [PdfPageText], automatically detecting two-column
  /// layouts when geometry is available and falling back to [formatPageParagraphs].
  static List<String> formatPdfPageText(
    PdfPageText? pageText, {
    required double pageWidth,
    PdfColumnOrder order = PdfColumnOrder.auto,
  }) {
    if (pageText == null) return const [];
    if (order == PdfColumnOrder.original ||
        pageText.fragments.isEmpty ||
        pageWidth <= 0) {
      return formatPageParagraphs(pageText.fullText);
    }
    final frags = <PdfReflowFragment>[];
    for (final f in pageText.fragments) {
      final t = f.text;
      if (t.trim().isEmpty) continue;
      frags.add(
        PdfReflowFragment(
          text: t,
          left: f.bounds.left,
          right: f.bounds.right,
          top: f.bounds.top,
          bottom: f.bounds.bottom,
        ),
      );
    }
    if (frags.isEmpty) {
      return formatPageParagraphs(pageText.fullText);
    }
    return formatStructuredFragments(frags, pageWidth: pageWidth, order: order);
  }

  /// Detects a consistent vertical column gutter near page center and reorders
  /// two-column fragments into natural reading order:
  /// Top spanning header/title -> Left column -> Right column -> Bottom footer.
  static double? detectTwoColumnSplit(
    List<PdfReflowFragment> fragments, {
    required double pageWidth,
  }) {
    if (fragments.length < 4 || pageWidth <= 0) return null;

    double? bestGutter;
    int bestCrossCount = 1 << 30;
    int bestMinSide = 0;

    for (double ratio = 0.42; ratio <= 0.58; ratio += 0.02) {
      final gutterX = pageWidth * ratio;
      int leftCount = 0;
      int rightCount = 0;
      int crossCount = 0;
      double leftMinX = double.infinity;
      double leftMaxX = double.negativeInfinity;
      double rightMinX = double.infinity;
      double rightMaxX = double.negativeInfinity;
      double leftMinY = double.infinity;
      double leftMaxY = double.negativeInfinity;
      double rightMinY = double.infinity;
      double rightMaxY = double.negativeInfinity;

      for (final f in fragments) {
        if (f.text.trim().isEmpty) continue;
        if (f.right <= gutterX + pageWidth * 0.01) {
          leftCount++;
          leftMinX = math.min(leftMinX, f.left);
          leftMaxX = math.max(leftMaxX, f.right);
          leftMinY = math.min(leftMinY, math.min(f.bottom, f.top));
          leftMaxY = math.max(leftMaxY, math.max(f.bottom, f.top));
        } else if (f.left >= gutterX - pageWidth * 0.01) {
          rightCount++;
          rightMinX = math.min(rightMinX, f.left);
          rightMaxX = math.max(rightMaxX, f.right);
          rightMinY = math.min(rightMinY, math.min(f.bottom, f.top));
          rightMaxY = math.max(rightMaxY, math.max(f.bottom, f.top));
        } else {
          crossCount++;
        }
      }

      final minSide = math.min(leftCount, rightCount);
      final total = leftCount + rightCount + crossCount;
      if (minSide < 2 || total == 0 || crossCount > total * 0.25) continue;

      // Guard against false positives on single-column tables of contents
      // (narrow right-aligned page numbers) or vertically disjoint blocks:
      // require both columns to span meaningful horizontal width and overlap in Y.
      final leftSpan = leftMaxX - leftMinX;
      final rightSpan = rightMaxX - rightMinX;
      final overlapY =
          math.min(leftMaxY, rightMaxY) - math.max(leftMinY, rightMinY);
      if (leftSpan < pageWidth * 0.12 ||
          rightSpan < pageWidth * 0.12 ||
          overlapY <= 0) {
        continue;
      }

      if (crossCount < bestCrossCount ||
          (crossCount == bestCrossCount && minSide > bestMinSide)) {
        bestCrossCount = crossCount;
        bestMinSide = minSide;
        bestGutter = gutterX;
      }
    }
    return bestGutter;
  }

  /// Keep spanning titles in place and restart column order below each one.
  static List<List<PdfReflowFragment>> _sections(
    List<PdfReflowFragment> fragments,
    double width,
    PdfColumnOrder order,
  ) {
    final split = detectTwoColumnSplit(fragments, pageWidth: width) ??
        (order == PdfColumnOrder.auto ? null : width / 2);
    if (split == null) return [fragments];
    final sections = <List<PdfReflowFragment>>[];
    final left = <PdfReflowFragment>[];
    final right = <PdfReflowFragment>[];
    void flush() {
      for (final group in order == PdfColumnOrder.rightFirst
          ? [right, left]
          : [left, right]) {
        if (group.isNotEmpty) sections.add(List.of(group));
        group.clear();
      }
    }

    final sorted = List.of(fragments)..sort((a, b) => b.top.compareTo(a.top));
    for (final f in sorted) {
      if (f.right <= split + width * .01) {
        left.add(f);
      } else if (f.left >= split - width * .01) {
        right.add(f);
      } else {
        flush();
        sections.add([f]);
      }
    }
    flush();
    return sections;
  }

  /// Keep the original OCR objects (including rune boxes) for image selection.
  /// Use PDF-style Y coordinates and points so reflow tolerances stay meaningful.
  static List<OcrLine> orderedOcrLines(
      List<OcrLine> lines, PdfColumnOrder order) {
    if (order == PdfColumnOrder.original || lines.any((l) => l.box.isEmpty)) {
      return lines;
    }
    final map = <PdfReflowFragment, OcrLine>{
      for (final line in lines) _ocrFragment(line, 1): line,
    };
    return [
      for (final section in _sections(map.keys.toList(), 600, order))
        for (final f in section) map[f]!
    ];
  }

  static PdfReflowFragment _ocrFragment(OcrLine line, double aspectRatio) =>
      PdfReflowFragment(
        text: line.text,
        left: line.box.left * 600,
        right: line.box.right * 600,
        top: (1 - line.box.top) * 600 / aspectRatio,
        bottom: (1 - line.box.bottom) * 600 / aspectRatio,
      );

  static List<String> formatOcrPage(List<OcrLine> lines,
      {required PdfColumnOrder order, required double aspectRatio}) {
    if (order == PdfColumnOrder.original || lines.any((l) => l.box.isEmpty)) {
      return formatPageParagraphs(lines.map((l) => l.text).join('\n'));
    }
    return formatStructuredFragments(
      lines.map((line) => _ocrFragment(line, aspectRatio)).toList(),
      pageWidth: 600,
      order: order,
    );
  }

  static List<String> formatStructuredFragments(
    List<PdfReflowFragment> fragments, {
    required double pageWidth,
    PdfColumnOrder order = PdfColumnOrder.auto,
  }) {
    final nonEmpty = fragments.where((f) => f.text.trim().isNotEmpty).toList();
    if (nonEmpty.isEmpty) return const [];
    if (order == PdfColumnOrder.original) {
      return formatPageParagraphs(nonEmpty.map((f) => f.text).join('\n'));
    }
    return formatPageParagraphs(_sections(nonEmpty, pageWidth, order)
        .map(_fragmentsToLogicalLines)
        .join('\n\n'));
  }

  static String _fragmentsToLogicalLines(List<PdfReflowFragment> group) {
    final sorted = List<PdfReflowFragment>.from(group)
      ..sort((a, b) {
        final yTolerance = math.max(2.0, math.min(a.height, b.height) * 0.45);
        if ((a.top - b.top).abs() > yTolerance) {
          return b.top.compareTo(a.top); // Higher PDF Y comes first.
        }
        return a.left.compareTo(b.left);
      });

    final buf = StringBuffer();
    PdfReflowFragment? prev;
    for (final cur in sorted) {
      final text = cur.text.trim();
      if (text.isEmpty) continue;
      if (prev == null) {
        buf.write(text);
        prev = cur;
        continue;
      }

      final lineHeight = math.max(8.0, math.max(prev.height, cur.height));
      final verticalDrop = prev.top - cur.top;
      if (verticalDrop > lineHeight * 1.65) {
        buf.write('\n\n');
      } else if (verticalDrop > lineHeight * 0.45) {
        buf.write('\n');
      } else {
        final prevStr = prev.text.trimRight();
        if (prevStr.isNotEmpty &&
            !(_cjkChar.hasMatch(prevStr[prevStr.length - 1]) &&
                _cjkChar.hasMatch(text[0]))) {
          buf.write(' ');
        }
      }
      buf.write(text);
      prev = cur;
    }
    return buf.toString();
  }

  static List<String> formatPageParagraphs(String rawText) {
    if (rawText.trim().isEmpty) return const [];

    final normalized = rawText.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    final rawLines = normalized.split('\n');
    final paragraphs = <String>[];
    final current = StringBuffer();

    void flushParagraph() {
      final text = current.toString().trim();
      if (text.isNotEmpty) {
        paragraphs.add(text);
      }
      current.clear();
    }

    for (final rawLine in rawLines) {
      final trimmed = rawLine.trim();
      if (trimmed.isEmpty) {
        flushParagraph();
        continue;
      }

      if (current.isEmpty) {
        current.write(trimmed);
        continue;
      }

      final prev = current.toString();
      // 1. De-hyphenate Latin words split across lines (`algo-\nrithm`).
      if (prev.endsWith('-') &&
          prev.length >= 2 &&
          !_cjkChar.hasMatch(prev[prev.length - 2]) &&
          trimmed.isNotEmpty &&
          RegExp(r'^[a-zA-Z]').hasMatch(trimmed)) {
        final withoutHyphen = prev.substring(0, prev.length - 1);
        current
          ..clear()
          ..write(withoutHyphen)
          ..write(trimmed);
        continue;
      }

      // 2. Paragraph break heuristic: previous line ended with sentence
      //    punctuation AND the new line looks indented or bulleted.
      final startsWithIndentOrBullet = rawLine.startsWith('  ') ||
          rawLine.startsWith('\t') ||
          rawLine.startsWith('\u3000') ||
          RegExp(r'^([•\-*]|\d+[.)、])\s*').hasMatch(trimmed);
      if (startsWithIndentOrBullet && _sentenceEnd.hasMatch(prev)) {
        flushParagraph();
        current.write(trimmed);
        continue;
      }

      // 3. Join inline wraps: CJK-to-CJK joins directly, Latin inserts a space.
      final lastChar = prev[prev.length - 1];
      final firstChar = trimmed[0];
      if (_cjkChar.hasMatch(lastChar) && _cjkChar.hasMatch(firstChar)) {
        current.write(trimmed);
      } else {
        current
          ..write(' ')
          ..write(trimmed);
      }
    }

    flushParagraph();
    return paragraphs;
  }
}

String columnOrderLabel(L10n l, PdfColumnOrder order) => switch (order) {
      PdfColumnOrder.auto => l.pdfColumnAuto,
      PdfColumnOrder.original => l.pdfColumnOriginal,
      PdfColumnOrder.leftFirst => l.pdfColumnLeft,
      PdfColumnOrder.rightFirst => l.pdfColumnRight,
    };

/// Full-screen distraction-free pure-text reflow reader view for text-layer
/// PDFs with two-column awareness, page sync, font-size controls, and 1-tap
/// switching back to original fixed-layout PDF rendering.
class PdfReflowSheet extends StatefulWidget {
  const PdfReflowSheet({
    super.key,
    required this.initialPage,
    this.textRevision = 0,
    required this.totalPages,
    required this.colorMode,
    required this.initialFontSize,
    required this.loadPageParagraphs,
    required this.onFontSizeChanged,
    required this.onPageChanged,
    this.onClose,
    this.onRecognize,
    this.onCompareOriginal,
    this.columnOrder = PdfColumnOrder.auto,
    this.onOrderChanged,
    this.onAskAi,
  });

  final int initialPage;
  final int textRevision;
  final int totalPages;
  final PdfColorMode colorMode;
  final double initialFontSize;
  final Future<List<String>> Function(int pageNumber) loadPageParagraphs;
  final ValueChanged<double> onFontSizeChanged;
  final Future<void> Function(int pageNumber) onPageChanged;
  final VoidCallback? onClose;
  final Future<void> Function(int)? onRecognize;
  final Future<void> Function()? onCompareOriginal;
  final PdfColumnOrder columnOrder;
  final ValueChanged<PdfColumnOrder>? onOrderChanged;
  final ValueChanged<String>? onAskAi;

  @override
  State<PdfReflowSheet> createState() => _PdfReflowSheetState();
}

class _PdfReflowSheetState extends State<PdfReflowSheet> {
  late int _page;
  late double _fontSize;
  List<String> _paragraphs = const [];
  bool _loading = true;
  int _loadId = 0;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _page = widget.initialPage;
    _fontSize = widget.initialFontSize;
    _loadCurrentPage();
  }

  @override
  void didUpdateWidget(covariant PdfReflowSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialPage != widget.initialPage &&
        widget.initialPage != _page) {
      _page = widget.initialPage;
      _loadCurrentPage();
    } else if (oldWidget.columnOrder != widget.columnOrder ||
        oldWidget.textRevision != widget.textRevision) {
      _loadCurrentPage();
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadCurrentPage() async {
    if (!mounted) return;
    final id = ++_loadId;
    setState(() => _loading = true);
    final paragraphs = await widget.loadPageParagraphs(_page);
    if (!mounted || id != _loadId) return;
    setState(() {
      _paragraphs = paragraphs;
      _loading = false;
    });
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  Future<void> _goToPage(int target) async {
    final clamped = target.clamp(1, widget.totalPages);
    if (clamped == _page) return;
    setState(() => _page = clamped);
    await widget.onPageChanged(clamped);
    await _loadCurrentPage();
  }

  void _handleExit() {
    if (widget.onClose != null) {
      widget.onClose!();
    } else {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);

    final Color bg;
    final Color fg;
    switch (widget.colorMode) {
      case PdfColorMode.darkInvert:
        bg = const Color(0xFF141414);
        fg = const Color(0xFFE6E6E6);
      case PdfColorMode.sepia:
        bg = const Color(0xFFF4ECD8);
        fg = const Color(0xFF3A2F1E);
      case PdfColorMode.original:
      case PdfColorMode.followTheme:
        bg = theme.colorScheme.surface;
        fg = theme.colorScheme.onSurface;
    }

    // The split can be much smaller than the window. Keep the same list
    // mounted when the controls move into a single row.
    Widget contents(BuildContext context, BoxConstraints bounds) {
      final oneRow = bounds.maxHeight < 180 || bounds.maxWidth < 160;
      final compact = oneRow || bounds.maxWidth < 480;
      final hintSize = MediaQuery.textScalerOf(context)
          .scale(theme.textTheme.bodySmall?.fontSize ?? 12);
      final showHint = bounds.biggest.shortestSide >= 24 * hintSize;
      final page = Text(
        '$_page / ${widget.totalPages}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: fg.withValues(alpha: 0.7)),
      );
      Widget turn(int delta) {
        final next = _page + delta;
        final label = delta < 0 ? l10n.pdfPrevPage : l10n.pdfNextPage;
        final icon = Icon(delta < 0 ? Icons.chevron_left : Icons.chevron_right);
        final move =
            next < 1 || next > widget.totalPages ? null : () => _goToPage(next);
        if (compact) {
          return IconButton(
              tooltip: label, onPressed: move, icon: icon, color: fg);
        }
        return Flexible(
            child: TextButton.icon(
          onPressed: move,
          icon: icon,
          label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        ));
      }

      final tools = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.onOrderChanged != null)
            PopupMenuButton<PdfColumnOrder>(
              icon: Icon(Icons.view_column_outlined, color: fg),
              tooltip: l10n.pdfColumnOrder,
              initialValue: widget.columnOrder,
              onSelected: widget.onOrderChanged,
              itemBuilder: (_) => [
                for (final order in PdfColumnOrder.values)
                  PopupMenuItem(
                      value: order, child: Text(columnOrderLabel(l10n, order))),
              ],
            ),
          IconButton(
            icon: Icon(Icons.text_decrease, color: fg, size: 20),
            onPressed: _fontSize <= 12
                ? null
                : () {
                    final next = (_fontSize - 2).clamp(12.0, 32.0);
                    setState(() => _fontSize = next);
                    widget.onFontSizeChanged(next);
                  },
          ),
          if (widget.onCompareOriginal != null)
            IconButton(
              tooltip: l10n.pdfReflowCompareOriginal,
              icon: Icon(Icons.picture_as_pdf_outlined, color: fg, size: 20),
              onPressed: widget.onCompareOriginal,
            ),
          Text(
            '${_fontSize.round()}',
            style: TextStyle(color: fg, fontSize: 13),
          ),
          IconButton(
            icon: Icon(Icons.text_increase, color: fg, size: 20),
            onPressed: _fontSize >= 32
                ? null
                : () {
                    final next = (_fontSize + 2).clamp(12.0, 32.0);
                    setState(() => _fontSize = next);
                    widget.onFontSizeChanged(next);
                  },
          ),
          if (!showHint)
            Tooltip(
              message: l10n.pdfReflowLimitations,
              triggerMode: TooltipTriggerMode.tap,
              child: SizedBox.square(
                  dimension: kMinInteractiveDimension,
                  child: Icon(Icons.info_outline, color: fg, size: 20)),
            ),
          if (oneRow) ...[turn(-1), page, turn(1)],
          if (widget.onAskAi != null && _paragraphs.isNotEmpty)
            IconButton(
              tooltip: l10n.aiChat,
              icon: Icon(Icons.auto_awesome, color: fg, size: 20),
              onPressed: () {
                final joined = _paragraphs.join('\n\n');
                widget.onAskAi!(
                  '[Page $_page]\n${joined.length > 3000 ? joined.substring(0, 3000) : joined}',
                );
              },
            ),
        ],
      );
      return Column(
        children: [
          if (bounds.maxHeight >= 60 && bounds.maxWidth >= 70) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 4),
              child: Row(
                children: [
                  if (compact)
                    IconButton(
                      tooltip: l10n.pdfReflowExit,
                      icon: Icon(Icons.picture_as_pdf_outlined, color: fg),
                      onPressed: _handleExit,
                    )
                  else
                    TextButton.icon(
                      onPressed: _handleExit,
                      icon: Icon(Icons.picture_as_pdf_outlined,
                          color: fg, size: 18),
                      label: Text(
                        l10n.pdfReflowExit,
                        style: TextStyle(color: fg),
                      ),
                    ),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: tools,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
          ],
          if (showHint)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 6),
              child: Text(
                l10n.pdfReflowLimitations,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: fg.withValues(alpha: .72),
                ),
              ),
            ),
          Expanded(
            key: const ValueKey('pdf-reflow-body'),
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : _paragraphs.isEmpty
                    ? Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.document_scanner_outlined,
                                size: 40,
                                color: fg.withValues(alpha: 0.6),
                              ),
                              const SizedBox(height: 12),
                              Text(
                                widget.onRecognize == null
                                    ? l10n.pdfReflowNoTextLayer
                                    : l10n.pdfReflowScanHint,
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: fg.withValues(alpha: 0.75),
                                ),
                              ),
                              if (widget.onRecognize != null)
                                FilledButton(
                                  onPressed: () async {
                                    await widget.onRecognize!(_page);
                                    await _loadCurrentPage();
                                  },
                                  child: Text(l10n.pdfOcrTitle),
                                ),
                            ],
                          ),
                        ),
                      )
                    : SelectionArea(
                        child: Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 720),
                            child: ListView.separated(
                              controller: _scrollController,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 16,
                              ),
                              itemCount: _paragraphs.length,
                              separatorBuilder: (_, __) =>
                                  const SizedBox(height: 14),
                              itemBuilder: (_, idx) => Text(
                                _paragraphs[idx],
                                style: TextStyle(
                                  color: fg,
                                  fontSize: _fontSize,
                                  height: 1.65,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
          ),
          if (!oneRow) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [turn(-1), Flexible(child: page), turn(1)],
              ),
            ),
          ],
        ],
      );
    }

    return ColoredBox(
      color: bg,
      child: SafeArea(child: LayoutBuilder(builder: contents)),
    );
  }
}
