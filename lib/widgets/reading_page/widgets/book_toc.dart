import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/book_player/toc_thought.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/toc_outline.dart';
import 'package:anx_reader/widgets/reading_page/search_preview.dart';
import 'package:anx_reader/widgets/reading_page/widgets/txt_outline_page.dart';
import 'package:anx_reader/widgets/reading_page/widgets/epub_outline_page.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/providers/book_toc.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
  final _outline = TocOutline();
  final _collapsedResults = <SearchResultModel>{};
  final searchBarController = TextEditingController();
  late final ScrollController searchResultsScrollController;
  Object? _countedNotes;
  Map<String, int> _thoughtCounts = const {};
  bool _titleFilterMode = false;
  String _titleFilterQuery = '';
  String _lastQuery = '';
  String _bodyDraft = '';

  @override
  void initState() {
    super.initState();
    _lastQuery = ref.read(tocSearchProvider).query ?? '';
    searchBarController.text = _lastQuery;
    searchResultsScrollController = _SearchController(
      () => ref.read(tocSearchProvider).scrollOffset,
    )..addListener(_saveScrollPosition);
  }

  void _showQuery(String text) {
    searchBarController.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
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
          !identical(player, widget.epubPlayerKey.currentState)) {
        return;
      }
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

  Map<String, int> _countThoughts(AsyncValue<BookNotesState> value) {
    final notes = value.valueOrNull;
    if (notes == null) return const {};
    if (identical(notes, _countedNotes)) return _thoughtCounts;
    _countedNotes = notes;
    final counts = <String, int>{};
    for (final note in notes.allNotes) {
      if (!note.hasThought) continue;
      final id = TocThought.idOf(note.cfi);
      if (id != null) {
        counts.update(id, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    // A book without chapter discussions needn't rebuild the visible rows
    // when the unrelated note list finishes loading.
    return _thoughtCounts = counts.isEmpty ? const {} : counts;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final items = ref.watch(bookTocProvider);
    // Saving a search offset should not rebuild the drawer on every pixel.
    final (query, searchResults, showSearchProgress, progress) = ref.watch(
      tocSearchProvider
          .select((s) => (s.query, s.results, s.isSearching, s.progress)),
    );
    final currentQuery = query ?? '';
    if (searchResults.isEmpty) _collapsedResults.clear();
    if (_lastQuery != currentQuery) {
      _bodyDraft = _lastQuery = currentQuery;
      _collapsedResults.clear();
      if (!_titleFilterMode) _showQuery(currentQuery);
    }
    final isSearchActive = currentQuery.isNotEmpty;
    final progressValue = progress <= 0.0 ? null : progress.clamp(0.0, 1.0);
    final currentHref = widget.epubPlayerKey.currentState?.chapterHref ?? '';
    final currentState = widget.epubPlayerKey.currentState;
    Map<String, int> counts = const {};
    if ((_titleFilterMode || !isSearchActive) && currentState != null) {
      counts = ref.watch(bookNotesControllerProvider(currentState.book)
          .select(_countThoughts));
    }
    final currentProgress = currentState == null
        ? ''
        : '${currentState.chapterCurrentPage} / ${currentState.chapterTotalPages}';

    var locatingButton = IconButton(
      icon: const Icon(Icons.my_location),
      onPressed: () {
        setState(() {
          if (_titleFilterMode) {
            _titleFilterQuery = '';
            searchBarController.clear();
          }
          _outline.locate();
        });
      },
    );

    final l10n = L10n.of(context);
    final modeLabel =
        _titleFilterMode ? l10n.tocFilterModeTitles : l10n.tocFilterModeBody;
    final modeSwitch = PopupMenuButton<bool>(
      tooltip: modeLabel,
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      onSelected: (titles) {
        setState(() {
          if (!_titleFilterMode) _bodyDraft = searchBarController.text;
          _titleFilterMode = titles;
          _showQuery(titles ? _titleFilterQuery : _bodyDraft);
        });
      },
      itemBuilder: (_) => [
        PopupMenuItem(value: false, child: Text(l10n.tocFilterModeBody)),
        PopupMenuItem(value: true, child: Text(l10n.tocFilterModeTitles)),
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Text(modeLabel),
          const Icon(Icons.keyboard_arrow_down_rounded, size: 18),
        ]),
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
                        if (isSearchActive) {
                          _titleFilterMode = false;
                          _showQuery(_bodyDraft);
                        }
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
                  key: ValueKey(currentQuery),
                  controller: searchResultsScrollController,
                  itemCount: searchResults.length,
                  itemBuilder: (context, index) {
                    final result = searchResults[index];
                    return _searchResultWidget(
                      context: context,
                      isExpanded: !_collapsedResults.contains(result),
                      onToggle: () => setState(() {
                        if (!_collapsedResults.remove(result)) {
                          _collapsedResults.add(result);
                        }
                      }),
                      searchResult: result,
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
              child: _outline.build(
                items: items,
                currentHref: currentHref,
                filter: _titleFilterMode ? _titleFilterQuery : '',
                itemBuilder:
                    (context, tocItem, ancestors, selected, expanded, toggle) {
                  late final target = TocThought([...ancestors, tocItem]);
                  final count = counts.isEmpty ? 0 : counts[target.id] ?? 0;
                  final href = TocThought.firstHref(tocItem);
                  return TocItemWidget(
                    tocItem: tocItem,
                    depth: ancestors.length,
                    thoughtCount: count,
                    onThoughts: currentState == null
                        ? null
                        : () => _openThoughts(target, count > 0),
                    isExpanded: expanded,
                    isSelected: selected,
                    showProgress: selected &&
                        currentHref == tocItem.href &&
                        tocItem.subitems.isEmpty &&
                        currentState?.customNavigation != true,
                    progressText: currentProgress,
                    onToggle: toggle,
                    onTap: href == null || currentState == null
                        ? null
                        : () {
                            widget.hideAppBarAndBottomBar(false);
                            currentState.goToHref(href);
                            widget.closeDrawer();
                          },
                  );
                },
              ),
            ),
    );
    return Column(children: columnChildren);
  }
}

// Full-text results detach while the title filter is showing. Read the
// current query's offset on each attachment, including the first frame back.
class _SearchController extends ScrollController {
  _SearchController(this._readOffset) : super(keepScrollOffset: false);
  final double Function() _readOffset;
  @override
  double get initialScrollOffset => _readOffset();
}

Widget _searchResultWidget({
  required BuildContext context,
  required bool isExpanded,
  required VoidCallback onToggle,
  required SearchResultModel searchResult,
  required Function hideAppBarAndBottomBar,
  required GlobalKey<EpubPlayerState> epubPlayerKey,
  required VoidCallback closeDrawer,
}) {
  TextStyle matchStyle = TextStyle(
    color: Theme.of(context).colorScheme.primary,
    fontWeight: FontWeight.bold,
  );
  TextStyle prePostStyle = const TextStyle(
    color: Colors.grey,
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      TextButton(
        onPressed: onToggle,
        child: Row(
          children: [
            Flexible(child: Text(searchResult.label)),
            isExpanded
                ? const Icon(Icons.expand_less)
                : const Icon(Icons.expand_more),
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final labelStyle = theme.textTheme.labelLarge!.copyWith(
      color: isSelected ? colors.primary : colors.onSurface,
      fontSize: isSelected ? 16 : 15,
      fontWeight: isSelected ? FontWeight.bold : null,
    );
    final percentageStyle =
        labelStyle.copyWith(fontSize: 14, fontWeight: FontWeight.w300);
    const bubble = Icon(Icons.chat_bubble_outline_rounded, size: 20);
    final showCount = thoughtCount > 0 &&
        (Prefs().prefs.getBool('showThoughtCounts') ?? true);

    return Column(
      children: [
        Padding(
          padding: EdgeInsetsDirectional.only(start: depth.clamp(0, 3) * 12.0),
          child: Row(
            children: [
              if (tocItem.subitems.isNotEmpty)
                IconButton(
                  padding: EdgeInsets.zero,
                  icon: Icon(
                    isExpanded ? Icons.expand_less : Icons.expand_more,
                    size: 32,
                  ),
                  onPressed: onToggle,
                )
              else if (depth > 0)
                // Align leaf titles with the parent title, leaving the full
                // 48-pixel tap target on actual expansion controls.
                const SizedBox(width: 36),
              Expanded(
                child: Semantics(
                  selected: isSelected,
                  button: true,
                  enabled: onTap != null,
                  child: InkWell(
                    onTap: onTap,
                    borderRadius: BorderRadius.circular(24),
                    child: Container(
                      constraints:
                          BoxConstraints(minHeight: showProgress ? 60 : 48),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 12, vertical: 10),
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        runAlignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (!showProgress)
                            Text(tocItem.label.trim(), style: labelStyle)
                          else
                            Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(tocItem.label.trim(), style: labelStyle),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(Icons.keyboard_arrow_right_rounded,
                                        color: colors.primary, size: 18),
                                    Flexible(
                                      child: Text(progressText,
                                          style: theme.textTheme.labelLarge!
                                              .copyWith(
                                            color: colors.primary,
                                          )),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          Text(tocItem.percentage, style: percentageStyle),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              if (onThoughts != null)
                Semantics(
                  button: true,
                  child: Tooltip(
                    message: tocItem.href.isEmpty && tocItem.subitems.isNotEmpty
                        ? L10n.of(context).tocThoughtsContainer
                        : L10n.of(context).tocThoughts,
                    child: InkResponse(
                      onTap: onThoughts,
                      child: SizedBox.square(
                        dimension: 48,
                        child: Center(
                          child: showCount
                              ? Badge.count(
                                  count: thoughtCount,
                                  backgroundColor: colors.primary,
                                  textColor: colors.onPrimary,
                                  child: bubble,
                                )
                              : bubble,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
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
