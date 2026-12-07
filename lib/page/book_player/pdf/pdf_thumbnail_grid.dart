import 'dart:math' as math;

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:flutter/material.dart';
import 'package:pdfrx/pdfrx.dart';

/// Native `pdfrx` page thumbnail grid sheet powered by [PdfPageView].
///
/// Renders visible thumbnails lazily with automatic memory management, shows
/// the current page border and bookmarked-page badges, and jumps immediately
/// when the user taps any page.
class PdfThumbnailGridSheet extends StatefulWidget {
  const PdfThumbnailGridSheet({
    super.key,
    required this.document,
    required this.currentPage,
    required this.bookmarkedPages,
    required this.onSelectPage,
  });

  final PdfDocument document;
  final int currentPage;
  final Set<int> bookmarkedPages;
  final Future<void> Function(int pageNumber) onSelectPage;

  @override
  State<PdfThumbnailGridSheet> createState() => _PdfThumbnailGridSheetState();
}

class _PdfThumbnailGridSheetState extends State<PdfThumbnailGridSheet> {
  late final ScrollController _scrollController;

  @override
  void initState() {
    super.initState();
    _scrollController = ScrollController();
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToCurrentPage());
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollToCurrentPage() {
    if (!mounted || !_scrollController.hasClients) return;
    final width = MediaQuery.of(context).size.width;
    final crossAxisCount = _columnsForWidth(width);
    final rowIndex = (widget.currentPage - 1) ~/ crossAxisCount;
    final itemWidth = (width - 32 - (crossAxisCount - 1) * 12) / crossAxisCount;
    final itemHeight = itemWidth / 0.68 + 12;
    final targetOffset = math.max(0.0, (rowIndex - 1) * itemHeight);
    final maxScroll = _scrollController.position.maxScrollExtent;
    _scrollController.jumpTo(targetOffset.clamp(0.0, maxScroll));
  }

  int _columnsForWidth(double width) {
    if (width >= 900) return 6;
    if (width >= 600) return 4;
    return 3;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final theme = Theme.of(context);
    final totalPages = widget.document.pages.length;

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 8),
            child: Row(
              children: [
                Text(
                  '${l10n.pdfThumbnails} (${widget.currentPage} / $totalPages)',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: LayoutBuilder(
              builder: (ctx, constraints) {
                final columns = _columnsForWidth(constraints.maxWidth);
                return GridView.builder(
                  controller: _scrollController,
                  padding: const EdgeInsets.all(16),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: columns,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.68,
                  ),
                  itemCount: totalPages,
                  itemBuilder: (context, index) {
                    final pageNumber = index + 1;
                    final isCurrent = pageNumber == widget.currentPage;
                    final isBookmarked =
                        widget.bookmarkedPages.contains(pageNumber);

                    return InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () async {
                        Navigator.of(context).pop();
                        await widget.onSelectPage(pageNumber);
                      },
                      child: Container(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerLowest,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isCurrent
                                ? theme.colorScheme.primary
                                : theme.colorScheme.outlineVariant,
                            width: isCurrent ? 2.2 : 1.0,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: Stack(
                          children: [
                            Positioned.fill(
                              bottom: 24,
                              child: Padding(
                                padding: const EdgeInsets.all(4),
                                child: PdfPageView(
                                  document: widget.document,
                                  pageNumber: pageNumber,
                                  maximumDpi: 72,
                                ),
                              ),
                            ),
                            if (isBookmarked)
                              Positioned(
                                top: 4,
                                right: 4,
                                child: Container(
                                  padding: const EdgeInsets.all(2),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primaryContainer
                                        .withValues(alpha: 0.9),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Icon(
                                    Icons.bookmark,
                                    size: 14,
                                    color: theme.colorScheme.primary,
                                  ),
                                ),
                              ),
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 0,
                              height: 24,
                              child: Container(
                                color: isCurrent
                                    ? theme.colorScheme.primaryContainer
                                    : theme.colorScheme.surfaceContainerHighest
                                        .withValues(alpha: 0.75),
                                alignment: Alignment.center,
                                child: Text(
                                  '$pageNumber',
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontWeight: isCurrent
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                    color: isCurrent
                                        ? theme.colorScheme.onPrimaryContainer
                                        : theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
