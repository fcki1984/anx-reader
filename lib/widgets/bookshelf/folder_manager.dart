import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/tb_group.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show FolderOrder;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

String folderError(L10n l, Object error) =>
    error is FolderNameTaken ? error.message(l) : l.shelfComicGroupFailed;

Future<void> confirmDissolve(
    BuildContext context, WidgetRef ref, TbGroup group) async {
  final l = L10n.of(context);
  final shelf = ref.read(bookListProvider.notifier);
  final mixed = shelf.folderShelf(group.id) == 'mixed';
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
            title: Text(group.name),
            scrollable: true,
            content: Text([if (mixed) l.shelfSharedWarning, l.shelfDissolveHint]
                .join('\n')),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(l.commonDissolve)),
            ],
          ));
  if (confirmed != true || !context.mounted) return;
  try {
    await ref.read(groupDaoProvider.notifier).dissolve(group);
    await shelf.refresh();
  } catch (e) {
    if (context.mounted) AnxToast.show(folderError(l, e));
  }
}

Future<void> manageFolders(BuildContext context, {required bool comic}) {
  var view = comic ? 'comic' : 'book';
  return showDialog<void>(
    context: context,
    builder: (_) => StatefulBuilder(
        builder: (context, update) => Consumer(builder: (context, ref, _) {
              final l = L10n.of(context);
              final label = view == 'comic' ? l.shelfComics : l.books;
              final groups = ref.watch(groupDaoProvider);
              final shelf = ref.watch(bookListProvider);
              final books = ref.read(bookListProvider.notifier);
              final folders = (groups.valueOrNull ?? const <TbGroup>[])
                  .where((g) => g.id > 0)
                  .toList();
              final unassigned =
                  folders.where((g) => books.folderShelf(g.id) == null);
              final counts = <int, int>{};
              for (final book in books.library) {
                if (!book.isDeleted && FolderScope.of(book) == view) {
                  counts.update(book.groupId, (n) => n + 1, ifAbsent: () => 1);
                }
              }
              Future<void> run(Future<void> Function(GroupDao) action) async {
                try {
                  await action(ref.read(groupDaoProvider.notifier));
                  await books.refresh();
                } catch (e) {
                  if (context.mounted) AnxToast.show(folderError(l, e));
                }
              }

              Future<void> edit([TbGroup? group]) async {
                var name = group?.name ?? '';
                final value = await showDialog<String>(
                  context: context,
                  builder: (context) => AlertDialog(
                    scrollable: true,
                    title: Text(group == null
                        ? l.shelfComicCreateFolder
                        : l.commonEdit),
                    content: Column(mainAxisSize: MainAxisSize.min, children: [
                      if (group != null &&
                          books.folderShelf(group.id) == 'mixed')
                        Text(l.shelfSharedWarning),
                      TextFormField(
                        autofocus: true,
                        initialValue: name,
                        decoration:
                            InputDecoration(labelText: l.shelfComicFolderName),
                        onChanged: (v) => name = v.trim(),
                      ),
                    ]),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(l.commonCancel)),
                      FilledButton(
                          onPressed: () {
                            if (name.isNotEmpty) Navigator.pop(context, name);
                          },
                          child: Text(l.commonSave)),
                    ],
                  ),
                );
                if (!context.mounted || value == null) return;
                await run((dao) async {
                  if (group == null) {
                    await dao.createEmpty(value, view);
                  } else {
                    await dao.updateGroup(group.copyWith(name: value));
                  }
                });
              }

              return AlertDialog(
                title: Text(l.shelfManageFolders),
                scrollable: true,
                content: Column(mainAxisSize: MainAxisSize.min, children: [
                  Wrap(spacing: 8, children: [
                    for (final (key, name) in [
                      ('book', l.books),
                      ('comic', l.shelfComics)
                    ])
                      ChoiceChip(
                          label: Text(name),
                          selected: key == view,
                          onSelected: (_) => update(() => view = key)),
                  ]),
                  ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.create_new_folder_outlined),
                      title: Text(l.shelfComicCreateFolder),
                      onTap: () => edit()),
                  if (shelf.hasError || groups.hasError)
                    Text(l.commonFailed)
                  else if (!shelf.hasValue || !groups.hasValue)
                    const LinearProgressIndicator()
                  else ...[
                    for (final group in folders)
                      if (FolderOrder.accepts(
                          books.folderShelf(group.id), view))
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(group.name),
                          subtitle: Text([
                            '$label · ${counts[group.id] ?? 0}',
                            if (books.folderShelf(group.id) == 'mixed')
                              l.shelfSharedFolders,
                          ].join(' · ')),
                          onTap: () => edit(group),
                          trailing: IconButton(
                            tooltip: l.commonDissolve,
                            onPressed: () =>
                                confirmDissolve(context, ref, group),
                            icon: const Icon(Icons.folder_off_outlined),
                          ),
                        ),
                    if (unassigned.isNotEmpty) ...[
                      const Divider(),
                      Text(l.shelfUnassignedFolders),
                      for (final group in unassigned)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(group.name),
                          subtitle: Text(l.shelfFolderAssign(label)),
                          onTap: () =>
                              run((dao) => dao.assignEmpty(group, view)),
                        ),
                    ],
                  ],
                ]),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: Text(l.commonOk))
                ],
              );
            })),
  );
}
