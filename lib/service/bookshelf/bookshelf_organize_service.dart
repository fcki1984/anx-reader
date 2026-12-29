import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/ai/tools/models/bookshelf_organize_plan.dart';
import 'package:anx_reader/service/ai/tools/tool_proposal.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class BookshelfOrganizeService {
  BookshelfOrganizeService(this._ref);

  final Ref _ref;

  Future<void> applyPlan(ToolProposal proposal) async {
    await applyBookshelfProposal(proposal);
    _ref.invalidate(bookListProvider);
    _ref.invalidate(groupDaoProvider);
  }
}

/// Validate the entire preview and move only the group pointers. Reading
/// progress, metadata and concurrent changes are never written back here.
Future<void> applyBookshelfProposal(ToolProposal proposal) async {
  if (proposal.name != 'bookshelf_organize' || !proposal.pending) {
    throw StateError('Stale proposal.');
  }
  final plan = BookshelfOrganizePlan.fromJson(proposal.plan);
  await bookDao.writeTransaction((txn) async {
    await proposal.check(txn);
    final now = DateTime.now().toIso8601String();
    final previous = {
      for (final g in plan.groups)
        for (final b in g.books) b.previousGroupId,
      for (final b in plan.ungroupedBooks) b.previousGroupId,
    };
    for (final id in previous.whereType<int>().where((id) => id > 0)) {
      await FolderScope.remember(txn, id);
    }
    Future<void> move(int book, int group) async {
      final count = await txn.update(BookDao.table, {'group_id': group},
          where: 'id = ? AND is_deleted = 0 AND deleted_at_ms IS NULL',
          whereArgs: [book]);
      if (count != 1) throw StateError('Missing book.');
    }

    for (final group in plan.groups) {
      final name =
          (group.proposedName ?? group.currentName ?? 'New group').trim();
      if (group.createNew) {
        final row = (await txn.query('tb_books',
                columns: ['file_path'],
                where: 'id=?',
                whereArgs: [group.books.first.bookId]))
            .single;
        final comic =
            (row['file_path'] as String).toLowerCase().endsWith('.cbz');
        await FolderScope.create(txn, name, comic ? 'comic' : 'book',
            id: group.groupId);
      } else if (group.willRename && name.isNotEmpty) {
        await txn.update('tb_groups', {'name': name, 'update_time': now},
            where: 'id = ?', whereArgs: [group.groupId]);
      }
      for (final book in group.books) {
        await move(book.bookId, group.groupId);
      }
    }
    for (final book in plan.ungroupedBooks) {
      await move(book.bookId, 0);
    }
    for (final id in plan.cleanupGroupIds) {
      final count = await txn.rawDelete(
          'DELETE FROM tb_groups WHERE id = ? AND is_deleted = 0 '
          'AND NOT EXISTS (SELECT 1 FROM tb_books WHERE group_id = ?) '
          'AND NOT EXISTS (SELECT 1 FROM tb_groups WHERE parent_id = ?)',
          [id, id, id]);
      if (count != 1) throw StateError('Group missing or still in use.');
    }
  });
  await proposal.markApplied();
}

final bookshelfOrganizeServiceProvider =
    Provider<BookshelfOrganizeService>((ref) => BookshelfOrganizeService(ref));
