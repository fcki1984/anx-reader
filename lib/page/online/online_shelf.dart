import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:collection/collection.dart' show compareNatural;
import 'package:flutter/material.dart';
import 'package:lpinyin/lpinyin.dart';

part 'online_shelf_data.dart';

/// The host replaces [books] after refreshing or returning from the reader.
/// Only the current online visit owns the selection, search and thumbnails.
class OnlineShelf extends StatefulWidget {
  const OnlineShelf({
    super.key,
    required this.connection,
    required this.books,
    required this.onRefresh,
    required this.onOpenBook,
    required this.onManage,
    this.overlayNavigation = false,
  });

  final OnlineConnection connection;
  final bool overlayNavigation;
  final List<CloudBookListEntry> books;
  final Future<void> Function() onRefresh;
  final ValueChanged<String> onOpenBook;
  final VoidCallback onManage;

  @override
  State<OnlineShelf> createState() => _OnlineShelfState();
}

class _OnlineShelfState extends State<OnlineShelf> {
  final _search = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _covers = <(String, String), Future<Uint8List?>>{};
  late int _epoch;
  int _loadId = 0;
  _ShelfData? _data;
  String? _view, _folder;
  bool _failed = false;
  double _rootOffset = 0, _refreshOffset = 0;

  bool get _active => mounted && widget.connection.isCurrent(_epoch);

  @override
  void initState() {
    super.initState();
    _epoch = widget.connection.epoch;
    _load();
  }

  @override
  void didUpdateWidget(OnlineShelf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.connection != oldWidget.connection ||
        _epoch != widget.connection.epoch) {
      _epoch = widget.connection.epoch;
      _covers.clear();
      _view = _folder = null;
      _search.clear();
      _rootOffset = _refreshOffset = 0;
    } else if (oldWidget.books == widget.books) {
      return;
    } else if (_scroll.hasClients) {
      _refreshOffset = _scroll.offset;
    }
    // A previous snapshot can contain removed books. Do not let a slow
    // metadata reply leave those entries visible or tappable.
    _failed = false;
    _data = null;
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final id = ++_loadId;
    final session = widget.connection;
    if (!_active) return;
    try {
      final (groups, prefs) = await (
        session.run(session.client.listGroups),
        session.run(session.client.shelfPreferences),
      ).wait;
      if (id != _loadId || !_active) return;
      final data = _ShelfData(widget.books, groups, prefs);
      setState(() {
        _failed = false;
        _data = data;
        // The home preference only applies when starting a visit.
        _view ??= data.home;
        if (_folder != null &&
            !data.shelves[_view]!.folders.containsKey(_folder)) {
          _folder = null;
          _refreshOffset = _rootOffset;
        }
      });
      if (_refreshOffset > 0) _restoreScroll(_refreshOffset);
      _refreshOffset = 0;
    } catch (_) {
      if (_active && id == _loadId) setState(() => _failed = true);
    }
  }

  Future<Uint8List?> _thumbnail(_Book book) {
    final version = book.blob.coverSha256!;
    final key = (book.id, version);
    // Keep a small, visit-local working set shared by folders, rows and
    // the resume card. Never use a global URL cache keyed only by book ID.
    final cached = _covers.remove(key);
    if (_covers.length >= 96) _covers.remove(_covers.keys.first);
    final session = widget.connection;
    return _covers[key] = cached ??
        session
            .run(() => session.client.coverThumbnail(book.id, version))
            .then((bytes) {
          if (bytes == null && mounted && widget.connection == session) {
            _covers.remove(key);
          }
          return bytes;
        });
  }

  void _navigate({String? view, String? folder}) {
    if (!_active) return;
    if (folder != null) {
      _rootOffset = _scroll.offset;
    }
    final target = view == null && folder == null ? _rootOffset : 0.0;
    _search.clear();
    FocusScope.of(context).unfocus();
    setState(() {
      if (view != null) _view = view;
      _folder = folder;
    });
    _restoreScroll(target);
  }

  void _restoreScroll(double target) {
    final id = _loadId;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active && id == _loadId && _scroll.hasClients) {
        _scroll.jumpTo(target.clamp(0, _scroll.position.maxScrollExtent));
      }
    });
  }

  void _query(String value) {
    setState(() {});
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _manage() {
    if (_active) widget.onManage();
  }

  void _open(_Book book) {
    if (!_active) return;
    if (book.readable) {
      widget.onOpenBook(book.id);
    } else {
      widget.onManage();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final data = _data;
    if (!_active) return const SizedBox.shrink();
    if (_failed) {
      return Center(
          child: TextButton.icon(
        icon: const Icon(Icons.refresh),
        label: Text(t.librarySearchError),
        onPressed: () {
          setState(() => _failed = false);
          _load();
        },
      ));
    }
    if (data == null) return const Center(child: CircularProgressIndicator());
    final view = _view!;
    final shelf = data.shelves[view]!;
    final folder = shelf.folders[_folder];
    final query = _search.text.trim().toLowerCase();
    final cells = shelf.results(query, folder);
    final resume = query.isEmpty && folder == null ? shelf.recent : null;
    final colors = Theme.of(context).colorScheme;
    Widget tab(String view, String label) {
      final selected = view == _view;
      return Flexible(
        child: Semantics(
            selected: selected,
            child: TextButton(
              key: ValueKey('online-shelf-$view'),
              style: TextButton.styleFrom(
                  foregroundColor: selected
                      ? colors.onPrimaryContainer
                      : colors.onSurfaceVariant,
                  backgroundColor: selected ? colors.primaryContainer : null),
              onPressed: () {
                if (!selected) _navigate(view: view);
              },
              child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
            )),
      );
    }

    final controls = Column(children: [
      LayoutBuilder(
          builder: (_, size) => Row(children: [
                Expanded(
                    child: Row(children: [
                  tab('book', t.books),
                  tab('comic', t.shelfComics),
                ])),
                IconButton(
                    tooltip: t.commonRefresh,
                    icon: const Icon(Icons.refresh),
                    onPressed: () {
                      if (_active) widget.onRefresh();
                    }),
                if (size.maxWidth >= 568)
                  TextButton.icon(
                      icon: const Icon(Icons.tune),
                      label: Text(t.onlineShelfManage),
                      onPressed: _manage)
                else
                  IconButton(
                      tooltip: t.onlineShelfManage,
                      icon: const Icon(Icons.tune),
                      onPressed: _manage),
              ])),
      const SizedBox(height: 8),
      TextField(
        controller: _search,
        textInputAction: TextInputAction.search,
        onChanged: _query,
        decoration: InputDecoration(
          hintText: view == 'comic' ? t.shelfComicSearch : t.onlineShelfSearch,
          hintMaxLines: 1,
          prefixIcon: const Icon(Icons.search),
          suffixIcon: _search.text.isEmpty
              ? null
              : IconButton(
                  tooltip: MaterialLocalizations.of(context).clearButtonTooltip,
                  icon: const Icon(Icons.clear),
                  onPressed: () {
                    _search.clear();
                    _query('');
                  },
                ),
          filled: true,
          fillColor: colors.surfaceContainerHigh,
          border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(AnxUi.panelRadius),
              borderSide: BorderSide.none),
        ),
      ),
      if (folder != null)
        Row(children: [
          BackButton(onPressed: () => _navigate()),
          Expanded(
              child: Text(folder.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleMedium)),
        ]),
      const SizedBox(height: 12),
    ]);
    return PopScope(
      canPop: folder == null && query.isEmpty,
      onPopInvokedWithResult: (popped, _) {
        if (popped || !_active) return;
        if (query.isNotEmpty) {
          _search.clear();
          _query('');
        } else if (folder != null) {
          _navigate();
        }
      },
      child: SafeArea(
          top: false,
          bottom: !widget.overlayNavigation,
          child: RefreshIndicator(
            onRefresh: () async {
              if (_active) await widget.onRefresh();
            },
            child: CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
                  sliver: SliverToBoxAdapter(child: controls),
                ),
                if (resume != null)
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    sliver: SliverToBoxAdapter(
                        child: _tile(_Cell.book(resume), resume: true)),
                  ),
                if (cells.isEmpty)
                  SliverToBoxAdapter(
                      child: Padding(
                    padding: const EdgeInsets.all(28),
                    child: Text(
                        query.isEmpty
                            ? t.bookshelfTips_1
                            : t.bookshelfNoMatches,
                        textAlign: TextAlign.center),
                  ))
                else
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                    sliver: data.list
                        ? SliverList.separated(
                            itemCount: cells.length,
                            itemBuilder: (_, i) => _tile(cells[i]),
                            separatorBuilder: (_, __) =>
                                const SizedBox(height: 8))
                        : SliverLayoutBuilder(builder: (context, constraints) {
                            final width = constraints.crossAxisExtent;
                            const gap = 12.0;
                            final columns = ((width + gap) / (data.width + gap))
                                .floor()
                                .clamp(1, 100);
                            final cellWidth = (width + gap) / columns - gap;
                            final caption =
                                MediaQuery.textScalerOf(context).scale(14) *
                                        4.5 +
                                    16;
                            return SliverGrid.builder(
                              gridDelegate:
                                  SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: columns,
                                crossAxisSpacing: gap,
                                mainAxisSpacing: gap,
                                mainAxisExtent: cellWidth * 1.4 + caption,
                              ),
                              itemCount: cells.length,
                              itemBuilder: (_, i) => _tile(cells[i]),
                            );
                          }),
                  ),
                if (widget.overlayNavigation)
                  SliverToBoxAdapter(
                      child: SizedBox(
                          height: MediaQuery.paddingOf(context).bottom)),
              ],
            ),
          )),
    );
  }

  Widget _tile(_Cell cell, {bool resume = false}) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final list = resume || _data!.list;
    final group = cell.group;
    final item = cell.books.first;
    final comic = item.shelf == 'comic';
    final progress = !item.blob.hasFile
        ? t.bookCardComicMissing
        : comic && item.comic.total > 0
            ? t.shelfComicPages(item.comic.page, item.comic.total)
            : '${item.percent}%';
    final title = Text(cell.title,
        style: theme.textTheme.titleSmall,
        maxLines: list ? 2 : 1,
        overflow: TextOverflow.ellipsis);
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (resume)
          Text(comic ? t.shelfComicContinue : t.bookshelfContinue,
              style:
                  theme.textTheme.labelLarge?.copyWith(color: colors.primary)),
        if (group == null)
          title
        else
          Row(children: [
            Icon(Icons.folder_outlined, size: 18, color: colors.primary),
            const SizedBox(width: 4),
            Expanded(child: title),
          ]),
        if (group == null && item.record.author.isNotEmpty)
          Text(item.record.author,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall),
        Text(
            group != null
                ? (comic
                    ? t.shelfComicCount(cell.books.length)
                    : t.bookSyncStatusBooksCount(cell.books.length))
                : [item.format.toUpperCase(), progress].join(' · '),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall
                ?.copyWith(color: colors.onSurfaceVariant)),
      ],
    );
    final artwork = group == null ? _cover(item) : _folderCover(cell.books);
    return Material(
      key: ValueKey(resume
          ? 'online-resume'
          : group == null
              ? 'online-book-${item.id}'
              : 'online-folder-${group.groupKey}'),
      color: resume ? colors.secondaryContainer : colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(AnxUi.panelRadius),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () =>
            group == null ? _open(item) : _navigate(folder: group.groupKey),
        child: list
            ? Padding(
                padding: const EdgeInsets.all(10),
                child: Row(children: [
                  SizedBox(width: 60, height: 84, child: artwork),
                  const SizedBox(width: 12),
                  Expanded(child: info),
                  if (resume) const Icon(Icons.arrow_forward_rounded),
                ]))
            : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                AspectRatio(aspectRatio: 5 / 7, child: artwork),
                Expanded(
                    child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 4),
                        child: Align(
                            alignment: Alignment.centerLeft, child: info))),
              ]),
      ),
    );
  }

  Widget _folderCover(List<_Book> books) {
    final grid = _data!.prefs['bookshelfFolderStyle'] == 'grid2x2';
    return LayoutBuilder(builder: (_, size) {
      final w = size.maxWidth, h = size.maxHeight;
      return Stack(children: [
        for (final (i, book)
            in books.take(grid ? 4 : 3).indexed.toList().reversed)
          Positioned(
            left: w * (grid ? i % 2 * .5 : .05 + i * .12),
            top: h * (grid ? i ~/ 2 * .5 : .13 - i * .04),
            width: w * (grid ? .5 : .66),
            height: h * (grid ? .5 : .82),
            child:
                Padding(padding: const EdgeInsets.all(1), child: _cover(book)),
          ),
      ]);
    });
  }

  Widget _cover(_Book item) {
    final prefs = _data!.prefs;
    final colors = Theme.of(context).colorScheme;
    final fallback = ColoredBox(
      color: colors.primaryContainer,
      child: Padding(
          padding: const EdgeInsets.all(5),
          child: Center(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: SizedBox(
                  width: 104,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    if (prefs['showBookTitleOnDefaultCover'] != false)
                      Text(item.record.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              color: colors.onPrimaryContainer,
                              fontWeight: FontWeight.w600),
                          textAlign: TextAlign.center),
                    Padding(
                        padding: const EdgeInsets.all(6),
                        child: Icon(Icons.menu_book_rounded,
                            color: colors.onPrimaryContainer)),
                    if (prefs['showAuthorOnDefaultCover'] != false &&
                        item.record.author.isNotEmpty)
                      Text(item.record.author,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: colors.onPrimaryContainer)),
                  ])),
            ),
          )),
    );
    return ExcludeSemantics(
        child: ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: !item.blob.hasCover
          ? fallback
          : FutureBuilder<Uint8List?>(
              key: ValueKey((item.id, item.blob.coverSha256)),
              future: _thumbnail(item),
              builder: (_, result) {
                final bytes = result.data;
                if (bytes == null || !_active) return fallback;
                return Image.memory(bytes,
                    fit: prefs['useOriginalCoverRatio'] == true
                        ? BoxFit.contain
                        : BoxFit.cover,
                    errorBuilder: (_, __, ___) => fallback);
              },
            ),
    ));
  }
}
