import 'dart:convert';

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:sqflite/sqflite.dart';
import 'package:uuid/uuid.dart';

class ThoughtConflict {
  const ThoughtConflict(this.note, this.title, this.versions);
  final BookNote note;
  final String title;
  final ThoughtVersions versions;
}

class ThoughtChangedDuringSync implements Exception {
  const ThoughtChangedDuringSync();
}

class PendingThoughtReview implements Exception {
  const PendingThoughtReview();
}

/// Local projection of the outstanding versions in a Sync v2 snapshot. Create
/// it only on a real conflict. Old libraries and normal notes stay unchanged.
abstract final class ThoughtConflicts {
  static const table = 'tb_thought_conflicts';

  static Future<bool> exists(DatabaseExecutor db) async => (await db.rawQuery(
          "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", [table]))
      .isNotEmpty;

  static Future<List<ThoughtConflict>> list(DatabaseExecutor db,
      {int? bookId}) async {
    if (!await exists(db)) return [];
    final rows = await db.rawQuery('''
      SELECT n.*, b.title AS book_title, c.versions AS versions
      FROM $table c JOIN tb_notes n ON c.note_id=n.id AND c.type=n.type AND c.book_id=n.book_id
      JOIN tb_books b ON b.id=n.book_id
      WHERE b.is_deleted=0 ${bookId == null ? '' : 'AND b.id=?'}
      ORDER BY b.title,n.update_time DESC''', [if (bookId != null) bookId]);
    return [
      for (final row in rows)
        ThoughtConflict(
            BookNote.fromDb(row),
            row['book_title'] as String? ?? '',
            ThoughtVersions.fromJson(jsonDecode(row['versions'] as String)))
    ];
  }

  static Future<Map<int, String>> pending(DatabaseExecutor db) async {
    if (!await exists(db)) return {};
    return {
      for (final row in await db.query(table))
        row['note_id'] as int: row['versions'] as String
    };
  }

  static Future<void> put(DatabaseExecutor db, int id, int bookId, String type,
      String versions) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS $table(
      note_id INTEGER PRIMARY KEY, book_id INTEGER NOT NULL, type TEXT NOT NULL, versions TEXT NOT NULL)''');
    await db.execute('''CREATE TRIGGER IF NOT EXISTS drop_thought_versions
      AFTER DELETE ON tb_notes BEGIN
      DELETE FROM $table WHERE note_id=OLD.id;
      END''');
    await db.insert(table,
        {'note_id': id, 'book_id': bookId, 'type': type, 'versions': versions},
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  static Future<void> checkEditable(DatabaseExecutor db, int id) async {
    if (await exists(db) &&
        (await db.query(table,
                columns: ['note_id'], where: 'note_id=?', whereArgs: [id]))
            .isNotEmpty) {
      throw const PendingThoughtReview();
    }
  }

  /// A later sync may have replaced these versions while the dialog was open.
  /// Compare and consume the exact set and the displayed note atomically.
  static Future<void> resolve(
      Database db, ThoughtConflict conflict, String? keep,
      {bool keepAll = false, HlcTimestamp? revision}) async {
    final note = conflict.note;
    final versions = conflict.versions;
    final matches = versions.ordered.where((s) => versions.heads[s] == keep);
    final selected = revision ?? matches.firstOrNull;
    if (!versions.pending ||
        selected == null ||
        !matches.contains(selected) ||
        (revision == null &&
            matches.map(versions.identity).toSet().length != 1) ||
        (keepAll && keep == null)) {
      throw ArgumentError('Invalid version');
    }
    await db.transaction((txn) async {
      final removed = await txn.delete(table,
          where: 'note_id=? AND book_id=? AND type=? AND versions=?',
          whereArgs: [note.id, note.bookId, note.type, versions.conflict]);
      if (removed != 1) throw StateError('Versions changed');
      final where =
          'id=? AND type=? AND cfi=? AND book_id=? AND reader_note IS ${note.readerNote == null ? "NULL" : "?"} AND excerpt_sources_json IS ${note.excerptSourcesJson == null ? "NULL" : "?"}';
      final args = [
        note.id,
        note.type,
        note.cfi,
        note.bookId,
        if (note.readerNote != null) note.readerNote,
        if (note.excerptSourcesJson != null) note.excerptSourcesJson
      ];
      final now = DateTime.now().toIso8601String();
      final changed = keep == null
          ? await txn.delete('tb_notes', where: where, whereArgs: args)
          : await txn.update(
              'tb_notes',
              {
                'reader_note': keep,
                'excerpt_sources_json': versions.sources[selected],
                'update_time': now
              },
              where: where,
              whereArgs: args);
      if (changed != 1) throw StateError('Thought changed');
      if (!keepAll) return;
      final added = {versions.identity(selected)};
      for (final stamp in versions.ordered) {
        final text = versions.heads[stamp];
        if (text == null || !added.add(versions.identity(stamp))) continue;
        // The same choice on two disconnected devices produces one copy.
        final id = const Uuid().v5(Namespace.url.value,
            'anx-reader/${note.thoughtId ?? note.cfi}/${stamp.encode()}');
        final type = note.isThought
            ? (note.type.split(':')..[3] = id).join(':')
            : '${BookNote.thoughtPrefix}user:$id';
        await txn.insert('tb_notes', {
          ...note.toMap(),
          'id': null,
          'type': type,
          'reader_note': text,
          'excerpt_sources_json': versions.sources[stamp],
          'update_time': now
        });
      }
    });
  }
}
