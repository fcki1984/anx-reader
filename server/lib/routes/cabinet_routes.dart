import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../services/shelf_cabinets.dart';
import 'api_helpers.dart';

class _Changed implements Exception {
  const _Changed();
}

class _Duplicate implements Exception {
  const _Duplicate();
}

/// Web-only organisation of existing book keys, saved in the library backup.
/// A cabinet and its single level of series never change a book's groupKey.
class CabinetRoutes {
  CabinetRoutes(this.db, this.events);

  final CloudDatabase db;
  final CloudEventBus events;
  late final _store = ShelfCabinets(db);
  int get _revision => _store.revision;

  Router get router => Router()
    ..get('/api/cabinets', (Request _) => jsonOk(_snapshot()))
    ..post('/api/cabinets', _update);

  Map<String, dynamic> _snapshot() {
    final cabinets = <String, Map<String, dynamic>>{
      for (final row in db.db
          .select('SELECT id,shelf,name FROM shelf_cabinets ORDER BY rowid'))
        row['id'] as String: {
          ...row,
          'series': <Map<String, dynamic>>[],
          'places': <String, String>{},
        }
    };
    final series = <String, List<String>>{};
    for (final row in db.db
        .select('SELECT id,cabinet_id,name FROM shelf_series ORDER BY rowid')) {
      final order = series[row['id'] as String] = <String>[];
      (cabinets[row['cabinet_id']]!['series'] as List).add({
        'id': row['id'],
        'name': row['name'],
        'order': order,
      });
    }
    // Entries in the trash stay linked. The display intersects these keys
    // with the active bookshelf, including on an undo in another tab.
    for (final row in db.db.select('''
      SELECT cabinet_id,book_key,series_id,sort_order
      FROM shelf_places ORDER BY cabinet_id,series_id,sort_order,book_key
    ''')) {
      final key = row['book_key'] as String;
      (cabinets[row['cabinet_id']]!['places'] as Map)[key] =
          row['series_id'] ?? '';
      if (row['sort_order'] != null) series[row['series_id']]!.add(key);
    }
    return {'revision': _revision, 'cabinets': cabinets.values.toList()};
  }

  Future<Response> _update(Request req) async {
    try {
      final body = await readJsonBody(req, maxBytes: 8 << 20);
      final current = body['revision'];
      if (current is! int || current < 0) throw const FormatException();
      final result = await db.writeTxn(() {
        if (current != _revision) throw const _Changed();
        final created = _apply(body);
        _store.advance();
        return {..._snapshot(), if (created != null) 'created': created};
      });
      events.publishCabinets(current + 1);
      return jsonOk(result);
    } on _Changed {
      return jsonError(409, 'cabinet_changed', '书柜或书目已变动，请核对后重试。');
    } on _Duplicate {
      return jsonError(409, 'cabinet_duplicate', '名称已使用，请换个名字。');
    } on FormatException catch (e) {
      if (e.message == 'Body too large')
        return jsonError(413, 'cabinet_too_large', '请分批整理。');
      return jsonError(400, 'invalid_cabinet', '请检查名称、所属书架和所选书目。');
    }
  }

  static String _text(dynamic value) {
    if (value is! String || value.trim().isEmpty || value.contains('\x00')) {
      throw const FormatException();
    }
    return value;
  }

  String _shelf(String id) {
    final cabinet = db.db.select(
        'SELECT shelf FROM shelf_cabinets WHERE id=?', [id]).firstOrNull;
    if (cabinet == null) throw const _Changed();
    return cabinet['shelf'] as String;
  }

  void _series(String id, String series) {
    if (db.db.select('SELECT 1 FROM shelf_series WHERE cabinet_id=? AND id=?',
        [id, series]).isEmpty) {
      throw const _Changed();
    }
  }

  String? _apply(Map<String, dynamic> body) {
    final action = body['action'];
    if (action == 'place') {
      final changes = body['changes'];
      if (changes is! List || changes.isEmpty) throw const FormatException();
      final seen = <(String, String)>{};
      for (final change in changes) {
        if (change is! Map || !change.containsKey('seriesId'))
          throw const FormatException();
        final id = _text(change['cabinetId']);
        final book = _text(change['bookKey']);
        if (!seen.add((id, book))) throw const FormatException();
      }
      _place(changes);
      return null;
    }
    final newCabinet = action == 'createCabinet';
    final id = newCabinet ? const Uuid().v4() : _text(body['cabinetId']);
    final shelf = newCabinet ? _text(body['shelf']) : _shelf(id);
    if (!FolderOrder.shelves.contains(shelf)) throw const FormatException();
    final isSeries = const {
      'createSeries',
      'renameSeries',
      'removeSeries',
      'orderSeries'
    }.contains(action);
    final folder = !isSeries
        ? null
        : action == 'createSeries'
            ? const Uuid().v4()
            : _text(body['seriesId']);
    if (folder != null && action != 'createSeries') _series(id, folder);
    if (action == 'removeCabinet') {
      db.db.execute('DELETE FROM shelf_cabinets WHERE id=?', [id]);
      return null;
    }
    if (action == 'removeSeries') {
      db.db.execute(
          'UPDATE shelf_places SET series_id=NULL,sort_order=NULL WHERE cabinet_id=? AND series_id=?',
          [id, folder]);
      db.db.execute('DELETE FROM shelf_series WHERE id=?', [folder]);
      return null;
    }
    if (action == 'orderSeries') {
      _order(id, folder!, body['books']);
      return null;
    }
    if (!const {
      'createCabinet',
      'createSeries',
      'renameCabinet',
      'renameSeries'
    }.contains(action)) {
      throw const FormatException();
    }
    final name = _text(body['name']).trim();
    final key = name.toLowerCase();
    if (folder == null && ShelfCabinets.reservedNames.contains(name))
      throw const _Duplicate();
    final table = folder == null ? 'shelf_cabinets' : 'shelf_series';
    final owner = folder == null ? 'shelf' : 'cabinet_id';
    final parent = folder == null ? shelf : id;
    final target = folder ?? id;
    if (db.db.select(
        'SELECT id FROM $table WHERE $owner=? AND name_key=? AND id<>?',
        [parent, key, target]).isNotEmpty) {
      throw const _Duplicate();
    }
    if (!newCabinet && action != 'createSeries') {
      db.db.execute('UPDATE $table SET name=?,name_key=? WHERE id=?',
          [name, key, target]);
      return null;
    }
    db.db.execute(
        'INSERT INTO $table (id,$owner,name,name_key) VALUES (?,?,?,?)',
        [target, parent, name, key]);
    final books = body['books'] ?? const [];
    if (books is! List) throw const FormatException();
    if (books.isNotEmpty) {
      _place([
        for (final book in books)
          {'bookKey': _text(book), 'cabinetId': id, 'seriesId': folder ?? ''}
      ]);
    }
    return target;
  }

  /// null removes membership, an empty string returns to the cabinet root.
  /// Validate the complete change set before any link is changed.
  void _place(List changes) {
    final books = <String, String>{
      for (final row in db.db.select('''
        SELECT book_key,format FROM books WHERE is_deleted=0
        AND book_key IN (SELECT value FROM json_each(?))
      ''', [
        jsonEncode(changes.map((item) => item['bookKey']).toSet().toList())
      ]))
        row['book_key'] as String: FolderOrder.shelfOf(row['format'] as String)
    };
    final owners = <String, String>{};
    final folders = <(String, String)>{};
    for (final item in changes) {
      final id = item['cabinetId'] as String;
      if (books[item['bookKey']] != (owners[id] ??= _shelf(id)))
        throw const _Changed();
      final series = item['seriesId'];
      if (series == null || series == '') continue;
      if (folders.add((id, _text(series)))) _series(id, series);
    }
    final remove = db.db
        .prepare('DELETE FROM shelf_places WHERE cabinet_id=? AND book_key=?');
    final put = db.db.prepare('''
      INSERT INTO shelf_places(cabinet_id,book_key,series_id) VALUES (?,?,?)
      ON CONFLICT(cabinet_id,book_key) DO UPDATE SET series_id=excluded.series_id,sort_order=NULL
      WHERE shelf_places.series_id IS NOT excluded.series_id
    ''');
    try {
      for (final item in changes) {
        final args = [item['cabinetId'], item['bookKey']];
        final series = item['seriesId'];
        if (series == null) {
          remove.execute(args);
        } else {
          put.execute([...args, if (series == '') null else series]);
        }
      }
    } finally {
      remove.dispose();
      put.dispose();
    }
  }

  void _order(String id, String folder, dynamic keys) {
    if (keys is! List ||
        keys.any((k) => k is! String) ||
        keys.toSet().length != keys.length) {
      throw const FormatException();
    }
    if (keys.isEmpty) {
      db.db.execute(
          'UPDATE shelf_places SET sort_order=NULL WHERE cabinet_id=? AND series_id=?',
          [id, folder]);
      return;
    }
    final active = <String>{};
    final reserved = <int>{};
    for (final row in db.db.select('''
      SELECT p.book_key,p.sort_order,b.is_deleted FROM shelf_places p
      JOIN books b ON p.book_key=b.book_key
      WHERE cabinet_id=? AND series_id=?
    ''', [id, folder])) {
      if (row['is_deleted'] == 0) {
        active.add(row['book_key'] as String);
      } else if (row['sort_order'] != null) {
        reserved.add(row['sort_order'] as int);
      }
    }
    if (active.length != keys.length || !active.containsAll(keys)) {
      throw const _Changed();
    }
    final reorder = db.db.prepare(
        'UPDATE shelf_places SET sort_order=? WHERE cabinet_id=? AND book_key=?');
    try {
      // Restore trashed volumes into their original slots even if the
      // remaining volumes were rearranged on another device in the meantime.
      var slot = 0;
      for (final key in keys) {
        while (reserved.contains(slot)) {
          slot++;
        }
        reorder.execute([slot++, id, key]);
      }
    } finally {
      reorder.dispose();
    }
  }
}
