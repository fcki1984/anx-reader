import 'package:anx_reader/widgets/bookshelf/folder_manager.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/bookshelf_folder_style.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/widgets/bookshelf/book_bottom_sheet.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/bookshelf/book_opened_folder.dart';
import 'package:flutter/gestures.dart' show kTouchSlop;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:provider/provider.dart';

// A named folder remains accessible even when it contains one item.
bool isShelfFolder(List<Book> group) =>
    group.length > 1 || group.first.groupId != 0;

class BookFolder extends ConsumerWidget {
  const BookFolder({
    super.key,
    required this.books,
    this.layout = BookLayout.cover,
    this.showBook = false,
  });

  final List<Book> books;
  final bool showBook;
  final BookLayout layout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final first = books.first;
    final single = showBook || !isShelfFolder(books);
    final colors = Theme.of(context).colorScheme;

    Future<void> onAcceptBook(DragTargetDetails<Book> details) async {
      if (details.data.isComic != first.isComic) return;
      final shelf = ref.read(bookListProvider.notifier);
      if (first.isComic) {
        try {
          if (first.groupId == 0) {
            await shelf.groupComics([first, details.data]);
          } else {
            await shelf.groupComics([details.data], target: first.groupId);
          }
        } catch (e) {
          if (context.mounted) {
            AnxToast.show(folderError(L10n.of(context), e));
          }
        }
        return;
      }
      try {
        await shelf.createBookGroup(
          [details.data, if (first.groupId == 0) first],
          target: first.groupId == 0 ? null : first.groupId,
        );
      } catch (e) {
        if (context.mounted) {
          AnxToast.show(folderError(L10n.of(context), e));
        }
      }
    }

    final item = single
        ? _DraggableBook(book: first, layout: layout)
        : _FolderPreview(books: books, list: layout == BookLayout.list);

    return DragTarget<Book>(
      onAcceptWithDetails: onAcceptBook,
      onWillAcceptWithDetails: (details) =>
          !showBook &&
          details.data.isComic == first.isComic &&
          !books.any((book) => book.id == details.data.id),
      builder: (context, candidates, rejected) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          border: candidates.isEmpty
              ? null
              : Border.all(color: colors.primary, width: 3),
        ),
        child: item,
      ),
    );
  }
}

class _DraggableBook extends StatefulWidget {
  const _DraggableBook({required this.book, required this.layout});
  final Book book;
  final BookLayout layout;

  @override
  State<_DraggableBook> createState() => _DraggableBookState();
}

class _DraggableBookState extends State<_DraggableBook> {
  EdgeDraggingAutoScroller? _scroller;
  Offset? _press;

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    // Draggable reports a pointer cancellation and a drop outside a target
    // identically. Only an uninterrupted press may open the actions sheet.
    final layout = widget.layout;
    final item = BookItem(book: book, layout: layout, draggable: true);
    return Listener(
        onPointerCancel: (_) => _press = null,
        child: LongPressDraggable<Book>(
          data: book,
          delay: const Duration(milliseconds: 300),
          maxSimultaneousDrags: 1,
          dragAnchorStrategy: (_, __, position) {
            _press = position;
            return Offset.zero;
          },
          feedback: Transform.translate(
            offset: const Offset(-36, -120),
            child: BookCover(book: book, width: 72, height: 108),
          ),
          onDragStarted: () {
            _scroller = EdgeDraggingAutoScroller(Scrollable.of(context),
                velocityScalar: 12);
          },
          onDragUpdate: (details) {
            final press = _press;
            if (press != null &&
                (details.globalPosition - press).distance > kTouchSlop) {
              _press = null;
            }
            if (_press == null) {
              _scroller?.startAutoScrollIfNecessary(
                Rect.fromCenter(
                    center: details.globalPosition, width: 20, height: 64),
              );
            }
          },
          onDragEnd: (details) {
            _scroller?.stopAutoScroll();
            if (details.wasAccepted ||
                _press == null ||
                widget.book.id != book.id) {
              return;
            }
            Scaffold.of(context).showBottomSheet(
              (_) => BookBottomSheet(
                  book: book, heroTag: shelfHeroTag(book, layout)),
              sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
                  ? AnimationStyle.noAnimation
                  : null,
            );
          },
          childWhenDragging: Opacity(opacity: .45, child: item),
          child: item,
        ));
  }
}

class _FolderPreview extends ConsumerWidget {
  const _FolderPreview({required this.books, required this.list});

  final List<Book> books;
  final bool list;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final style = context.watch<Prefs>().bookshelfFolderStyle;
    final colors = Theme.of(context).colorScheme;
    final name = ref
            .watch(groupDaoProvider)
            .valueOrNull
            ?.where((group) => group.id == books.first.groupId)
            .firstOrNull
            ?.name ??
        '…';
    final preview = switch (style) {
      BookshelfFolderStyle.stacked => Stack(
          children: [
            for (int i = books.take(4).length - 1; i >= 0; i--)
              Align(
                alignment: Alignment(0, 1 - i * .65),
                child: FractionallySizedBox(
                  heightFactor: .82,
                  widthFactor: 1 - i * .08,
                  child: BookCover(book: books[i], radius: list ? 3 : 6),
                ),
              ),
          ],
        ),
      BookshelfFolderStyle.grid2x2 => Container(
          decoration: BoxDecoration(
            border: Border.all(color: colors.outlineVariant),
            borderRadius: BorderRadius.circular(8),
          ),
          padding: EdgeInsets.all(list ? 3 : 6),
          child: Column(spacing: 4, children: [
            for (final offset in [0, 2])
              Expanded(
                  child: Row(spacing: 4, children: [
                for (final i in [offset, offset + 1])
                  Expanded(
                      child: i < books.length
                          ? BookCover(book: books[i], radius: list ? 2 : 4)
                          : const SizedBox.shrink()),
              ])),
          ]),
        ),
    };
    final label = Text(name,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style:
            TextStyle(fontWeight: FontWeight.w600, fontSize: 16, height: 1.35));
    final count = Text(
        books.first.isComic
            ? L10n.of(context).shelfComicCount(books.length)
            : L10n.of(context).statisticBooksRead(books.length),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
            fontSize: 14, height: 1.4, color: colors.onSurfaceVariant));

    return InkWell(
      onTap: () => showDialog(
        context: context,
        animationStyle: MediaQuery.disableAnimationsOf(context)
            ? AnimationStyle.noAnimation
            : null,
        builder: (_) =>
            BookOpenedFolder(books: books, groupName: name, list: list),
      ),
      child: list
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(children: [
                SizedBox(width: 52, height: 78, child: preview),
                const SizedBox(width: 14),
                Expanded(
                    child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [label, count])),
                const Icon(Icons.chevron_right, size: 18),
              ]),
            )
          : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: preview),
              const SizedBox(height: 8),
              SizedBox(
                  height: MediaQuery.textScalerOf(context).scale(16) * 2.8,
                  child: label),
              count,
            ]),
    );
  }
}
