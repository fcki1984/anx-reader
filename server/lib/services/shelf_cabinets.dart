import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';

import '../db/cloud_database.dart';
import '../import/book_importer.dart';

/// All membership changes and their revision are committed in one transaction
/// with the calling operation (catalogue edit, import receipt or trash action).
class ShelfCabinets {
  ShelfCabinets(this.db);

  final CloudDatabase db;
  static const reservedNames = {'全部', '未分柜'};
  static const _versionKey = 'shelf_cabinets_revision';
  int get revision => int.tryParse(db.getMeta(_versionKey)) ?? 0;

  int advance() {
    final next = revision + 1;
    db.setMeta(_versionKey, '$next');
    return next;
  }

  /// Cabinet and series IDs are never reused, even for an identical name.
  /// A pending upload follows renames but cannot land in a replacement folder.
  String? destination(String path, String format) {
    final parts = path.split('/');
    if (parts.length > 2 || parts.any((s) => s.isEmpty)) return null;
    final row = db.db.select('''
      SELECT c.name AS cabinet, s.name AS series
      FROM shelf_cabinets c LEFT JOIN shelf_series s
        ON s.cabinet_id=c.id AND s.id=?
      WHERE c.id=? AND c.shelf=?
    ''', [
      parts.length == 2 ? parts.last : null,
      parts.first,
      FolderOrder.shelfOf(format)
    ]).firstOrNull;
    if (row == null || parts.length == 2 && row['series'] == null) return null;
    return [row['cabinet'], if (parts.length == 2) row['series']].join(' / ');
  }

  int? removeExpired(Iterable<String> keys) {
    db.db.execute('''
      DELETE FROM shelf_places WHERE book_key IN (SELECT value FROM json_each(?))
    ''', [jsonEncode(keys.toList())]);
    return db.db.updatedRows == 0 ? null : advance();
  }

  int? importBook(CloudBookRow? previous, CloudBookRow book, String? path) {
    final key = book.record.bookKey;
    // A reimport after the recovery window is an explicit new placement.
    final removed =
        previous?.record.isDeleted == true ? removeExpired([key]) : null;
    if (path == null) return removed;
    if (destination(path, book.format) == null)
      throw const ImportTargetChanged.folder();
    final parts = path.split('/');
    db.db.execute(
        'INSERT INTO shelf_places (cabinet_id,book_key,series_id) VALUES (?,?,?)',
        [parts.first, key, parts.length == 2 ? parts.last : null]);
    return removed ?? advance();
  }
}
