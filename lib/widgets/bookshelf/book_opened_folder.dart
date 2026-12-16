import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class BookOpenedFolder extends ConsumerStatefulWidget {
  const BookOpenedFolder({
    super.key,
    required this.books,
    required this.groupName,
    this.list = false,
  });

  final List<Book> books;
  final String groupName;
  final bool list;

  @override
  ConsumerState<BookOpenedFolder> createState() => _BookOpenedFolderState();
}

class _BookOpenedFolderState extends ConsumerState<BookOpenedFolder> {
  bool isEditing = false;
  bool isEditingName = false;
  List<Book> books = [];
  late TextEditingController _nameController;
  String currentGroupName = "";

  @override
  void initState() {
    super.initState();
    books = [...widget.books];
    currentGroupName = widget.groupName;
    _nameController = TextEditingController(text: currentGroupName);
  }

  @override
  void dispose() {
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _updateGroupName() async {
    if (books.isEmpty) return;

    final groupId = books.first.groupId;
    if (groupId <= 0) return;

    try {
      final group = await ref.read(groupDaoProvider.notifier).getGroup(groupId);
      if (group == null) return;
      final updatedGroup = group.copyWith(name: _nameController.text);
      await ref.read(groupDaoProvider.notifier).updateGroup(updatedGroup);

      setState(() {
        currentGroupName = _nameController.text;
        isEditingName = false;
      });
    } catch (e) {
      // Handle error
      setState(() {
        isEditingName = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final comic = widget.books.first.isComic;
    if (comic) {
      ref.listen(bookListProvider, (_, next) {
        if (!next.hasValue || next.isLoading) return;
        final id = widget.books.first.groupId;
        final members = next.requireValue
            .where((group) => group.first.isComic && group.first.groupId == id)
            .firstOrNull;
        if (members == null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (context.mounted && ModalRoute.isCurrentOf(context) == true) {
              Navigator.pop(context);
            }
          });
        } else {
          setState(() => books = [...members]);
        }
      });
    }
    Future<void> removeComics(List<Book> members) async {
      try {
        await ref
            .read(bookListProvider.notifier)
            .groupComics(members, target: 0);
      } catch (_) {
        if (context.mounted) {
          AnxToast.show(L10n.of(context).shelfComicGroupFailed);
        }
      }
    }

    Widget itemBuilder(BuildContext context, int index) => Stack(
          children: [
            BookItem(
                book: books[index],
                layout: widget.list ? BookLayout.list : BookLayout.cover),
            if (isEditing)
              Positioned(
                right: 0,
                top: 0,
                child: IconButton.filled(
                  onPressed: () {
                    if (comic) {
                      removeComics([books[index]]);
                      return;
                    }
                    ref
                        .read(bookListProvider.notifier)
                        .removeFromGroup(books[index]);
                    setState(() => books.removeAt(index));
                    if (books.isEmpty) Navigator.pop(context);
                  },
                  icon: const Icon(Icons.remove_circle_outline),
                ),
              ),
          ],
        );
    return AlertDialog(
      title: isEditingName
          ? Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _nameController,
                    decoration: InputDecoration(
                      border: OutlineInputBorder(),
                    ),
                    autofocus: true,
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.check),
                  onPressed: _updateGroupName,
                ),
                IconButton(
                  icon: Icon(Icons.close),
                  onPressed: () {
                    setState(() {
                      _nameController.text = currentGroupName;
                      isEditingName = false;
                    });
                  },
                ),
              ],
            )
          : InkWell(
              onTap: () {
                setState(() {
                  isEditingName = true;
                });
              },
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      currentGroupName,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Icon(
                    Icons.edit_outlined,
                    size: 18,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ],
              ),
            ),
      content: SizedBox(
        width: MediaQuery.sizeOf(context).width * .8,
        height: MediaQuery.sizeOf(context).height * .55,
        child: widget.list
            ? ListView.builder(
                itemCount: books.length, itemBuilder: itemBuilder)
            : LayoutBuilder(
                builder: (context, constraints) => GridView.builder(
                      gridDelegate: shelfGridDelegate(
                          context, constraints.maxWidth,
                          gap: 10),
                      itemCount: books.length,
                      itemBuilder: itemBuilder,
                    )),
      ),
      actions: [
        TextButton(
            onPressed: () {
              if (comic) {
                final id = widget.books.first.groupId;
                removeComics(ref
                    .read(bookListProvider.notifier)
                    .library
                    .where((book) => book.isComic && book.groupId == id)
                    .toList());
                return;
              }
              ref.read(bookListProvider.notifier).dissolveGroup(books);
              Navigator.pop(context);
            },
            child: Text(L10n.of(context).commonDissolve)),
        TextButton(
            onPressed: () {
              isEditing = !isEditing;
              setState(() {});
            },
            child: Text(isEditing
                ? L10n.of(context).commonCancel
                : L10n.of(context).commonEdit)),
      ],
    );
  }
}
