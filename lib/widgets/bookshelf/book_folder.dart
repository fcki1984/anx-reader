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
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:provider/provider.dart';

// A named comic series remains accessible even when it contains one volume.
bool isShelfFolder(List<Book> group) =>
    group.length > 1 || (group.first.isComic && group.first.groupId != 0);

class BookFolder extends ConsumerWidget {
  const BookFolder({
    super.key,
    required this.books,
    this.layout = BookLayout.cover,
  });

  final List<Book> books;
  final BookLayout layout;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final first = books.first;
    final single = !isShelfFolder(books);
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
        } catch (_) {
          if (context.mounted) {
            AnxToast.show(L10n.of(context).shelfComicGroupFailed);
          }
        }
        return;
      }
      try {
        await shelf.createBookGroup(
          [details.data, if (first.groupId == 0) first],
          target: first.groupId == 0 ? null : first.groupId,
        );
      } catch (_) {
        if (context.mounted) {
          AnxToast.show(L10n.of(context).commonFailed);
        }
      }
    }

    final item = single
        ? _DraggableBook(book: first, layout: layout)
        : _FolderPreview(books: books, list: layout == BookLayout.list);

    return DragTarget<Book>(
      onAcceptWithDetails: onAcceptBook,
      onWillAcceptWithDetails: (details) =>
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
  PersistentBottomSheetController? _sheet;

  @override
  void dispose() {
    _scroller?.stopAutoScroll();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    return LongPressDraggable<Book>(
      data: book,
      delay: const Duration(milliseconds: 300),
      maxSimultaneousDrags: 1,
      dragAnchorStrategy: pointerDragAnchorStrategy,
      feedback: Transform.translate(
        offset: const Offset(-36, -86),
        child: BookCover(book: book, width: 72, height: 108),
      ),
      onDragStarted: () {
        _scroller = EdgeDraggingAutoScroller(Scrollable.of(context),
            velocityScalar: 12);
        _sheet = Scaffold.of(context).showBottomSheet(
          (_) => BookBottomSheet(book: book),
        );
      },
      onDragUpdate: (details) => _scroller?.startAutoScrollIfNecessary(
        Rect.fromCenter(center: details.globalPosition, width: 20, height: 64),
      ),
      onDragEnd: (details) {
        _scroller?.stopAutoScroll();
        if (details.wasAccepted) _sheet?.close();
      },
      child: BookItem(book: book, layout: widget.layout, draggable: true),
    );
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
