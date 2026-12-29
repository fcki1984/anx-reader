import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show FolderOrder;
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

import 'base_tool.dart';

typedef LocalProposalReview = ({
  String digest,
  List<String> targets,
  String? note
});

/// The chat carries an opaque receipt ID. Only the device that produced the
/// preview knows which session, exact proposal and database rows it covered.
class ToolProposal {
  ToolProposal(this.name, this.plan);
  final String name;
  final JsonMap plan;

  String get _key {
    final id = plan['proposal'] ?? readingDigest([name, plan]);
    return '${SessionTools.proposalPrefix}$id';
  }

  List<String> get _receipt {
    final value = Prefs().prefs.get(_key);
    if (value is! List ||
        value.length != 3 ||
        value.any((e) => e is! String) ||
        value[1] != readingDigest([name, plan])) return [];
    return value.cast<String>();
  }

  bool get applied => _receipt.lastOrNull == 'applied';
  bool canReview(String? sessionId) {
    final raw = Prefs().prefs.get(_key);
    return sessionId != null &&
        SessionTools(sessionId).enabled.contains(name) &&
        (raw == null || _receipt.firstOrNull == sessionId && !applied);
  }

  bool pendingHere(String? sessionId) =>
      pending && _receipt.first == (sessionId ?? '');
  bool get pending {
    final receipt = _receipt;
    return receipt.isNotEmpty &&
        receipt.last != 'applied' &&
        SessionTools(receipt.first.isEmpty ? null : receipt.first)
            .enabled
            .contains(name);
  }

  Future<void> prepare(String? sessionId) async {
    plan['proposal'] = const Uuid().v4();
    await _remember(sessionId, await bookDao.transaction(_snapshot));
  }

  Future<void> _remember(String? sessionId, String digest) async {
    if (!await Prefs().prefs.setStringList(_key, [
      sessionId ?? '',
      readingDigest([name, plan]),
      digest
    ])) {
      throw StateError('Could not retain the local preview.');
    }
  }

  Future<LocalProposalReview> review(String sessionId) async {
    if (!canReview(sessionId)) throw StateError('Permission unavailable.');
    return bookDao.transaction((txn) async {
      final targets = <String>[];
      String? note;
      final digest =
          await _snapshot(txn, targets: targets, note: (value) => note = value);
      return (digest: digest, targets: targets, note: note);
    });
  }

  Future<void> confirmReview(
      String sessionId, LocalProposalReview preview) async {
    final current = await bookDao.transaction(_snapshot);
    if (!canReview(sessionId) || current != preview.digest) {
      throw StateError('Targets changed.');
    }
    await _remember(sessionId, current);
  }

  Future<void> check(Transaction txn) async {
    try {
      final digest = await _snapshot(txn);
      if (!pending || _receipt.last != digest) {
        throw StateError('Stale proposal.');
      }
    } on StateError {
      if (_receipt.isNotEmpty && !applied) await Prefs().prefs.remove(_key);
      rethrow;
    }
  }

  Future<void> markApplied() async {
    final receipt = _receipt;
    if (receipt.isNotEmpty) {
      await Prefs()
          .prefs
          .setStringList(_key, [receipt[0], receipt[1], 'applied']);
    }
  }

  Future<String> _snapshot(Transaction txn,
      {List<String>? targets, void Function(String)? note}) async {
    final rows = <Object>[];
    Future<String> book(Map b) async {
      final result = await txn.query(BookDao.table,
          columns: [
            'id',
            'title',
            'author',
            'file_path',
            'file_md5',
            'create_time',
            if (name == 'bookshelf_organize') 'group_id'
          ],
          where: 'id = ? AND is_deleted = 0 AND deleted_at_ms IS NULL',
          whereArgs: [b['bookId']]);
      if (result.isEmpty ||
          result.single['title'] != (b['bookTitle'] ?? b['title']) ||
          (name == 'bookshelf_organize' &&
              (result.single['group_id'] ?? 0) != b['previousGroupId'])) {
        throw StateError('Target book changed.');
      }
      final row = result.single;
      if (b['author'] != null && row['author'] != b['author']) {
        throw StateError('Book author changed.');
      }
      targets?.add(
          "${row['title']} · ${row['author']} (#${row['id']})\n${row['file_path']}");
      rows.add(row);
      return (row['file_path'] as String).toLowerCase().endsWith('.cbz')
          ? 'comic'
          : 'book';
    }

    switch (name) {
      case 'create_book_note':
        await book(plan);
        final notes = await txn.query(BookNoteDao.table,
            columns: ['id', 'type', 'update_time', 'reader_note', 'content'],
            where:
                "book_id = ? AND cfi = ? AND type IN ('highlight','underline','bookmark')",
            whereArgs: [plan['bookId'], plan['cfi']],
            orderBy: 'update_time DESC, id DESC');
        rows.add(notes);
        if (notes.isNotEmpty) {
          note?.call(notes.first['reader_note'] as String? ?? '');
        }
        targets?.add("${plan['chapter']} · ${plan['cfi']}");
      case 'bookshelf_organize':
        final names = <String>{};
        for (final g in plan['groups']) {
          final current = await txn
              .query('tb_groups', where: 'id = ?', whereArgs: [g['groupId']]);
          if (g['createNew']
              ? current.isNotEmpty
              : current.isEmpty ||
                  current.single['is_deleted'] != 0 ||
                  current.single['name'] != g['currentName']) {
            throw StateError('Group changed.');
          }
          targets?.add(
              "${g['currentName'] ?? ''} → ${g['proposedName'] ?? g['currentName'] ?? 'New group'} (#${g['groupId']})");
          final name =
              (g['proposedName'] ?? g['currentName'] ?? 'New group') as String;
          if (!names.add(name.toLowerCase().trim()))
            throw StateError('Duplicate group.');
          await FolderScope.checkName(txn, name,
              except: g['groupId'] as int,
              parent: current.firstOrNull?['parent_id'] as int?);
          rows.add(current);
          final owner = g['createNew'] == true
              ? null
              : await FolderScope.owner(txn, g['groupId'] as int);
          if (owner == null && g['createNew'] != true)
            throw StateError('Unassigned folder.');
          if (owner == 'mixed' && name.trim() != g['currentName']) {
            if (g['sharedFolder'] != true)
              throw StateError('Shared folder changed.');
          }
          final shelves = <String>{};
          for (final b in g['books']) {
            final shelf = await book(b);
            shelves.add(shelf);
            if (owner != null && !FolderOrder.accepts(owner, shelf))
              throw StateError('Wrong shelf.');
          }
          if (g['createNew'] == true && shelves.length != 1)
            throw StateError('Choose one shelf.');
          rows.add([owner ?? shelves.single]);
        }
        for (final b in plan['ungroupedBooks']) {
          await book(b);
        }
        for (final id in plan['cleanupGroupIds']) {
          final group =
              await txn.query('tb_groups', where: 'id = ?', whereArgs: [id]);
          final owner = await FolderScope.owner(txn, id as int);
          if (group.isEmpty || owner == null)
            throw StateError('Missing group.');
          if (owner == 'mixed' &&
              !(plan['sharedCleanupIds'] as List? ?? const []).contains(id)) {
            throw StateError('Shared folder changed.');
          }
          targets?.add("− ${group.single['name']} (#$id)");
          rows.add(group);
          rows.add(await txn.query(BookDao.table,
              columns: ['id'],
              where: 'group_id = ?',
              whereArgs: [id],
              orderBy: 'id'));
        }
      case 'apply_book_tags':
        final tags = await txn.query('tb_styles',
            columns: ['id', 'font_family', 'line_height'],
            where: 'abs(font_size - 1) < 0.0001',
            orderBy: 'id');
        rows.add(tags);
        for (final b in plan['books']) {
          await book(b);
          final links = await txn.query('tb_styles',
              columns: ['letter_spacing'],
              where: 'abs(font_size - 2) < 0.0001 AND line_height = ?',
              whereArgs: [b['bookId']],
              orderBy: 'letter_spacing');
          final ids = links
              .map((row) => (row['letter_spacing'] as num).toInt())
              .toList();
          if (b['previousTags'] != null &&
              readingDigest(ids) != b['previousTags']) {
            throw StateError('Book tags changed.');
          }
          final before = tags
              .where((tag) => ids.contains(tag['id']))
              .map((tag) => tag['font_family']);
          final after = (b['finalTags'] as List).map((tag) => tag['name']);
          targets?.add("${before.join(', ')} → ${after.join(', ')}");
          rows.add(ids);
        }
        for (final tag in plan['createTags']) {
          targets?.add("+ ${tag['name']} · ${tag['rgb']}");
        }
        for (final update in [...plan['mergeTags'], ...plan['updateTags']]) {
          final id = update['sourceId'] ?? update['id'];
          final previous = update['source'] ?? update['previousName'];
          if (previous == null ||
              !tags.any(
                  (tag) => tag['id'] == id && tag['font_family'] == previous)) {
            throw StateError('Missing or changed tag.');
          }
          targets?.add(
              "$previous (#$id) → ${update['target'] ?? update['name'] ?? update['rgb']}");
          rows.add(await txn.query('tb_styles',
              columns: ['line_height'],
              where: 'abs(font_size - 2) < 0.0001 AND letter_spacing = ?',
              whereArgs: [id],
              orderBy: 'line_height'));
        }
      default:
        throw StateError('Unsupported proposal.');
    }
    return readingDigest(rows);
  }
}
