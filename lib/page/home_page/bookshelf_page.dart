import 'package:anx_reader/widgets/bookshelf/folder_manager.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'dart:math';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/tag.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/sort_field.dart';
import 'package:anx_reader/enums/sort_order.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/tag.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/book_filters.dart';
import 'package:anx_reader/providers/tags.dart';
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/page/search/search_page.dart';
import 'package:anx_reader/utils/color/hash_color.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/widgets/bookshelf/book_folder.dart';
import 'package:anx_reader/widgets/bookshelf/recently_deleted_page.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/page/settings_page/sync.dart' show showAnxCloudLoginDialog;
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/tag_chip.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:provider/provider.dart';

class BookshelfPage extends ConsumerStatefulWidget {
  const BookshelfPage({super.key, this.controller});
  final ScrollController? controller;

  @override
  ConsumerState<BookshelfPage> createState() => BookshelfPageState();
}

class BookshelfPageState extends ConsumerState<BookshelfPage>
    with AutomaticKeepAliveClientMixin {
  late final _scrollController = widget.controller ?? ScrollController();
  bool _filtersExpanded = false;
  bool _dragging = false;
  final GlobalKey _tagButtonKey = GlobalKey();

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    if (widget.controller == null) _scrollController.dispose();
    super.dispose();
  }

  Future<void> _importBook() async {
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: true,
      );
    } catch (e) {
      if (!mounted) return;
      AnxToast.show(L10n.of(context).filePickerFailed(e.toString()));
      return;
    }

    if (result == null) {
      return;
    }

    await _importSelection(
        result.files.map((file) => (path: file.path, name: file.name)),
        stage: !AnxPlatform.isAndroid);
  }

  Future<void> _importSelection(Iterable<({String? path, String name})> items,
          {required bool stage}) =>
      importLocalBookSelection(ref, items, stage: stage);

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final statusFilter = ref.watch(readingStatusFilterNotifierProvider);
    final selectedTags = ref.watch(tagSelectionProvider);
    final tagsAsync = ref.watch(tagListProvider);

    final shelf = ref.watch(bookListProvider);
    final allBooks = ref.read(bookListProvider.notifier).library;
    final comicCount = allBooks.where((b) => b.isComic).length;
    final bookCount = allBooks.length - comicCount;
    final selected = ref.watch(comicsShelfProvider);
    final comics = comicCount > 0 && (selected ?? bookCount == 0);
    final prefs = context.watch<Prefs>();
    final list = prefs.bookshelfListView;
    final filtered =
        statusFilter != ReadingStatusFilter.none || selectedTags.isNotEmpty;
    final l10n = L10n.of(context);
    final colors = Theme.of(context).colorScheme;

    final searchLabel = comics ? l10n.shelfComicSearch : l10n.librarySearch;
    void search() {
      Navigator.of(context)
          .push(MaterialPageRoute(builder: (_) => SearchPage(comics: comics)));
    }

    void resetScroll() {
      if (_scrollController.hasClients) _scrollController.jumpTo(0);
    }

    ref.listen(comicsShelfProvider, (_, next) {
      resetScroll();
      setState(() => _filtersExpanded = false);
    });

    Widget sortMenu({bool label = false}) {
      return PopupMenuButton<Object>(
        tooltip: l10n.bookshelfSort,
        onSelected: (choice) {
          resetScroll();
          if (choice == 'folders') {
            manageFolders(context, comic: comics);
            return;
          }
          if (choice is SortFieldEnum) prefs.sortField = choice;
          if (choice is SortOrderEnum) prefs.sortOrder = choice;
          ref.read(bookListProvider.notifier).refresh();
        },
        itemBuilder: (_) => [
          for (final field in SortFieldEnum.values)
            CheckedPopupMenuItem(
                value: field,
                checked: prefs.sortField == field,
                child: Text(field.getL10n(context))),
          const PopupMenuDivider(),
          for (final order in SortOrderEnum.values)
            CheckedPopupMenuItem(
                value: order,
                checked: prefs.sortOrder == order,
                child: Text(order.getL10n(context))),
          const PopupMenuDivider(),
          PopupMenuItem(value: 'folders', child: Text(l10n.shelfManageFolders)),
        ],
        icon: label ? null : const Icon(Icons.sort),
        child: !label
            ? null
            : ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48, maxWidth: 155),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.sort, size: AnxUi.auxiliaryIcon),
                  const SizedBox(width: 5),
                  Flexible(
                      child: Text(prefs.sortField.getL10n(context),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 14, color: colors.onSurfaceVariant))),
                ]),
              ),
      );
    }

    Widget buildFilterBar() {
      final statusChips = [
        for (final (status, label) in [
          (ReadingStatusFilter.none, l10n.bookshelfAll),
          (ReadingStatusFilter.reading, l10n.bookshelfFilterReading),
          (ReadingStatusFilter.finished, l10n.bookshelfFilterFinished),
          (ReadingStatusFilter.notStarted, l10n.bookshelfFilterNotStarted),
        ])
          _StatusChip(
            label: label,
            selected: statusFilter == status,
            onTap: () {
              resetScroll();
              ref
                  .read(readingStatusFilterNotifierProvider.notifier)
                  .toggle(status);
            },
          ),
      ];

      Future<void> showTagEditDialog(Tag tag) async {
        await TagChip.showEditDialog(
          context: context,
          initialName: tag.name,
          initialColor: tag.color ?? hashColor(tag.name),
          onRename: (newName) async {
            await ref
                .read(tagListProvider.notifier)
                .updateTag(tag.id, newName: newName);
            ref.read(bookListProvider.notifier).refresh();
          },
          onColorChange: (color) async {
            await ref
                .read(tagListProvider.notifier)
                .updateTag(tag.id, color: color);
            ref.read(bookListProvider.notifier).refresh();
          },
          onDelete: () async {
            final bookIds = await bookTagDao.fetchBookIdsForTag(tag.id);
            if (!context.mounted) return;
            final removeEverywhere = await showDialog<bool>(
              context: context,
              builder: (context) => AlertDialog(
                content: Text(l10n.tagDeleteImpact(bookIds.length)),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context, false),
                      child: Text(l10n.commonCancel)),
                  TextButton(
                      onPressed: () => Navigator.pop(context, true),
                      child: Text(l10n.commonDelete)),
                ],
              ),
            );
            if (removeEverywhere != true || !context.mounted) return;
            await ref.read(tagListProvider.notifier).deleteTag(tag.id);
            if (selectedTags.contains(tag.id)) {
              ref.read(tagSelectionProvider.notifier).toggle(tag.id);
            }
            ref.read(bookListProvider.notifier).refresh();
          },
        );
      }

      Future<void> showTagMenu() async {
        final tags = tagsAsync.when(
          data: (value) => value,
          loading: () => const <Tag>[],
          error: (_, __) => const <Tag>[],
        );

        if (!context.mounted) return;

        final renderBox =
            _tagButtonKey.currentContext?.findRenderObject() as RenderBox?;
        final overlay =
            Overlay.of(context).context.findRenderObject() as RenderBox?;
        if (renderBox == null || overlay == null) return;

        final position = RelativeRect.fromRect(
          Rect.fromPoints(
            renderBox.localToGlobal(Offset.zero, ancestor: overlay),
            renderBox.localToGlobal(
              renderBox.size.bottomRight(Offset.zero),
              ancestor: overlay,
            ),
          ),
          Offset.zero & overlay.size,
        );

        final liveSelected = {...selectedTags};

        final boxMaxWidth = max(MediaQuery.of(context).size.width * 0.8, 500.0);

        await showMenu<int>(
          color: Colors.transparent,
          shadowColor: Colors.transparent,
          context: context,
          position: position,
          constraints: BoxConstraints(maxHeight: 360, maxWidth: boxMaxWidth),
          items: [
            PopupMenuItem<int>(
              enabled: false,
              padding: EdgeInsets.zero,
              child: Align(
                alignment: Alignment.topRight,
                child: FilledContainer(
                  constraints:
                      BoxConstraints(maxHeight: 340, maxWidth: boxMaxWidth),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                  child: StatefulBuilder(
                    builder: (context, setStateMenu) {
                      return SingleChildScrollView(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: Text(
                                  L10n.of(context).bookshelfFilterTagsTooltip),
                            ),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                if (tags.isEmpty)
                                  Text(
                                    L10n.of(context).tagsEmptyHint,
                                    style:
                                        Theme.of(context).textTheme.bodyMedium,
                                  ),
                                // "No tag" virtual option - only show when there are tags
                                if (tags.isNotEmpty)
                                  TagChip(
                                    label: L10n.of(context).noTagFilter,
                                    color: Colors.grey,
                                    selected:
                                        liveSelected.contains(kNoTagFilterId),
                                    onTap: () {
                                      setStateMenu(() {
                                        if (liveSelected
                                            .contains(kNoTagFilterId)) {
                                          liveSelected.remove(kNoTagFilterId);
                                        } else {
                                          // Mutual exclusion: clear other tags when selecting "no tag"
                                          liveSelected.clear();
                                          liveSelected.add(kNoTagFilterId);
                                        }
                                      });
                                      ref
                                          .read(tagSelectionProvider.notifier)
                                          .toggle(kNoTagFilterId);
                                      ref
                                          .read(bookListProvider.notifier)
                                          .refresh();
                                    },
                                    dense: false,
                                  ),
                                for (final tag in tags)
                                  TagChip(
                                    label: tag.name,
                                    color: tag.color,
                                    selected: liveSelected.contains(tag.id),
                                    onTap: () {
                                      setStateMenu(() {
                                        if (liveSelected.contains(tag.id)) {
                                          liveSelected.remove(tag.id);
                                        } else {
                                          // Mutual exclusion: clear "no tag" when selecting a regular tag
                                          liveSelected.remove(kNoTagFilterId);
                                          liveSelected.add(tag.id);
                                        }
                                      });
                                      ref
                                          .read(tagSelectionProvider.notifier)
                                          .toggle(tag.id);
                                      ref
                                          .read(bookListProvider.notifier)
                                          .refresh();
                                    },
                                    onLongPress: () {
                                      Navigator.of(context).pop();
                                      Future.microtask(
                                          () => showTagEditDialog(tag));
                                    },
                                    dense: false,
                                  ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      }

      final selectedTagWidgets = tagsAsync.when(
        data: (tags) {
          final tagMap = {for (final t in tags) t.id: t};
          final List<Widget> chips = [];

          // Display "no tag" chip
          if (selectedTags.contains(kNoTagFilterId)) {
            chips.add(Padding(
              padding: const EdgeInsets.only(left: 8),
              child: TagChip(
                label: L10n.of(context).noTagFilter,
                color: Colors.grey,
                selected: true,
                onTap: () {
                  ref
                      .read(tagSelectionProvider.notifier)
                      .toggle(kNoTagFilterId);
                  ref.read(bookListProvider.notifier).refresh();
                },
                dense: true,
              ),
            ));
          }

          // Display regular tag chips
          chips.addAll(selectedTags
              .where((id) => id != kNoTagFilterId)
              .map((id) => tagMap[id])
              .whereType<Tag>()
              .map((tag) => Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: TagChip(
                      label: tag.name,
                      color: tag.color,
                      selected: true,
                      onTap: () {
                        ref.read(tagSelectionProvider.notifier).toggle(tag.id);
                        ref.read(bookListProvider.notifier).refresh();
                      },
                      dense: true,
                    ),
                  )));

          return Row(children: chips);
        },
        loading: () => const SizedBox.shrink(),
        error: (_, __) => const SizedBox.shrink(),
      );

      return Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(children: [...statusChips, selectedTagWidgets]),
            ),
          ),
          IconButton(
            key: _tagButtonKey,
            icon: const Icon(Icons.sell_outlined, size: AnxUi.toolbarIcon),
            tooltip: l10n.bookshelfFilterTagsTooltip,
            onPressed: showTagMenu,
          ),
          if (list) sortMenu(),
        ],
      );
    }

    Widget buildShelf(List<List<Book>> allGroups) {
      final scoped = comicCount == 0
          ? allGroups
          : allGroups.where((group) => group.first.isComic == comics).toList();
      final groups = filtered
          ? ref
              .read(bookListProvider.notifier)
              .sortBooks(scoped.expand((g) => g).toList())
              .map((b) => [b])
              .toList()
          : scoped;
      final showResume = !list &&
          !filtered &&
          prefs.sortField == SortFieldEnum.lastReadTime &&
          prefs.sortOrder == SortOrderEnum.descending;
      // Filtering after grouping can move an older book ahead of the actual
      // latest one when a fresh import is in the same folder.
      final recent = showResume
          ? groups.expand((group) => group).fold<Book?>(null, (latest, book) {
              final read = shelfLastRead(book);
              if (read == null ||
                  shelfStatus(book) == ReadingStatusFilter.finished)
                return latest;
              return latest == null || read.isAfter(shelfLastRead(latest)!)
                  ? book
                  : latest;
            })
          : null;
      final visible = recent == null
          ? groups
          : groups
              .where(
                (group) => isShelfFolder(group) || group.first.id != recent.id,
              )
              .toList();
      final showFilters = list || filtered || _filtersExpanded;
      final bottomSpace =
          prefs.autoHideBottomBar && MediaQuery.sizeOf(context).width <= 600
              ? 100.0 + MediaQuery.paddingOf(context).bottom
              : 20.0;

      Widget item(BuildContext context, int index) {
        final group = visible[index];
        return BookFolder(
          key: ValueKey(group.first.id),
          books: group,
          showBook: filtered,
          layout: list ? BookLayout.list : BookLayout.cover,
        );
      }

      return LayoutBuilder(builder: (context, constraints) {
        final gap = constraints.maxWidth < 390 ? 12.0 : 18.0;
        final margin = constraints.maxWidth < 390 ? 14.0 : 20.0;
        final width = constraints.maxWidth - 2 * margin;
        return CustomScrollView(
          key: const PageStorageKey('home-bookshelf'),
          controller: _scrollController,
          slivers: [
            if (recent != null)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(margin, 8, margin, 8),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: groups.any(
                              (g) => isShelfFolder(g) && g.contains(recent))
                          ? BookItem(book: recent, layout: BookLayout.resume)
                          : BookFolder(
                              books: [recent], layout: BookLayout.resume),
                    ),
                  ),
                ),
              ),
            if (!list && visible.isEmpty && recent != null)
              SliverToBoxAdapter(
                  child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: sortMenu())),
            if (!list && (visible.isNotEmpty || filtered))
              SliverPadding(
                padding: EdgeInsets.symmetric(horizontal: margin),
                sliver: SliverToBoxAdapter(
                  child: Row(children: [
                    Expanded(
                        child: Text(
                            comics
                                ? recent == null
                                    ? l10n.shelfComics
                                    : l10n.shelfOtherComics
                                : recent == null
                                    ? l10n.books
                                    : l10n.bookshelfOtherBooks,
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.w600),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis)),
                    IconButton(
                      tooltip: filtered
                          ? l10n.notesPageFilterReset
                          : l10n.bookshelfFilters,
                      isSelected: showFilters,
                      onPressed: () {
                        if (filtered) {
                          ref
                              .read(
                                  readingStatusFilterNotifierProvider.notifier)
                              .clear();
                          ref.read(tagSelectionProvider.notifier).clear();
                        }
                        setState(() => _filtersExpanded = !showFilters);
                      },
                      icon: const Icon(Icons.filter_list),
                    ),
                    sortMenu(
                        label: width > 320 &&
                            MediaQuery.textScalerOf(context).scale(14) < 20),
                  ]),
                ),
              ),
            if (showFilters)
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: margin),
                  child: buildFilterBar(),
                ),
              ),
            if (groups.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(
                      filtered
                          ? Icons.filter_alt_off_outlined
                          : Icons.auto_stories_outlined,
                      size: 54,
                      color: colors.primary),
                  const SizedBox(height: 12),
                  Text(
                      filtered ? l10n.bookshelfNoMatches : l10n.bookshelfTips_1,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium),
                  if (!filtered) ...[
                    const SizedBox(height: 16),
                    FilledButton.icon(
                        onPressed: _importBook,
                        icon: const Icon(Icons.add),
                        label: Text(l10n.bookshelfAddBooks)),
                    if (!list)
                      TextButton(
                          onPressed: () =>
                              manageFolders(context, comic: comics),
                          child: Text(l10n.shelfManageFolders)),
                  ],
                ])),
              ),
            if (groups.length > 1)
              SliverToBoxAdapter(
                  child: HintBanner(
                icon: const Icon(Icons.copy),
                hintKey: HintKey.dragAndDropToCreateFolder,
                margin: EdgeInsets.fromLTRB(margin, 4, margin, 6),
                child: Text(l10n.dragAndDropToCreateFolderHint),
              )),
            if (visible.isNotEmpty)
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                    margin, list ? 0 : 10, margin, bottomSpace),
                sliver: list
                    ? SliverList.separated(
                        itemCount: visible.length,
                        itemBuilder: item,
                        separatorBuilder: (_, __) =>
                            Divider(height: 1, color: colors.outlineVariant),
                      )
                    : SliverGrid.builder(
                        gridDelegate:
                            shelfGridDelegate(context, width, gap: gap),
                        itemCount: visible.length,
                        itemBuilder: item,
                      ),
              )
            else if (recent != null)
              SliverToBoxAdapter(child: SizedBox(height: bottomSpace)),
          ],
        );
      });
    }

    final buildBookshelfBody = shelf.when(
      data: buildShelf,
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, stack) => Center(child: Text(error.toString())),
    );

    final body = DropTarget(
      onDragDone: (detail) async {
        setState(() => _dragging = false);
        await _importSelection(
            detail.files.map((file) => (path: file.path, name: file.name)),
            stage: true);
      },
      onDragEntered: (detail) {
        setState(() {
          _dragging = true;
        });
      },
      onDragExited: (detail) {
        setState(() {
          _dragging = false;
        });
      },
      child: Stack(
        children: [
          buildBookshelfBody,
          if (_dragging)
            Container(
              color: Theme.of(context).colorScheme.surface.withAlpha(90),
              child: Center(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.keyboard_double_arrow_down,
                      size: 48,
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                    Text(
                      L10n.of(context).bookshelfDragging,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );

    final searchBar = Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: colors.outlineVariant)),
      child: InkWell(
        onTap: search,
        borderRadius: BorderRadius.circular(14),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
          child: Row(children: [
            Icon(Icons.search,
                size: AnxUi.toolbarIcon, color: colors.onSurfaceVariant),
            const SizedBox(width: 10),
            Expanded(
                child: Text(searchLabel,
                    style:
                        TextStyle(fontSize: 14, color: colors.onSurfaceVariant),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis)),
          ]),
        ),
      ),
    );

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): search,
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): search,
      },
      child: Focus(
        autofocus: true,
        child: LayoutBuilder(builder: (context, constraints) {
          final wide = constraints.maxWidth >= 640;
          return Scaffold(
            appBar: AppBar(
              forceMaterialTransparency: true,
              automaticallyImplyLeading: false,
              titleSpacing: constraints.maxWidth < 390 ? 14 : 20,
              centerTitle: false,
              title: Row(children: [
                Flexible(
                    child: Text(l10n.navBarBookshelf,
                        style: Theme.of(context).textTheme.headlineSmall,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis)),
                if (ref.read(bookListProvider.notifier).hasRecentlyDeleted)
                  IconButton(
                    tooltip: l10n.shelfRecentlyDeleted,
                    icon: const Icon(Icons.restore_from_trash_outlined),
                    onPressed: () => Navigator.of(context).push(
                        MaterialPageRoute(
                            builder: (_) => const RecentlyDeletedPage())),
                  ),
                if (wide) ...[
                  const SizedBox(width: 24),
                  Flexible(
                      flex: 3,
                      child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 440),
                          child: searchBar)),
                ],
              ]),
              actions: [
                IconButton(
                    tooltip: l10n.cloudConnect,
                    icon: const Icon(Icons.cloud_outlined),
                    onPressed: () => showAnxCloudLoginDialog(context, ref)),
                if (!wide && !list)
                  IconButton(
                      icon: const Icon(Icons.search),
                      tooltip: searchLabel,
                      onPressed: search),
                IconButton(
                  icon: Icon(list
                      ? Icons.grid_view_outlined
                      : Icons.view_list_outlined),
                  tooltip:
                      list ? l10n.bookshelfShowGrid : l10n.bookshelfShowList,
                  onPressed: () {
                    resetScroll();
                    prefs.bookshelfListView = !list;
                  },
                ),
                IconButton(
                    icon: const Icon(Icons.add),
                    tooltip: l10n.bookshelfAddBooks,
                    onPressed: _importBook),
                const SizedBox(width: 4),
              ],
            ),
            body: SafeArea(
              top: false,
              bottom: false,
              child: Column(children: [
                if (comicCount > 0)
                  _ShelfTabs(
                    comics: comics,
                    count: comics ? comicCount : bookCount,
                    onSelect: ref.read(bookListProvider.notifier).selectShelf,
                  ),
                if (!wide && list)
                  Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 14, vertical: 4),
                      child: searchBar),
                Expanded(child: body),
              ]),
            ),
          );
        }),
      ),
    );
  }
}

class _ShelfTabs extends StatelessWidget {
  const _ShelfTabs({
    required this.comics,
    required this.count,
    required this.onSelect,
  });

  final bool comics;
  final int count;
  final ValueChanged<bool> onSelect;

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget tab(bool comic, String title) {
      final selected = comic == comics;
      return Semantics(
        selected: selected,
        child: TextButton(
          key: ValueKey(comic ? 'shelf-comics' : 'shelf-books'),
          onPressed: () {
            if (!selected) onSelect(comic);
          },
          style: TextButton.styleFrom(
            shape: const RoundedRectangleBorder(),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            foregroundColor:
                selected ? colors.primary : colors.onSurfaceVariant,
            textStyle: theme.textTheme.bodyLarge?.copyWith(
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal),
          ),
          child: Stack(alignment: Alignment.bottomCenter, children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
            if (selected)
              Container(
                  height: 3,
                  width: 28,
                  decoration: BoxDecoration(
                      color: colors.primary,
                      borderRadius: BorderRadius.circular(2))),
          ]),
        ),
      );
    }

    return Container(
      margin: const EdgeInsets.fromLTRB(14, 0, 14, 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: colors.outlineVariant)),
      ),
      child: Row(children: [
        Expanded(
            flex: 2,
            child: Row(children: [
              Flexible(child: tab(false, l.books)),
              const SizedBox(width: 8),
              Flexible(child: tab(true, l.shelfComics)),
            ])),
        Flexible(
            child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: Text(
                    comics
                        ? l.shelfComicCount(count)
                        : l.bookSyncStatusBooksCount(count),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall))),
      ]),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
        selected: selected,
        child: TextButton(
          onPressed: onTap,
          style: TextButton.styleFrom(
            minimumSize: const Size(44, 44),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            foregroundColor:
                selected ? colors.primary : colors.onSurfaceVariant,
            shape: const RoundedRectangleBorder(),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
                border: Border(
                    bottom: BorderSide(
                        color: selected ? colors.primary : Colors.transparent,
                        width: 2))),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Text(label,
                  style: TextStyle(
                      fontWeight:
                          selected ? FontWeight.w600 : FontWeight.normal)),
            ),
          ),
        ));
  }
}
