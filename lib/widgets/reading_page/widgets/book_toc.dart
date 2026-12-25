import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/book_player/toc_thought.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/widgets/reading_page/search_preview.dart';
import 'package:anx_reader/widgets/reading_page/widgets/txt_outline_page.dart';
import 'package:anx_reader/widgets/reading_page/widgets/epub_outline_page.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:scrollable_positioned_list/scrollable_positioned_list.dart';

class BookToc extends ConsumerStatefulWidget {
  const BookToc({
    super.key,
    required this.epubPlayerKey,
    required this.hideAppBarAndBottomBar,
    required this.closeDrawer,
  });

  final GlobalKey<EpubPlayerState> epubPlayerKey;
  final Function hideAppBarAndBottomBar;
  final VoidCallback closeDrawer;

  @override
  ConsumerState<BookToc> createState() => _BookTocState();
}

class _BookTocState extends ConsumerState<BookToc>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;
  bool _dirty = true;
  int _interaction = 0;
  bool _browsing = false;

  void _manualBrowse() {
    _interaction++;
    _pendingScrollKey = null;
    _browsing = true;
  }

  final TextEditingController searchBarController = TextEditingController();
  final ScrollController searchResultsScrollController = ScrollController();
  List<TocItem> tocItems = const [];
  List<_VisibleTocEntry> _visibleItems = const [];
  final Set<String> _expandedItemKeys = {};
  final ItemScrollController _itemScrollController = ItemScrollController();
  final ItemPositionsListener _itemPositionsListener =
      ItemPositionsListener.create();
  String? _lastAutoScrolledHref;
  String? _pathHref;
  List<TocItem> _currentPath = const [];
  Object? _countedNotes;
  Map<String, int> _thoughtCounts = const {};
  String? _pendingScrollKey;
  bool _pendingScrollAnimated = false;
  bool _hasRestoredScrollPosition = false;
  bool _titleFilterMode = false;
  String _titleFilterQuery = '';

  @override
  void initState() {
    super.initState();
    searchBarController.text = ref.read(tocSearchProvider).query ?? '';
    // Add listener to save scroll position
    searchResultsScrollController.addListener(_saveScrollPosition);
  }

  void _saveScrollPosition() {
    if (searchResultsScrollController.hasClients) {
      ref.read(tocSearchProvider.notifier).updateScrollOffset(
            searchResultsScrollController.offset,
          );
    }
  }

  @override
  void dispose() {
    searchBarController.dispose();
    searchResultsScrollController.dispose();
    super.dispose();
  }

  String _keyForItem(TocItem item) => '${item.id}_${item.href}_${item.label}';

  bool _openingThoughts = false;

  Future<void> _openThoughts(TocThought target, bool hasThoughts) async {
    final player = widget.epubPlayerKey.currentState;
    if (player == null || _openingThoughts) return;
    _openingThoughts = true;
    final book = player.book;
    try {
      final quote = await target.resolve(book, player.webViewController);
      if (!mounted ||
          !player.mounted ||
          player.book.id != book.id ||
          !identical(player, widget.epubPlayerKey.currentState)) return;
      if (quote == null) throw StateError('No chapter position');
      await showThoughts(context, book, quote,
          write: !hasThoughts, allowAI: true);
      if (mounted) ref.invalidate(bookNotesControllerProvider(book));
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).tocThoughtsUnavailable)));
      }
    } finally {
      _openingThoughts = false;
    }
  }

  List<TocItem>? _findPath(List<TocItem> items, String href) {
    for (final item in items) {
      if (item.href == href) {
        return [item];
      }
      final nested = _findPath(item.subitems, href);
      if (nested != null) {
        return [item, ...nested];
      }
    }
    return null;
  }

  void _ensureItemVisible(TocItem item, {bool animated = false}) {
    if (!mounted) {
      return;
    }
    final path = _findPath(tocItems, item.href);
    if (path == null) {
      return;
    }

    final keysToExpand = <String>{};
    for (final ancestor in path) {
      if (ancestor.subitems.isNotEmpty) {
        final key = _keyForItem(ancestor);
        if (!_expandedItemKeys.contains(key)) {
          keysToExpand.add(key);
        }
      }
    }

    final interaction = _interaction;
    void scheduleScroll() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || interaction != _interaction) return;
        final key = _keyForItem(item);
        if (!_itemScrollController.isAttached) {
          _pendingScrollKey = key;
          _pendingScrollAnimated = animated;
          return;
        }
        final index = _visibleItems.indexWhere((entry) => entry.key == key);
        if (index == -1) {
          _pendingScrollKey = key;
          _pendingScrollAnimated = animated;
          return;
        }
        _pendingScrollKey = null;
        _pendingScrollAnimated = false;
        if (!animated || MediaQuery.disableAnimationsOf(context)) {
          _itemScrollController.jumpTo(index: index);
          return;
        }
        const duration = Duration(milliseconds: 250);
        _itemScrollController.scrollTo(
          index: index,
          duration: duration,
          curve: Curves.easeInOut,
          alignment: 0.0,
        );
      });
    }

    if (keysToExpand.isNotEmpty) {
      setState(() {
        _dirty = true;
        _expandedItemKeys.addAll(keysToExpand);
      });
    }
    scheduleScroll();
  }

  void _scrollToCurrent({bool animated = false}) {
    final currentHref = widget.epubPlayerKey.currentState?.chapterHref ?? '';
    if (currentHref.isEmpty) {
      return;
    }
    final path = _findPath(tocItems, currentHref);
    if (path == null || path.isEmpty) {
      return;
    }
    _ensureItemVisible(path.last, animated: animated);
  }

  void _toggleExpanded(TocItem item) {
    _manualBrowse();
    _dirty = true;
    final key = _keyForItem(item);
    setState(() {
      if (_expandedItemKeys.contains(key)) {
        _expandedItemKeys.remove(key);
      } else {
        _expandedItemKeys.add(key);
      }
    });
  }

  void _pruneExpandedKeys(List<TocItem> items) {
    final validKeys = <String>{};

    void collect(List<TocItem> children) {
      for (final child in children) {
        final key = _keyForItem(child);
        validKeys.add(key);
        if (child.subitems.isNotEmpty) {
          collect(child.subitems);
        }
      }
    }

    collect(items);
    _expandedItemKeys.removeWhere((key) => !validKeys.contains(key));
  }

  List<_VisibleTocEntry> _buildVisibleItems(List<TocItem> items,
      {bool includeCollapsed = false}) {
    final entries = <_VisibleTocEntry>[];

    void visit(List<TocItem> nodes, List<TocItem> ancestors) {
      for (final node in nodes) {
        final key = _keyForItem(node);
        final isExpanded = _expandedItemKeys.contains(key);
        entries.add(
          _VisibleTocEntry(
            item: node,
            key: key,
            target: TocThought([...ancestors, node]),
            isExpanded: isExpanded,
          ),
        );
        if (node.subitems.isNotEmpty && (isExpanded || includeCollapsed)) {
          visit(node.subitems, [...ancestors, node]);
        }
      }
    }

    visit(items, const []);
    return entries;
  }

  void _fulfillPendingScrollIfPossible() {
    if (!mounted) {
      return;
    }
    final pendingKey = _pendingScrollKey;
    if (pendingKey == null) {
      return;
    }
    if (!_itemScrollController.isAttached) {
      return;
    }

    final index = _visibleItems.indexWhere((entry) => entry.key == pendingKey);
    if (index == -1) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (_pendingScrollKey != pendingKey ||
          !_itemScrollController.isAttached) {
        return;
      }
      _pendingScrollKey = null;
      final animate =
          _pendingScrollAnimated && !MediaQuery.disableAnimationsOf(context);
      _pendingScrollAnimated = false;
      if (!animate) {
        _itemScrollController.jumpTo(index: index);
        return;
      }
      const duration = Duration(milliseconds: 250);
      _itemScrollController.scrollTo(
        index: index,
        duration: duration,
        curve: Curves.easeInOut,
        alignment: 0.0,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final items = ref.watch(bookTocProvider);
    if (!identical(items, tocItems)) {
      tocItems = items;
      _dirty = true;
      _interaction++;
      _pendingScrollKey = null;
      _lastAutoScrolledHref = null;
      _pathHref = null;
      _pruneExpandedKeys(tocItems);
    }
    if (_dirty) {
      _visibleItems = _buildVisibleItems(tocItems);
      _dirty = false;
    }
    _fulfillPendingScrollIfPossible();
    final tocSearchState = ref.watch(tocSearchProvider);
    final currentQuery = tocSearchState.query ?? '';
    if (!_titleFilterMode && searchBarController.text != currentQuery) {
      searchBarController.value = TextEditingValue(
        text: currentQuery,
        selection: TextSelection.collapsed(offset: currentQuery.length),
      );
    }
    final isSearchActive = tocSearchState.isActive;
    final titleFilter = _titleFilterQuery.trim().toLowerCase();
    final titleEntries = _titleFilterMode
        ? _buildVisibleItems(tocItems, includeCollapsed: titleFilter.isNotEmpty)
            .where((entry) =>
                titleFilter.isEmpty ||
                entry.item.label.toLowerCase().contains(titleFilter))
            .toList()
        : _visibleItems;
    final searchResults = tocSearchState.results;
    final showSearchProgress = tocSearchState.isSearching;
    final progressValue = tocSearchState.progress <= 0.0
        ? null
        : tocSearchState.progress.clamp(0.0, 1.0);

    // Restore scroll position when search results are available (only once)
    if (isSearchActive &&
        searchResults.isNotEmpty &&
        !_hasRestoredScrollPosition &&
        tocSearchState.scrollOffset > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && searchResultsScrollController.hasClients) {
          final targetOffset = tocSearchState.scrollOffset.clamp(
            0.0,
            searchResultsScrollController.position.maxScrollExtent,
          );
          searchResultsScrollController.jumpTo(targetOffset);
          _hasRestoredScrollPosition = true;
        }
      });
    }

    // Reset the flag when search becomes inactive
    if (!isSearchActive && _hasRestoredScrollPosition) {
      _hasRestoredScrollPosition = false;
    }

    final currentHref = widget.epubPlayerKey.currentState?.chapterHref ?? '';
    if (currentHref != _pathHref) {
      _pathHref = currentHref;
      _currentPath = currentHref.isEmpty
          ? const []
          : (_findPath(tocItems, currentHref) ?? const []);
    }
    final currentPath = _currentPath;

    if (!_browsing &&
        !_titleFilterMode &&
        !isSearchActive &&
        currentHref.isNotEmpty &&
        currentHref != _lastAutoScrolledHref &&
        currentPath.isNotEmpty) {
      _lastAutoScrolledHref = currentHref;
      final interaction = _interaction;
      final target = currentPath.last;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) {
          return;
        }
        if (interaction == _interaction) _ensureItemVisible(target);
      });
    }

    final selectedKeys = currentPath.map(_keyForItem).toSet();
    final currentState = widget.epubPlayerKey.currentState;
    Map<String, int> counts = const {};
    if (!isSearchActive && currentState != null) {
      final notes =
          ref.watch(bookNotesControllerProvider(currentState.book)).valueOrNull;
      if (notes != null && !identical(notes, _countedNotes)) {
        _countedNotes = notes;
        _thoughtCounts = <String, int>{};
        for (final note in notes.allNotes) {
          if (!note.hasThought) continue;
          final id = TocThought.idOf(note.cfi);
          if (id != null)
            _thoughtCounts.update(id, (n) => n + 1, ifAbsent: () => 1);
        }
      }
      if (notes != null) counts = _thoughtCounts;
    }
    final currentProgress = currentState == null
        ? ''
        : '${currentState.chapterCurrentPage} / ${currentState.chapterTotalPages}';

    var locatingButton = IconButton(
      icon: const Icon(Icons.my_location),
      onPressed: () {
        _scrollToCurrent(animated: true);
      },
    );

    final l10n = L10n.of(context);
    final modeLabel =
        _titleFilterMode ? l10n.tocFilterModeTitles : l10n.tocFilterModeBody;
    final modeSwitch = PopupMenuButton<bool>(
      tooltip: modeLabel,
      onSelected: (titles) {
        setState(() {
          _titleFilterMode = titles;
          final value = titles
              ? _titleFilterQuery
              : (ref.read(tocSearchProvider).query ?? '');
          searchBarController.value = TextEditingValue(
            text: value,
            selection: TextSelection.collapsed(offset: value.length),
          );
        });
      },
      itemBuilder: (_) => [
        PopupMenuItem(value: false, child: Text(l10n.tocFilterModeBody)),
        PopupMenuItem(value: true, child: Text(l10n.tocFilterModeTitles)),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Text(modeLabel),
      ),
    );
    var searchBox = SizedBox(
      height: 35,
      child: SearchBar(
        controller: searchBarController,
        shadowColor: const WidgetStatePropertyAll<Color>(Colors.transparent),
        padding: const WidgetStatePropertyAll<EdgeInsets>(
            EdgeInsets.symmetric(horizontal: 16.0)),
        leading: const Icon(Icons.search),
        trailing: [
          (_titleFilterMode ? _titleFilterQuery.isNotEmpty : isSearchActive)
              ? IconButton(
                  icon: const Icon(Icons.close),
                  onPressed: () {
                    searchBarController.clear();
                    if (_titleFilterMode) {
                      setState(() {
                        _titleFilterQuery = '';
                        if (isSearchActive) _titleFilterMode = false;
                      });
                    } else {
                      widget.epubPlayerKey.currentState?.clearSearch();
                    }
                  },
                )
              : const SizedBox(),
        ],
        onChanged: _titleFilterMode
            ? (value) => setState(() => _titleFilterQuery = value)
            : null,
        onSubmitted: (value) {
          if (_titleFilterMode) {
            setState(() => _titleFilterQuery = value);
            return;
          }
          final trimmed = value.trim();
          if (trimmed.isEmpty) {
            searchBarController.clear();
            widget.epubPlayerKey.currentState?.clearSearch();
          } else {
            widget.epubPlayerKey.currentState?.search(trimmed);
          }
        },
      ),
    );
    var searchResult = Expanded(
        child: Column(
      children: [
        const SizedBox(height: 6.0),
        if (showSearchProgress)
          LinearProgressIndicator(
            value: progressValue,
          ),
        Expanded(
          child: searchResults.isEmpty
              ? const SizedBox()
              : ListView.builder(
                  controller: searchResultsScrollController,
                  itemCount: searchResults.length,
                  itemBuilder: (context, index) {
                    return searchResultWidget(
                      searchResult: searchResults[index],
                      hideAppBarAndBottomBar: widget.hideAppBarAndBottomBar,
                      epubPlayerKey: widget.epubPlayerKey,
                      closeDrawer: widget.closeDrawer,
                    );
                  },
                ),
        ),
      ],
    ));
    final columnChildren = <Widget>[
      Row(
        children: [
          modeSwitch,
          Expanded(child: searchBox),
          if (!isSearchActive && currentState?.txtOutline != null)
            IconButton(
                icon: const Icon(Icons.format_list_numbered_rounded),
                tooltip: L10n.of(context).txtOutline,
                onPressed: () => showTxtOutline(
                    context, currentState!.book, currentState.txtOutline!)),
          if (!isSearchActive && currentState?.epubOutline != null)
            IconButton(
                icon: const Icon(Icons.format_list_numbered_rounded),
                tooltip: L10n.of(context).epubOutline,
                onPressed: () => showEpubOutline(context, currentState!.book,
                    currentState.epubOutline!, currentState.webViewController)),
          if (!isSearchActive) locatingButton,
        ],
      ),
    ];

    columnChildren.add(
      !_titleFilterMode && isSearchActive
          ? searchResult
          : Expanded(
              child: ScrollablePositionedList.builder(
                itemScrollController: _itemScrollController,
                itemPositionsListener: _itemPositionsListener,
                itemCount: titleEntries.length,
                itemBuilder: (context, index) {
                  final entry = titleEntries[index];
                  final tocItem = entry.item;
                  final key = entry.key;
                  final isSelected = selectedKeys.contains(key);
                  final isCurrentLeaf =
                      currentHref == tocItem.href && tocItem.subitems.isEmpty;

                  final count = counts[entry.target.id] ?? 0;
                  final href = TocThought.firstHref(tocItem);
                  return TocItemWidget(
                    tocItem: tocItem,
                    depth: entry.target.path.length - 1,
                    thoughtCount: count,
                    onThoughts: currentState == null
                        ? null
                        : () => _openThoughts(entry.target, count > 0),
                    isExpanded: entry.isExpanded,
                    isSelected: isSelected,
                    showProgress:
                        isCurrentLeaf && currentState?.customNavigation != true,
                    progressText: currentProgress,
                    onToggle: tocItem.subitems.isEmpty
                        ? null
                        : () => _toggleExpanded(tocItem),
                    onTap: href == null
                        ? null
                        : () {
                            widget.hideAppBarAndBottomBar(false);
                            widget.epubPlayerKey.currentState!.goToHref(href);
                            widget.closeDrawer();
                          },
                  );
                },
              ),
            ),
    );
    return Listener(
        onPointerDown: (_) => _manualBrowse(),
        onPointerSignal: (_) => _manualBrowse(),
        child: Column(children: columnChildren));
  }
}

Widget searchResultWidget({
  required SearchResultModel searchResult,
  required Function hideAppBarAndBottomBar,
  required GlobalKey<EpubPlayerState> epubPlayerKey,
  required VoidCallback closeDrawer,
}) {
  bool isExpanded = true;
  TextStyle matchStyle = TextStyle(
    color: Theme.of(navigatorKey.currentContext!).colorScheme.primary,
    fontWeight: FontWeight.bold,
  );
  TextStyle prePostStyle = const TextStyle(
    color: Colors.grey,
  );
  return StatefulBuilder(
    builder: (context, setState) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextButton(
            onPressed: () {
              setState(() {
                isExpanded = !isExpanded;
              });
            },
            child: Row(
              children: [
                Flexible(child: Text(searchResult.label)),
                isExpanded
                    ? const Icon(Icons.expand_less)
                    : const Icon(Icons.expand_more),
                // const Spacer(),
                Text(
                  searchResult.subitems.length.toString(),
                  style: const TextStyle(color: Colors.grey),
                ),
              ],
            ),
          ),
          if (isExpanded)
            for (var subItem in searchResult.subitems)
              FilledContainer(
                margin: EdgeInsets.only(bottom: 5),
                width: double.infinity,
                padding: EdgeInsets.symmetric(vertical: 8, horizontal: 12),
                radius: 10,
                child: InkWell(
                  onTap: () async {
                    await previewReaderMatchAndResume(
                      context,
                      searchResult.label,
                      subItem,
                      onResume: () async {
                        hideAppBarAndBottomBar(false);
                        final navigated = await epubPlayerKey.currentState
                                ?.goToCfiVerified(subItem.cfi, subItem.match) ??
                            false;
                        if (!navigated || !context.mounted) return false;
                        closeDrawer();
                        return true;
                      },
                    );
                  },
                  child: RichText(
                    text: TextSpan(
                      children: [
                        TextSpan(text: subItem.pre, style: prePostStyle),
                        TextSpan(text: subItem.match, style: matchStyle),
                        TextSpan(text: subItem.post, style: prePostStyle),
                      ],
                    ),
                  ),
                ),
              ),
        ],
      );
    },
  );
}

class TocItemWidget extends StatelessWidget {
  const TocItemWidget({
    super.key,
    required this.tocItem,
    required this.depth,
    required this.isExpanded,
    required this.isSelected,
    required this.showProgress,
    required this.progressText,
    required this.onToggle,
    required this.onTap,
    this.onThoughts,
    this.thoughtCount = 0,
  });

  final TocItem tocItem;
  final int depth;
  final bool isExpanded;
  final bool isSelected;
  final bool showProgress;
  final String progressText;
  final VoidCallback? onToggle;
  final VoidCallback? onTap;
  final VoidCallback? onThoughts;
  final int thoughtCount;

  TextStyle _baseStyle(BuildContext context) => TextStyle(
        fontSize: 15,
        color: Theme.of(context).colorScheme.onSurface,
      );

  TextStyle _selectedStyle(BuildContext context) => TextStyle(
        fontSize: 16,
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.bold,
      );

  @override
  Widget build(BuildContext context) {
    final labelStyle =
        isSelected ? _selectedStyle(context) : _baseStyle(context);
    final percentageStyle =
        (isSelected ? _selectedStyle(context) : _baseStyle(context))
            .copyWith(fontSize: 14, fontWeight: FontWeight.w300);

    return Column(
      children: [
        ConstrainedBox(
          constraints: BoxConstraints(minHeight: showProgress ? 60 : 40),
          child: Padding(
            padding:
                EdgeInsetsDirectional.only(start: depth.clamp(0, 3) * 16.0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (tocItem.subitems.isNotEmpty)
                  IconButton(
                    padding: const EdgeInsets.all(0),
                    icon: Icon(
                      isExpanded ? Icons.expand_less : Icons.expand_more,
                      size: 32,
                    ),
                    onPressed: onToggle,
                  )
                else if (depth > 0)
                  const SizedBox(width: 48),
                Expanded(
                  child: TextButton(
                    onPressed: onTap,
                    style: const ButtonStyle(
                      alignment: Alignment.centerLeft,
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tocItem.label.trim(),
                                style: labelStyle,
                              ),
                              if (showProgress)
                                Row(
                                  children: [
                                    const Icon(
                                        Icons.keyboard_arrow_right_rounded,
                                        size: 18),
                                    Flexible(child: Text(progressText)),
                                  ],
                                ),
                            ],
                          ),
                        ),
                        Text(
                          tocItem.percentage,
                          style: percentageStyle,
                        ),
                      ],
                    ),
                  ),
                ),
                if (onThoughts != null)
                  IconButton(
                    tooltip: tocItem.href.isEmpty && tocItem.subitems.isNotEmpty
                        ? L10n.of(context).tocThoughtsContainer
                        : L10n.of(context).tocThoughts,
                    onPressed: onThoughts,
                    icon: Badge.count(
                      count: thoughtCount,
                      isLabelVisible: thoughtCount > 0 &&
                          (Prefs().prefs.getBool('showThoughtCounts') ?? true),
                      backgroundColor: Theme.of(context).colorScheme.primary,
                      textColor: Theme.of(context).colorScheme.onPrimary,
                      child: const Icon(Icons.chat_bubble_outline_rounded,
                          size: 20),
                    ),
                  ),
              ],
            ),
          ),
        ),
        Divider(
          indent: 10,
          endIndent: 20,
          thickness: 1,
          color: Colors.grey.withAlpha(110),
        ),
      ],
    );
  }
}

class _VisibleTocEntry {
  const _VisibleTocEntry({
    required this.item,
    required this.key,
    required this.target,
    required this.isExpanded,
  });

  final TocItem item;
  final String key;
  final TocThought target;
  final bool isExpanded;
}
