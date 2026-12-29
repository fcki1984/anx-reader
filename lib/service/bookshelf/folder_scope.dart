import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FolderNameTaken implements Exception {
  const FolderNameTaken(this.shelf, [this.name]);
  final String? shelf;
  final String? name;

  static FolderNameTaken? fromResponse(Object? data) {
    if (data is! Map) return null;
    const prefix = 'duplicate_folder_';
    final code = data['error'];
    if (code is! String || !code.startsWith(prefix)) return null;
    return FolderNameTaken(
        code.substring(prefix.length), data['name']?.toString());
  }

  String message(L10n l) => [
        if (name?.isNotEmpty == true) name!,
        l.shelfFolderTaken(switch (shelf) {
          'book' => l.books,
          'comic' => l.shelfComics,
          'mixed' => l.shelfSharedFolders,
          _ => l.shelfUnassignedFolders,
        }),
      ].join(' · ');
}

/// Folder identity is the normalized name and parent on every client. Keep
/// the ownership check and the write in the same SQLite transaction.
abstract final class FolderScope {
  static String of(Book book) => book.isComic ? 'comic' : 'book';

  static Future<String?> owner(DatabaseExecutor db, int id) async {
    final rows = await db
        .query('tb_groups', where: 'id=? AND is_deleted=0', whereArgs: [id]);
    if (rows.isEmpty) throw StateError('Folder unavailable');
    final shelf = rows.single['shelf'] as String?;
    if (shelf != null) return shelf;
    final formats = await db.rawQuery(
        "SELECT DISTINCT lower(file_path) LIKE '%.cbz' AS comic FROM tb_books "
        'WHERE group_id=? AND is_deleted=0',
        [id]);
    if (formats.isEmpty) return null;
    return formats.length > 1
        ? 'mixed'
        : formats.single['comic'] == 1
            ? 'comic'
            : 'book';
  }

  static Future<void> checkName(DatabaseExecutor db, String name,
      {int? except, int? parent}) async {
    if (name.trim().isEmpty) throw ArgumentError('Empty folder name');
    final key = SyncKeyBuilder.groupKey(id: 1, name: name);
    final rows = await db.query('tb_groups',
        where: 'id!=0 AND is_deleted=0 AND COALESCE(parent_id, 0)=?',
        whereArgs: [parent ?? 0]);
    for (final row in rows) {
      final id = row['id'] as int;
      if (id != except &&
          SyncKeyBuilder.groupKey(id: id, name: row['name'] as String) == key) {
        throw FolderNameTaken(await owner(db, id));
      }
    }
  }

  static Future<int> create(DatabaseExecutor db, String name, String shelf,
      {int? id}) async {
    if (!FolderOrder.shelves.contains(shelf))
      throw ArgumentError('Unknown shelf');
    await checkName(db, name);
    final now = DateTime.now().toIso8601String();
    return db.insert('tb_groups', {
      if (id != null) 'id': id,
      'name': name.trim(),
      'shelf': shelf,
      'parent_id': 0,
      'is_deleted': 0,
      'create_time': now,
      'update_time': now,
    });
  }

  static Future<void> checkMove(
      DatabaseExecutor db, int id, String shelf) async {
    if (id != 0 && !FolderOrder.accepts(await owner(db, id), shelf)) {
      throw StateError('Folder belongs to another shelf');
    }
  }

  static Future<void> remember(DatabaseExecutor db, int id) async {
    if (id == 0 ||
        (await db.query('tb_groups',
                columns: ['id'],
                where: 'id=? AND is_deleted=0 AND shelf IS NULL',
                whereArgs: [id]))
            .isEmpty) {
      return;
    }
    final shelf = await owner(db, id);
    if (shelf != null) {
      await db.update('tb_groups', {'shelf': shelf},
          where: 'id=? AND shelf IS NULL', whereArgs: [id]);
    }
  }
}
