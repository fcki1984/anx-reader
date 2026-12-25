import 'package:anx_reader/widgets/reading_page/search_preview.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_navigation.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/utils/error_handler.dart';
import 'package:anx_reader/widgets/reading_page/widgets/bookmark.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdfrx/pdfrx.dart';

/// User-visible states for in-reader PDF full-text search.
enum PdfSearchUiStatus {
  idle,
  searching,
  completedWithMatches,
  noMatches,
  noTextLayer,
  resultLimitReached,
  cancelled,
  error,
}

class PdfDrawer extends ConsumerStatefulWidget {
  const PdfDrawer({
    super.key,
    required this.bookId,
    required this.currentPage,
    required this.totalPages,
    required this.currentChapterHref,
    required this.isDocumentReady,
    required this.searchSession,
    required this.searchStatus,
    this.searchErrorMessage,
    required this.onGoToPage,
    required this.onGoToHref,
    required this.onGoToSearchMatch,
    required this.onStartSearch,
    required this.onCancelSearch,
    required this.onClearSearch,
    required this.onCloseDrawer,
    this.initialTabIndex = 0,
    this.tabSwitchToken = 0,
    this.focusSearchToken = 0,
  });

  final int bookId;
  final int currentPage;
  final int totalPages;
  final String currentChapterHref;
  final bool isDocumentReady;
  final PdfTextSearchSession searchSession;
  final PdfSearchUiStatus searchStatus;
  final String? searchErrorMessage;
  final Future<void> Function(int pageNumber) onGoToPage;
  final Future<void> Function(String href) onGoToHref;
  final Future<bool> Function(int matchIndex) onGoToSearchMatch;
  final void Function(String query) onStartSearch;
  final VoidCallback onCancelSearch;
  final VoidCallback onClearSearch;
  final VoidCallback onCloseDrawer;
  final int initialTabIndex;
  final int tabSwitchToken;
  final int focusSearchToken;

  @override
  ConsumerState<PdfDrawer> createState() => _PdfDrawerState();
}

class _PdfDrawerState extends ConsumerState<PdfDrawer>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  late final TextEditingController _searchController;
  final FocusNode _searchFocusNode = FocusNode(debugLabel: 'pdf_search_focus');
  final Set<String> _expandedKeys = {};

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 2,
      initialIndex: widget.initialTabIndex.clamp(0, 1),
      vsync: this,
    );
    _searchController = TextEditingController(
      text: ref.read(tocSearchProvider).query ?? '',
    );
    widget.searchSession.addListener(_onSearchChanged);
    if (widget.focusSearchToken > 0) _searchFocusNode.requestFocus();
  }

  @override
  void didUpdateWidget(covariant PdfDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tabSwitchToken != widget.tabSwitchToken) {
      final target = widget.initialTabIndex.clamp(0, 1);
      if (_tabController.index != target) {
        _tabController.animateTo(target);
      }
    }
    if (oldWidget.focusSearchToken != widget.focusSearchToken) {
      if (_tabController.index != 0) {
        _tabController.animateTo(0);
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _searchFocusNode.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    widget.searchSession.removeListener(_onSearchChanged);
    _tabController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  String _itemKey(TocItem item) => '${item.id}_${item.href}';

  String _formatPages(Set<int> pages) {
    final sorted = pages.toList()..sort();
    final shown = sorted.take(12).join(', ');
    return sorted.length > 12
        ? '$shown, ${L10n.of(context).pdfSearchMorePageList}'
        : shown;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Column(
      children: [
        TabBar(
          controller: _tabController,
          tabs: [
            Tab(text: l10n.readingContents),
            Tab(text: l10n.readingBookmark),
          ],
        ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.all(16.0),
            child: TabBarView(
              controller: _tabController,
              children: [
                _buildTocAndSearchTab(context),
                _buildBookmarksTab(context),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildTocAndSearchTab(BuildContext context) {
    final tocItems = ref.watch(bookTocProvider);
    final searchState = ref.watch(tocSearchProvider);
    final session = widget.searchSession;
    final hasQuery =
        searchState.isActive || widget.searchStatus != PdfSearchUiStatus.idle;

    return Column(
      children: [
        SizedBox(
          height: 40,
          child: SearchBar(
            controller: _searchController,
            focusNode: _searchFocusNode,
            enabled: widget.isDocumentReady,
            shadowColor:
                const WidgetStatePropertyAll<Color>(Colors.transparent),
            hintText: L10n.of(context).contextMenuSearch,
            leading: const Icon(Icons.search, size: 20),
            trailing: [
              if (_searchController.text.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () {
                    _searchController.clear();
                    widget.onClearSearch();
                    setState(() {});
                  },
                ),
            ],
            onChanged: (_) => setState(() {}),
            onSubmitted: (value) {
              final trimmed = value.trim();
              if (trimmed.isEmpty) {
                widget.onClearSearch();
              } else {
                widget.onStartSearch(trimmed);
              }
            },
          ),
        ),
        if (hasQuery) ...[
          const SizedBox(height: 8),
          if (widget.searchStatus == PdfSearchUiStatus.searching)
            LinearProgressIndicator(
              value: session.searchProgress?.clamp(0.0, 1.0),
            ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _statusSummaryLabel(context),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color:
                                  widget.searchStatus == PdfSearchUiStatus.error
                                      ? Theme.of(context).colorScheme.error
                                      : Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                            ),
                      ),
                      if (session is TrackingPdfTextSearchSession &&
                          session.pagesWithoutText.isNotEmpty)
                        Text(
                          '${L10n.of(context).pdfSearchNoTextPages}: '
                          '${_formatPages(session.pagesWithoutText)}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      if (session is TrackingPdfTextSearchSession &&
                          session.pagesWithText.isNotEmpty)
                        Text(
                          '${L10n.of(context).pdfSearchTextPages}: '
                          '${_formatPages(session.pagesWithText)}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
                if (widget.searchStatus == PdfSearchUiStatus.searching)
                  TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: widget.onCancelSearch,
                    child: Text(L10n.of(context).commonCancel),
                  ),
                if (session.matches.isNotEmpty) ...[
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_up, size: 20),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => session.goToPrevMatch(),
                  ),
                  IconButton(
                    icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => session.goToNextMatch(),
                  ),
                ],
              ],
            ),
          ),
          Expanded(
            child: _buildSearchResults(context, searchState.results),
          ),
        ] else ...[
          const SizedBox(height: 10),
          Expanded(
            child: tocItems.isEmpty
                ? _buildEmptyTocState(context)
                : ListView(
                    children: _buildTocWidgets(context, tocItems),
                  ),
          ),
        ],
      ],
    );
  }

  String _statusSummaryLabel(BuildContext context) {
    final l10n = L10n.of(context);
    final session = widget.searchSession;
    final count = session.matches.length;
    switch (widget.searchStatus) {
      case PdfSearchUiStatus.idle:
        return '';
      case PdfSearchUiStatus.searching:
        final pct = ((session.searchProgress ?? 0) * 100).round();
        return l10n.pdfSearchSearching(count, pct);
      case PdfSearchUiStatus.completedWithMatches:
        return l10n.pdfSearchCompletedCount(count);
      case PdfSearchUiStatus.resultLimitReached:
        return l10n.pdfSearchLimitReached(count);
      case PdfSearchUiStatus.cancelled:
        final pct = ((session.searchProgress ?? 0) * 100).round();
        return l10n.pdfSearchCancelledSummary(pct, count);
      case PdfSearchUiStatus.noTextLayer:
        return l10n.pdfSearchNoTextLayerShort;
      case PdfSearchUiStatus.noMatches:
        return l10n.pdfSearchZeroMatches;
      case PdfSearchUiStatus.error:
        return l10n.pdfSearchFailed;
    }
  }

  Widget _buildSearchResults(
    BuildContext context,
    List<SearchResultModel> groupedResults,
  ) {
    final l10n = L10n.of(context);
    final session = widget.searchSession;
    if (groupedResults.isEmpty) {
      switch (widget.searchStatus) {
        case PdfSearchUiStatus.searching:
          return const Center(child: CircularProgressIndicator());
        case PdfSearchUiStatus.noTextLayer:
          return _buildSearchEmptyMessage(
            context,
            icon: Icons.document_scanner_outlined,
            title: l10n.pdfSearchNoTextLayerTitle,
            subtitle: l10n.pdfSearchNoTextLayerSubtitle,
          );
        case PdfSearchUiStatus.cancelled:
          return _buildSearchEmptyMessage(
            context,
            icon: Icons.cancel_outlined,
            title: l10n.pdfSearchCancelled,
          );
        case PdfSearchUiStatus.error:
          return _buildSearchEmptyMessage(
            context,
            icon: Icons.error_outline,
            title: l10n.pdfSearchFailed,
            subtitle: widget.searchErrorMessage,
          );
        case PdfSearchUiStatus.noMatches:
        case PdfSearchUiStatus.completedWithMatches:
        case PdfSearchUiStatus.resultLimitReached:
        case PdfSearchUiStatus.idle:
          return _buildSearchEmptyMessage(
            context,
            icon: Icons.search_off,
            title: l10n.pdfSearchNoMatches,
          );
      }
    }

    return ListView.builder(
      itemCount: groupedResults.length,
      itemBuilder: (context, groupIndex) {
        final group = groupedResults[groupIndex];
        return Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                group.label,
                style: Theme.of(context).textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
              ),
              const SizedBox(height: 4),
              for (final sub in group.subitems)
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () async {
                    final generation = session.searchSession;
                    final go =
                        await previewReaderMatch(context, group.label, sub);
                    if (go != true ||
                        !mounted ||
                        generation != session.searchSession) return;
                    // Results can change while the preview is open. Resolve
                    // the exact hit again, never fall back to a page-only jump.
                    final matchIdx = session.matches.indexWhere((m) =>
                        PdfLocator.encodeSelectionAnchor(
                          startPage: m.pageNumber,
                          startOffset: m.start,
                          endOffset: m.end,
                        ) ==
                        sub.cfi);
                    if (matchIdx < 0) return;
                    final navigated = await widget.onGoToSearchMatch(matchIdx);
                    if (mounted && navigated) widget.onCloseDrawer();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    child: RichText(
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      text: TextSpan(
                        style: Theme.of(context).textTheme.bodySmall,
                        children: [
                          TextSpan(text: sub.pre),
                          TextSpan(
                            text: sub.match,
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: Theme.of(context).colorScheme.primary,
                              backgroundColor: Theme.of(context)
                                  .colorScheme
                                  .primaryContainer
                                  .withValues(alpha: 0.6),
                            ),
                          ),
                          TextSpan(text: sub.post),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildSearchEmptyMessage(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? subtitle,
  }) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 36,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 10),
            Text(
              title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            if (subtitle != null && subtitle.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyTocState(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.menu_book_outlined,
            size: 40,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(
            L10n.of(context).pdfNoToc,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (widget.totalPages > 0) ...[
            const SizedBox(height: 6),
            Text(
              '${widget.currentPage} / ${widget.totalPages}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ],
      ),
    );
  }

  List<Widget> _buildTocWidgets(BuildContext context, List<TocItem> items) {
    final widgets = <Widget>[];
    for (final item in items) {
      final key = _itemKey(item);
      final isExpanded = _expandedKeys.contains(key);
      final isCurrent =
          item.href.isNotEmpty && item.href == widget.currentChapterHref;
      widgets.add(
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: !widget.isDocumentReady
              ? null
              : () async {
                  await widget.onGoToHref(item.href);
                  if (mounted) widget.onCloseDrawer();
                },
          child: Padding(
            padding: EdgeInsets.only(
              left: (item.level * 14.0).clamp(0.0, 56.0),
              top: 8,
              bottom: 8,
              right: 4,
            ),
            child: Row(
              children: [
                if (item.subitems.isNotEmpty)
                  GestureDetector(
                    onTap: () {
                      setState(() {
                        if (isExpanded) {
                          _expandedKeys.remove(key);
                        } else {
                          _expandedKeys.add(key);
                        }
                      });
                    },
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Icon(
                        isExpanded ? Icons.expand_more : Icons.chevron_right,
                        size: 18,
                      ),
                    ),
                  )
                else
                  const SizedBox(width: 24),
                Expanded(
                  child: Text(
                    item.label,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontWeight:
                          isCurrent ? FontWeight.bold : FontWeight.normal,
                      color: isCurrent
                          ? Theme.of(context).colorScheme.primary
                          : null,
                    ),
                  ),
                ),
                if (item.startPage > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: Text(
                      '${item.startPage}',
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
      if (item.subitems.isNotEmpty && isExpanded) {
        widgets.addAll(_buildTocWidgets(context, item.subitems));
      }
    }
    return widgets;
  }

  Widget _buildBookmarksTab(BuildContext context) {
    final bookmarkList = ref.watch(BookmarkProvider(widget.bookId));
    return bookmarkList.when(
      data: (bookmarks) {
        if (bookmarks.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  L10n.of(context).noBookmarks,
                  style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                ),
                const SizedBox(height: 16),
                Text(
                  L10n.of(context).noBookmarksTip,
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          );
        }
        return ListView.builder(
          itemCount: bookmarks.length,
          itemBuilder: (context, index) {
            final bookmark = bookmarks[index];
            return Padding(
              padding: const EdgeInsets.only(bottom: 8.0),
              child: BookmarkItem(
                bookmark: bookmark,
                onTap: (cfi) async {
                  if (!widget.isDocumentReady) return;
                  final page = PdfLocator.extractPageNumber(
                    cfi,
                    maxPage: widget.totalPages,
                  );
                  if (page != null) {
                    await widget.onGoToPage(page);
                    if (mounted) widget.onCloseDrawer();
                  }
                },
                onDelete: (id) {
                  ref
                      .read(BookmarkProvider(widget.bookId).notifier)
                      .removeBookmark(id: id);
                },
              ),
            );
          },
        );
      },
      error: (error, stackTrace) => errorHandler(error, stack: stackTrace),
      loading: () => const Center(child: CircularProgressIndicator()),
    );
  }
}
