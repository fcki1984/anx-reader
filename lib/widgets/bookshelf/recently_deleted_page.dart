import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> confirmBookDeletion(
    BuildContext context, WidgetRef ref, Book book) async {
  final changed = await _confirm(context, ref, book);
  if (changed && context.mounted) Navigator.pop(context);
}

Future<bool> _confirm(BuildContext context, WidgetRef ref, Book book,
    {DeletedBook? restore}) async {
  final l10n = L10n.of(context);
  final missing = restore == null
      ? !File(book.fileFullPath).existsSync()
      : !restore.hasOriginal;
  final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
            scrollable: true,
            title: Text(l10n.shelfRecentlyDeleted),
            content: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(restore == null
                      ? l10n.shelfTrashConfirm(book.title)
                      : l10n.shelfTrashRestoreConfirm(book.title)),
                  if (book.filePath.isNotEmpty)
                    Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(syncFileName(book.filePath),
                            style: Theme.of(context).textTheme.bodySmall)),
                  if (missing)
                    Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(l10n.shelfTrashMissing)),
                ]),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(l10n.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(context, true),
                  child: Text(restore == null
                      ? l10n.commonDelete
                      : l10n.shelfTrashRestore)),
            ],
          ));
  if (confirmed != true || !context.mounted) return false;
  final shelf = ref.read(bookListProvider.notifier);
  final sync = ref.read(syncProvider.notifier);
  if (sync.busyWithLibrary) {
    AnxToast.show(l10n.shelfTrashBusy);
    return false;
  }
  try {
    final bin = RecentlyDeleted(await bookDao.database);
    if (restore == null) {
      await bin.move(book);
      if (!book.isComic) {
        await BookIndex.instance
            .remove(book.id, replacedPath: book.fileFullPath);
      }
    } else {
      await bin.restore(restore, allowMissing: missing);
    }
    bookNoteDao.notifySynced();
    await shelf.refresh();
    return true;
  } catch (e) {
    AnxToast.show(
        e is BookDeletionChanged ? l10n.shelfTrashChanged : l10n.commonFailed);
    return false;
  }
}

class RecentlyDeletedPage extends ConsumerStatefulWidget {
  const RecentlyDeletedPage({super.key});
  @override
  ConsumerState<RecentlyDeletedPage> createState() =>
      _RecentlyDeletedPageState();
}

class _RecentlyDeletedPageState extends ConsumerState<RecentlyDeletedPage> {
  late Future<List<DeletedBook>> items = _load();

  Future<List<DeletedBook>> _load() async {
    final bin = RecentlyDeleted(await bookDao.database);
    await bin.reconcile();
    return bin.entries();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    return Scaffold(
      appBar: AppBar(title: Text(l10n.shelfRecentlyDeleted)),
      body: SafeArea(
        child: FutureBuilder<List<DeletedBook>>(
          future: items,
          builder: (context, snapshot) {
            if (snapshot.hasError) {
              return Center(child: Text(l10n.commonFailed));
            }
            final rows = snapshot.data;
            if (rows == null) {
              return const Center(child: CircularProgressIndicator());
            }
            if (rows.isEmpty) {
              return Center(child: Text(l10n.shelfRecentlyDeletedEmpty));
            }
            return ListView.separated(
              itemCount: rows.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final entry = rows[i];
                final book = entry.book;
                return ListTile(
                  title: Text(book.title),
                  subtitle: Text([
                    if (book.filePath.isNotEmpty) syncFileName(book.filePath),
                    l10n.shelfTrashDaysLeft(entry.daysLeft),
                    entry.hasOriginal
                        ? l10n.shelfTrashSaved
                        : l10n.shelfTrashUnavailable,
                  ].join(' · ')),
                  trailing: TextButton(
                    child: Text(l10n.shelfTrashRestore),
                    onPressed: () async {
                      final changed =
                          await _confirm(context, ref, book, restore: entry);
                      if (mounted && changed) {
                        final updated = _load();
                        setState(() {
                          items = updated;
                        });
                      }
                    },
                  ),
                );
              },
            );
          },
        ),
      ),
    );
  }
}
