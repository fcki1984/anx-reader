import 'package:anx_reader/widgets/bookshelf/folder_manager.dart';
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
      if (!mounted || group == null) return;
      final updatedGroup = group.copyWith(name: _nameController.text.trim());
      await ref.read(groupDaoProvider.notifier).updateGroup(updatedGroup);
      if (!mounted) return;

      setState(() {
        currentGroupName = updatedGroup.name;
        isEditingName = false;
      });
    } catch (e) {
      if (mounted) AnxToast.show(folderError(L10n.of(context), e));
    }
  }

  Future<void> _order() async {
    final shelf = ref.read(bookListProvider.notifier);
    final id = books.first.groupId;
    final l = L10n.of(context);
    // Always reorder the full folder, even when a shelf filter is active.
    final members = shelf.orderedFolder(shelf.sortBooks(shelf.library
        .where((b) => b.groupId == id && b.isComic == books.first.isComic)
        .toList()));
    if (members.isEmpty) return;
    final result = await showFolderOrder(context, members,
        manual: shelf.isManual(id, comic: books.first.isComic));
    if (!mounted || result == null) return;
    try {
      await shelf.saveFolderOrder(members, reset: !result);
      if (!mounted) return;
      final next = ref
          .read(bookListProvider)
          .valueOrNull
          ?.where((g) =>
              g.first.groupId == id &&
              g.first.isComic == widget.books.first.isComic)
          .firstOrNull;
      if (next != null) setState(() => books = [...next]);
    } catch (_) {
      if (mounted) AnxToast.show(l.commonFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final comic = widget.books.first.isComic;
    ref.listen(bookListProvider, (_, next) {
      if (!next.hasValue || next.isLoading) return;
      final id = widget.books.first.groupId;
      final members = next.requireValue
          .where((group) =>
              group.first.isComic == comic && group.first.groupId == id)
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
    Future<void> removeMembers(List<Book> members) async {
      if (members.isEmpty) return;
      try {
        final shelf = ref.read(bookListProvider.notifier);
        if (comic) {
          await shelf.groupComics(members, target: 0);
        } else {
          await shelf.createBookGroup(members, target: 0);
        }
      } catch (_) {
        if (context.mounted) {
          AnxToast.show(comic
              ? L10n.of(context).shelfComicGroupFailed
              : L10n.of(context).commonFailed);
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
                  onPressed: () => removeMembers([books[index]]),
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
        child: Column(children: [
          if (isEditingName &&
              ref
                      .read(bookListProvider.notifier)
                      .folderShelf(books.first.groupId) ==
                  'mixed')
            Text(L10n.of(context).shelfSharedWarning),
          if (isEditing)
            Text(L10n.of(context).shelfFolderEmptyHint,
                style: Theme.of(context).textTheme.bodySmall),
          Expanded(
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
                          ))),
        ]),
      ),
      actions: [
        if (!isEditing && books.isNotEmpty && books.first.groupId > 0)
          IconButton(
              tooltip: L10n.of(context).folderManualOrder,
              icon: const Icon(Icons.swap_vert),
              onPressed: _order),
        TextButton(
            onPressed: () async {
              final group = await ref
                  .read(groupDaoProvider.notifier)
                  .getGroup(widget.books.first.groupId);
              if (context.mounted && group != null)
                await confirmDissolve(context, ref, group);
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

/// Only the working copy is reordered until the reader saves.
Future<bool?> showFolderOrder(BuildContext context, List<Book> members,
    {required bool manual}) {
  final l = L10n.of(context);
  return showModalBottomSheet<bool>(
      context: context,
      sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      useSafeArea: true,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
          child: FractionallySizedBox(
              heightFactor: .7,
              child: StatefulBuilder(
                  builder: (ctx, update) => Column(children: [
                        Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: Row(children: [
                              Expanded(
                                  child: Text(l.folderManualOrder,
                                      style:
                                          Theme.of(ctx).textTheme.titleLarge)),
                              FilledButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  child: Text(l.commonSave)),
                            ])),
                        Expanded(
                            child: ReorderableListView.builder(
                                buildDefaultDragHandles: false,
                                itemCount: members.length,
                                onReorderItem: (a, b) => update(() {
                                      final moved = members.removeAt(a);
                                      members.insert(b, moved);
                                    }),
                                itemBuilder: (_, i) => ListTile(
                                      key: ValueKey(members[i].id),
                                      leading: Text('${i + 1}'),
                                      title: Text(members[i].title,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis),
                                      trailing: ReorderableDragStartListener(
                                          index: i,
                                          child: const SizedBox.square(
                                              dimension: 48,
                                              child: Icon(Icons.drag_handle))),
                                    ))),
                        if (manual)
                          TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: Text(l.folderShelfOrder)),
                      ])))));
}
