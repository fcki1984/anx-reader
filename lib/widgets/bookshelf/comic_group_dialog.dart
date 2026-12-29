import 'package:anx_reader/widgets/bookshelf/folder_manager.dart';
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show FolderOrder;
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The unfiltered library also includes
/// groups that happen to be hidden by the current status or tag selection.
Future<void> showShelfGroups(
    BuildContext context, WidgetRef ref, Book book) async {
  final l = L10n.of(context);
  final selected = await showDialog<({int? id, String? name})>(
    context: context,
    builder: (_) => _ShelfGroups(book: book),
  );
  if (selected == null || !context.mounted) return;
  final shelf = ref.read(bookListProvider.notifier);
  Navigator.of(context).pop();
  try {
    if (book.isComic) {
      await shelf.groupComics([book], target: selected.id, name: selected.name);
    } else if (selected.id != null) {
      await shelf.createBookGroup([book], target: selected.id);
    } else {
      await shelf.createNamedFolder(book, selected.name!);
    }
  } catch (e) {
    AnxToast.show(folderError(l, e));
  }
}

class _ShelfGroups extends ConsumerStatefulWidget {
  const _ShelfGroups({required this.book});
  final Book book;

  @override
  ConsumerState<_ShelfGroups> createState() => _ShelfGroupsState();
}

class _ShelfGroupsState extends ConsumerState<_ShelfGroups> {
  bool creating = false;
  String name = '';

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    ref.watch(bookListProvider);
    final shelf = ref.read(bookListProvider.notifier);
    final groups = ref.watch(groupDaoProvider).valueOrNull ?? const [];
    void create() {
      if (name.isNotEmpty) Navigator.pop(context, (id: null, name: name));
    }

    return AlertDialog(
      title: Text(creating
          ? l.shelfComicCreateFolder
          : widget.book.isComic
              ? l.shelfComicFolder
              : l.shelfMoveToFolder),
      scrollable: true,
      content: creating
          ? TextField(
              autofocus: true,
              decoration: InputDecoration(labelText: l.shelfComicFolderName),
              onChanged: (value) => setState(() => name = value.trim()),
              onSubmitted: (_) => create(),
            )
          : Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.create_new_folder_outlined),
                title: Text(l.shelfComicCreateFolder),
                onTap: () => setState(() => creating = true),
              ),
              if (widget.book.groupId != 0)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.folder_off_outlined),
                  title: Text(l.shelfComicRemoveFolder),
                  onTap: () => Navigator.pop(context, (id: 0, name: null)),
                ),
              for (final group in groups)
                if (group.id > 0 &&
                    FolderOrder.accepts(shelf.folderShelf(group.id),
                        FolderScope.of(widget.book)) &&
                    group.id != widget.book.groupId)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(group.name),
                    onTap: () =>
                        Navigator.pop(context, (id: group.id, name: null)),
                  ),
            ]),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l.commonCancel)),
        if (creating)
          FilledButton(
              onPressed: name.isEmpty ? null : create,
              child: Text(l.commonSave)),
      ],
    );
  }
}
