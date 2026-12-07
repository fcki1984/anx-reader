import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:flutter/material.dart';

/// Pure-Dart formatter that transforms fixed-layout PDF line-broken structured
/// text into comfortable reflowable paragraphs.
///
/// Heuristics:
/// - Preserves blank-line paragraph breaks.
/// - Joins hyphenated English line breaks (`exam-\nple` -> `example`).
/// - Joins CJK line wraps without inserting spurious ASCII spaces.
/// - Joins Latin/numeric line wraps with a single space.
/// - Starts a new paragraph after strong terminal punctuation followed by an
///   indented/short line break or heading-like line.
class PdfReflowFormatter {
  const PdfReflowFormatter._();

  static final RegExp _cjkChar =
      RegExp(r'[\u3000-\u303F\u3040-\u30FF\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uFF00-\uFFEF]');
  static final RegExp _sentenceEnd = RegExp(r'[.!?。！？；;:：]$');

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
      final startsWithIndentOrBullet =
          rawLine.startsWith('  ') ||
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

/// Optional distraction-free pure-text reflow sheet for text-layer PDFs.
class PdfReflowSheet extends StatefulWidget {
  const PdfReflowSheet({
    super.key,
    required this.initialPage,
    required this.totalPages,
    required this.colorMode,
    required this.initialFontSize,
    required this.loadPageRawText,
    required this.onFontSizeChanged,
    required this.onPageChanged,
  });

  final int initialPage;
  final int totalPages;
  final PdfColorMode colorMode;
  final double initialFontSize;
  final Future<String> Function(int pageNumber) loadPageRawText;
  final ValueChanged<double> onFontSizeChanged;
  final Future<void> Function(int pageNumber) onPageChanged;

  @override
  State<PdfReflowSheet> createState() => _PdfReflowSheetState();
}

class _PdfReflowSheetState extends State<PdfReflowSheet> {
  late int _page;
  late double _fontSize;
  List<String> _paragraphs = const [];
  bool _loading = true;
  final ScrollController _scrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    _page = widget.initialPage;
    _fontSize = widget.initialFontSize;
    _loadCurrentPage();
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _loadCurrentPage() async {
    setState(() => _loading = true);
    final raw = await widget.loadPageRawText(_page);
    if (!mounted) return;
    setState(() {
      _paragraphs = PdfReflowFormatter.formatPageParagraphs(raw);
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

    return Container(
      color: bg,
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
              child: Row(
                children: [
                  Text(
                    '${l10n.pdfReflowMode} · $_page / ${widget.totalPages}',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: fg,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const Spacer(),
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
                  IconButton(
                    icon: Icon(Icons.close, color: fg),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _paragraphs.isEmpty
                      ? Center(
                          child: Padding(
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
                                  l10n.pdfReflowNoTextLayer,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: fg.withValues(alpha: 0.75),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        )
                      : SelectionArea(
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
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  TextButton.icon(
                    onPressed: _page > 1 ? () => _goToPage(_page - 1) : null,
                    icon: const Icon(Icons.chevron_left),
                    label: Text(l10n.pdfPrevPage),
                  ),
                  Text(
                    '$_page / ${widget.totalPages}',
                    style: TextStyle(color: fg.withValues(alpha: 0.7)),
                  ),
                  TextButton.icon(
                    onPressed: _page < widget.totalPages
                        ? () => _goToPage(_page + 1)
                        : null,
                    icon: const Icon(Icons.chevron_right),
                    label: Text(l10n.pdfNextPage),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
