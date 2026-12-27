import 'dart:convert';
import 'package:anx_reader/models/thought_thread.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'dart:async';

import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/dao/base_dao.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';

/// One atomic edit or removal. Keep the actual rows, including original
/// timestamps, attachment, excerpt metadata and the reply links in type.
class ThoughtChange {
  ThoughtChange._(this._before, this._after, this._replies);

  final Map<String, Object?> _before;
  final Map<String, Object?>? _after;
  final List<Map<String, Object?>> _replies;

  int get postId => _before['id'] as int;
  int get bookId => _before['book_id'] as int;
  int get replyCount => _replies.length;
  bool get removed => _after?['reader_note'] == null;
}

class BookNoteDao extends BaseDao {
  BookNoteDao();

  static const String table = 'tb_notes';

  /// Annotation types for highlight/underline notes (excludes book reviews)
  static const List<String> annotationTypes = [
    'highlight',
    'underline',
    'bookmark'
  ];

  /// Helper to build type filter SQL
  static String get _typeFilter =>
      "type IN ('${annotationTypes.join("', '")}')";

  static String get _visibleFilter =>
      "($_typeFilter OR type GLOB '${BookNote.thoughtPrefix}*')";

  final _changes = StreamController<int>.broadcast();
  Stream<int> changesFor(int? bookId) =>
      _changes.stream.where((id) => bookId == null || id == bookId || id == 0);

  // A metadata merge can update multiple books in one transaction.
  void notifySynced() => _changes.add(0);

  Future<List<ThoughtConflict>> thoughtReviews({int? bookId}) async =>
      ThoughtConflicts.list(await database, bookId: bookId);

  Future<void> resolveThought(ThoughtConflict conflict, String? keep,
      {bool keepAll = false, HlcTimestamp? revision}) async {
    await ThoughtConflicts.resolve(await database, conflict, keep,
        keepAll: keepAll, revision: revision);
    SyncDirtyTracker.instance.markCoreDirty(bookId: conflict.note.bookId);
    _changes.add(conflict.note.bookId);
  }

  Future<BookNote> addThought({
    required int bookId,
    required String cfi,
    required String content,
    required String chapter,
    required String text,
    bool ai = false,
    String? replyTo,
    BookNote? expectedParent,
    NoteReference? reference,
  }) async {
    if (text.trim().isEmpty || content.trim().isEmpty || cfi.isEmpty) {
      throw ArgumentError('Missing thought or source');
    }
    final now = DateTime.now();
    final note = BookNote(
      bookId: bookId,
      content: content,
      chapter: chapter,
      cfi: cfi,
      type:
          '${BookNote.thoughtPrefix}${ai ? "ai" : "user"}:${const Uuid().v4()}'
          '${replyTo == null ? "" : ":$replyTo"}',
      color: '408675',
      readerNote: text.trim(),
      reference: reference,
      createTime: now,
      updateTime: now,
    );
    if (expectedParent == null) {
      note.id = await insert(table, note.toMap());
    } else {
      note.id = await transaction((txn) async {
        if (replyTo == null ||
            replyTo != expectedParent.thoughtId ||
            expectedParent.id == null) throw StateError('Invalid reply');
        await ThoughtConflicts.checkEditable(txn, expectedParent.id!);
        final parent = await txn.query(table,
            columns: ['id'],
            where:
                'id = ? AND book_id = ? AND cfi = ? AND type = ? AND reader_note IS ? AND update_time = ?',
            whereArgs: [
              expectedParent.id,
              bookId,
              cfi,
              expectedParent.type,
              expectedParent.readerNote,
              expectedParent.updateTime.toIso8601String()
            ]);
        if (parent.isEmpty) throw StateError('Reply target changed');
        return txn.insert(table, note.toMap());
      });
      SyncDirtyTracker.instance.markCoreDirty(bookId: bookId);
    }
    _changes.add(bookId);
    return note;
  }

  /// Compare with the version the reader actually saw. A synced edit or
  /// deletion while the sheet is open must not be overwritten by a stale form.
  Future<ThoughtChange> changeThought(BookNote original, String? text,
      {List<BookNote>? removeReplies,
      NoteReference? reference,
      bool clearReference = false}) async {
    if (original.id == null ||
        text != null && (original.isAiThought || text.trim().isEmpty)) {
      throw ArgumentError('Invalid thought');
    }
    final change = await transaction((txn) async {
      await ThoughtConflicts.checkEditable(txn, original.id!);
      final before =
          (await txn.query(table, where: 'id = ?', whereArgs: [original.id]))
              .singleOrNull;
      if (before == null) throw StateError('Thought has changed');
      final removed = <Map<String, Object?>>[];
      if (original.isThought) {
        if (removeReplies != null) {
          final raw = await txn.query(table,
              where: "book_id = ? AND cfi = ? AND type GLOB 'thought:v1:*'",
              whereArgs: [original.bookId, original.cfi]);
          final rows = raw.map(BookNote.fromDb).toList();
          final parent = rows
              .where((n) =>
                  n.id == original.id &&
                  n.type == original.type &&
                  n.readerNote == original.readerNote &&
                  n.referenceJson == original.referenceJson &&
                  n.updateTime == original.updateTime)
              .firstOrNull;
          if (parent == null) throw StateError('Post changed');
          final descendants =
              ThoughtThread(rows).branch(parent).skip(1).toList();
          final expected = {
            for (final n in removeReplies)
              n.id: (n.type, n.readerNote, n.updateTime, n.referenceJson)
          };
          if (expected.length != descendants.length) {
            throw StateError('Replies changed');
          }
          removed.addAll(raw.where((row) => expected.containsKey(row['id'])));
          for (final n in descendants) {
            if (expected[n.id] !=
                (n.type, n.readerNote, n.updateTime, n.referenceJson)) {
              throw StateError('Reply changed');
            }
            await ThoughtConflicts.checkEditable(txn, n.id!);
            await txn.delete(table, where: 'id = ?', whereArgs: [n.id]);
          }
        }
      }
      final where =
          'id = ? AND book_id = ? AND cfi = ? AND type = ? AND reader_note IS ${original.readerNote == null ? "NULL" : "?"} AND excerpt_sources_json IS ${original.excerptSourcesJson == null ? "NULL" : "?"} AND reference_json IS ${original.reference == null ? "NULL" : "?"}';
      final args = [
        original.id,
        original.bookId,
        original.cfi,
        original.type,
        if (original.readerNote != null) original.readerNote,
        if (original.excerptSourcesJson != null) original.excerptSourcesJson,
        if (original.reference != null) original.referenceJson
      ];
      final delete = text == null && original.isThought;
      final count = delete
          ? await txn.delete(table, where: where, whereArgs: args)
          : await txn.update(
              table,
              {
                'reader_note': text?.trim(),
                'excerpt_sources_json': NoteExcerpts.reanchor(
                    original.readerNote,
                    original.excerptSourcesJson,
                    text?.trim()),
                if (reference != null || clearReference || text == null)
                  'reference_json': text == null || clearReference
                      ? null
                      : jsonEncode(reference),
                'update_time': DateTime.now().toIso8601String()
              },
              where: where,
              whereArgs: args);
      if (count != 1) throw StateError('Thought has changed');
      final after = delete
          ? null
          : (await txn.query(table, where: 'id = ?', whereArgs: [original.id]))
              .single;
      return ThoughtChange._(before, after, removed);
    });
    SyncDirtyTracker.instance.markCoreDirty(bookId: original.bookId);
    _changes.add(original.bookId);
    return change;
  }

  /// Undo only the rows changed by this action. Replies that arrived later
  /// are untouched and attach automatically through their original UUID.
  Future<void> undoThought(ThoughtChange change) async {
    await writeTransaction((txn) async {
      final rows = await txn.query(table,
          where: 'book_id = ? AND cfi = ?',
          whereArgs: [change.bookId, change._before['cfi']]);
      final byType = {for (final row in rows) row['type']: row};
      for (final before in [change._before, ...change._replies]) {
        final current = byType[before['type']];
        final expected = before == change._before ? change._after : null;
        if (current != null) {
          await ThoughtConflicts.checkEditable(txn, current['id'] as int);
        }
        if (!mapEquals(current, expected)) {
          throw StateError('Thought has changed');
        }
        final values = {
          ...before,
          'update_time': DateTime.now().toIso8601String()
        };
        if (expected == null) {
          await txn.insert(table, values);
        } else {
          await txn.update(table, values,
              where: 'id = ?', whereArgs: [change.postId]);
        }
      }
    }, changedBookId: change.bookId);
    _changes.add(change.bookId);
  }

  /// Removing an EPUB underline must not discard the old handwritten note.
  Future<void> removeEpubMark(int bookId, int id, String cfi) async {
    await transaction((txn) async {
      const where =
          "id = ? AND book_id = ? AND cfi = ? AND type IN ('highlight','underline')";
      await ThoughtConflicts.checkEditable(txn, id);
      final args = [id, bookId, cfi];
      final rows = await txn.query(table, where: where, whereArgs: args);
      if (rows.isEmpty) throw StateError('The mark has changed');
      if (BookNote.fromDb(rows.single).hasThought) {
        await txn.update(
            table,
            {
              'type': '${BookNote.thoughtPrefix}user:${const Uuid().v4()}',
              'update_time': DateTime.now().toIso8601String(),
            },
            where: where,
            whereArgs: args);
      } else {
        await txn.delete(table, where: where, whereArgs: args);
      }
    });
    SyncDirtyTracker.instance.markCoreDirty(bookId: bookId);
    _changes.add(bookId);
  }

  /// Read and edit the latest annotation in one transaction. A selection can
  /// outlive a sync, so its local row ID alone is not a reliable locator.
  Future<BookNote> editReaderNote({
    required int bookId,
    required String cfi,
    required String? Function(BookNote latest) edit,
    BookNote Function()? create,
  }) async {
    var changed = false;
    final result = await transaction((txn) async {
      final rows = await txn.query(table,
          where: 'book_id = ? AND cfi = ? AND $_typeFilter',
          whereArgs: [bookId, cfi],
          orderBy: 'update_time DESC, id DESC',
          limit: 1);
      final note = rows.isEmpty ? create?.call() : BookNote.fromDb(rows.first);
      if (note == null) throw StateError('Annotation no longer exists');
      if (note.id != null) await ThoughtConflicts.checkEditable(txn, note.id!);
      final prior = note.excerptSourcesJson;
      final text = edit(note);
      if (prior == note.excerptSourcesJson) {
        note.excerptSourcesJson =
            NoteExcerpts.reanchor(note.readerNote, prior, text);
      }
      if (note.id != null &&
          note.readerNote == text &&
          prior == note.excerptSourcesJson) {
        return note;
      }
      note.readerNote = text;
      note.updateTime = DateTime.now();
      if (note.id == null) {
        note.id = await txn.insert(table, note.toMap());
      } else {
        await txn.update(
          table,
          {
            'reader_note': text,
            'excerpt_sources_json': note.excerptSourcesJson,
            'update_time': note.updateTime.toIso8601String()
          },
          where: 'id = ?',
          whereArgs: [note.id],
        );
      }
      changed = true;
      return note;
    });
    if (changed) {
      SyncDirtyTracker.instance.markCoreDirty(bookId: bookId);
      _changes.add(bookId);
    }
    return result;
  }

  Future<int> save(BookNote bookNote) async {
    if (bookNote.id != null) {
      await updateBookNoteById(bookNote);
      return bookNote.id!;
    }

    if (bookNote.isThought) {
      final rows = await queryList(table,
          mapper: BookNote.fromDb,
          where: 'book_id = ? AND type = ?',
          whereArgs: [bookNote.bookId, bookNote.type],
          limit: 1);
      if (rows.isNotEmpty) return rows.first.id!;
      final id = await insert(table, bookNote.toMap());
      _changes.add(bookNote.bookId);
      return id;
    }

    final duplicates =
        await selectBookNoteByCfiAndBookId(bookNote.cfi, bookNote.bookId);
    if (duplicates.isNotEmpty) {
      final existing = duplicates.last;
      bookNote.id = existing.id;
      // Preserve existing handwritten idea and original createTime when
      // re-highlighting or changing color/style on the same CFI range.
      // Explicit clearing of readerNote goes through updateBookNoteById(id != null).
      final incomingReaderNote = bookNote.readerNote;
      if ((incomingReaderNote == null || incomingReaderNote.trim().isEmpty) &&
          existing.readerNote != null &&
          existing.readerNote!.isNotEmpty) {
        bookNote.readerNote = existing.readerNote;
      }
      bookNote.reference ??= existing.reference;
      if (existing.createTime != null) {
        bookNote.createTime = existing.createTime;
      }
      if (bookNote.content.trim().isEmpty && existing.content.isNotEmpty) {
        bookNote.content = existing.content;
      }
      if (bookNote.chapter.trim().isEmpty && existing.chapter.isNotEmpty) {
        bookNote.chapter = existing.chapter;
      }
      await updateBookNoteById(bookNote);
      return bookNote.id!;
    }

    final id = await insert(table, bookNote.toMap());
    _changes.add(bookNote.bookId);
    return id;
  }

  Future<List<BookNote>> selectBookNoteByCfiAndBookId(
      String cfi, int bookId) async {
    return queryList(
      table,
      mapper: BookNote.fromDb,
      where: 'cfi = ? AND book_id = ? AND $_typeFilter',
      whereArgs: [cfi, bookId],
      orderBy: 'update_time ASC',
    );
  }

  Future<int> annotationCount(int bookId) async => (await rawQuerySingle<int>(
      'SELECT COUNT(*) AS n FROM $table WHERE book_id = ? AND $_typeFilter',
      arguments: [bookId],
      mapper: (row) => row['n'] as int))!;

  Future<List<BookNote>> selectBookNotesByBookId(int bookId,
      {bool includeThoughts = false, Set<String>? anchors}) async {
    if (anchors != null && anchors.isEmpty) return [];
    final filter = includeThoughts ? _visibleFilter : _typeFilter;
    final locations = anchors == null
        ? ''
        : ' AND cfi IN (${List.filled(anchors.length, '?').join(',')})';
    return queryList(
      table,
      mapper: BookNote.fromDb,
      where: 'book_id = ? AND $filter$locations',
      whereArgs: [bookId, ...?anchors],
      orderBy: 'update_time DESC',
    );
  }

  Future<void> updateBookNoteById(BookNote bookNote,
      {BookNote? expected}) async {
    await writeTransaction((txn) async {
      await ThoughtConflicts.checkEditable(txn, bookNote.id!);
      const where = 'id = ? AND book_id = ?';
      final args = [bookNote.id, bookNote.bookId];
      final previous =
          (await txn.query(table, where: where, whereArgs: args)).firstOrNull;
      if (previous == null ||
          (expected != null &&
              !mapEquals(
                  BookNote.fromDb(previous).toMap(), expected.toMap()))) {
        throw StateError('Note changed');
      }
      bookNote.excerptSourcesJson = NoteExcerpts.reanchor(
          previous['reader_note'] as String?,
          previous['excerpt_sources_json'] as String?,
          bookNote.readerNote);
      await txn.update(
          table,
          {
            ...bookNote.toMap(),
            'excerpt_sources_json': bookNote.excerptSourcesJson,
          },
          where: where,
          whereArgs: args);
    }, changedBookId: bookNote.bookId);
    _changes.add(bookNote.bookId);
  }

  Future<BookNote> selectBookNoteById(int id) async {
    final note = await querySingle(
      table,
      mapper: BookNote.fromDb,
      where: 'id = ?',
      whereArgs: [id],
    );

    if (note == null) {
      throw StateError('Book note with id $id not found');
    }

    return note;
  }

  Future<List<Map<String, int>>> selectAllBookIdAndNotes() async {
    return rawQueryList(
      'SELECT book_id, COUNT(id) AS number_of_notes FROM $table WHERE $_visibleFilter GROUP BY book_id ORDER BY number_of_notes DESC',
      mapper: (row) => <String, int>{
        'bookId': row['book_id'] as int? ?? 0,
        'numberOfNotes': row['number_of_notes'] as int? ?? 0,
      },
    ).then((rows) => rows.where((element) => element['bookId'] != 0).toList());
  }

  Future<Map<String, int>> selectNumberOfNotesAndBooks() async {
    final result = await rawQuerySingle(
      'SELECT COUNT(id) AS number_of_notes, COUNT(DISTINCT book_id) AS number_of_books FROM $table WHERE $_visibleFilter',
      mapper: (row) => <String, int>{
        'numberOfNotes': row['number_of_notes'] as int? ?? 0,
        'numberOfBooks': row['number_of_books'] as int? ?? 0,
      },
    );

    return result ?? const {'numberOfNotes': 0, 'numberOfBooks': 0};
  }

  Future<Map<String, int>> selectNoteBreakdown() async {
    final result = await rawQuerySingle(
      '''SELECT
        SUM(CASE WHEN type GLOB '${BookNote.thoughtPrefix}*' THEN 1 ELSE 0 END) AS thoughts,
        SUM(CASE WHEN $_typeFilter THEN 1 ELSE 0 END) AS annotations
      FROM $table WHERE $_visibleFilter''',
      mapper: (row) => <String, int>{
        'thoughts': row['thoughts'] as int? ?? 0,
        'annotations': row['annotations'] as int? ?? 0,
      },
    );
    return result ?? const {'thoughts': 0, 'annotations': 0};
  }

  Future<void> deleteSelected(List<BookNote> notes) async {
    if (notes.isEmpty) return;
    await transaction((txn) async {
      final pending = await ThoughtConflicts.pending(txn);
      for (final note in notes) {
        if (note.id == null) continue;
        if (pending.containsKey(note.id)) throw const PendingThoughtReview();
        final count = await txn.delete(table,
            where:
                'id=? AND book_id=? AND type=? AND cfi=? AND excerpt_sources_json IS ${note.excerptSourcesJson == null ? "NULL" : "?"} AND reader_note IS ${note.readerNote == null ? "NULL" : "?"} AND reference_json IS ${note.reference == null ? "NULL" : "?"}',
            whereArgs: [
              note.id,
              note.bookId,
              note.type,
              note.cfi,
              if (note.excerptSourcesJson != null) note.excerptSourcesJson,
              if (note.readerNote != null) note.readerNote,
              if (note.reference != null) note.referenceJson
            ]);
        if (count != 1) throw StateError('Note changed');
      }
    });
    SyncDirtyTracker.instance
        .markCoreDirty(bookIds: notes.map((n) => n.bookId));
    for (final id in notes.map((n) => n.bookId).toSet()) {
      _changes.add(id);
    }
  }

  Future<void> deleteBookNoteById(int id) async {
    final before = await queryList(table,
        mapper: BookNote.fromDb, where: 'id = ?', whereArgs: [id]);
    await deleteSelected(before);
  }

  Future<List<BookNote>> searchBookNotes(String keyword) {
    final query = keyword.trim();
    if (query.isEmpty) {
      return Future.value(const []);
    }
    return searchBookNotesAdvanced(keyword: query, types: annotationTypes);
  }

  Future<List<BookNote>> searchBookNotesAdvanced({
    String? keyword,
    int? bookId,
    DateTime? from,
    DateTime? to,
    int? limit,
    List<String>? types,
    bool includeThoughts = false,
  }) async {
    final where = <String>[];
    final whereArgs = <Object?>[];
    final query = keyword?.trim();

    // Filter by types (defaults to annotation types if not specified)
    final filterTypes = types ?? annotationTypes;
    if (includeThoughts && types == null) {
      where.add(_visibleFilter);
    } else if (filterTypes.isNotEmpty) {
      where.add("type IN ('${filterTypes.join("', '")}')");
    }

    if (query != null && query.isNotEmpty) {
      where.add('(content LIKE ? OR reader_note LIKE ? OR chapter LIKE ?)');
      final pattern = '%$query%';
      whereArgs.addAll([pattern, pattern, pattern]);
    }

    if (bookId != null) {
      where.add('book_id = ?');
      whereArgs.add(bookId);
    }

    if (from != null) {
      where.add('update_time >= ?');
      whereArgs.add(from.toIso8601String());
    }

    if (to != null) {
      where.add('update_time <= ?');
      whereArgs.add(to.toIso8601String());
    }

    return queryList(
      table,
      mapper: BookNote.fromDb,
      where: where.isEmpty ? null : where.join(' AND '),
      whereArgs: whereArgs.isEmpty ? null : whereArgs,
      orderBy: 'update_time DESC',
      limit: limit,
    );
  }

  /// Page and count use the same snapshot. Skip orphaned rows and deleted
  /// books before applying the limit, including on an all-books search.
  Future<({List<BookNote> rows, int total})> searchNotePage({
    required int? bookId,
    required String kind,
    required int offset,
    required int limit,
    String? keyword,
    String? chapter,
    DateTime? from,
    DateTime? to,
  }) async {
    // Cloud posts use me. Existing device posts use user. Neither includes AI.
    const thoughts =
        "(type GLOB 'thought:v1:user:*' OR type GLOB 'thought:v1:me:*')";
    const discussion = "($thoughts OR type GLOB 'thought:v1:ai:*')";
    final where = [
      'book_id IN (SELECT id FROM tb_books WHERE is_deleted=0)',
      switch (kind) {
        'annotations' => _typeFilter,
        'highlights' => "type IN ('highlight','underline')",
        'notes' =>
          "type IN ('highlight','underline') AND trim(reader_note) != ''",
        'thoughts' => thoughts,
        'discussion' => discussion,
        'all' => "($_typeFilter OR $thoughts)",
        _ => throw const FormatException('Unknown note kind.'),
      },
    ];
    final args = <Object?>[];
    if (bookId != null) {
      where.add('book_id = ?');
      args.add(bookId);
    }
    if (keyword != null && keyword.isNotEmpty) {
      where.add(
          '(instr(lower(content),lower(?)) > 0 OR instr(lower(reader_note),lower(?)) > 0 OR instr(lower(chapter),lower(?)) > 0)');
      args.addAll([keyword, keyword, keyword]);
    }
    if (chapter != null && chapter.isNotEmpty) {
      where.add('instr(lower(chapter),lower(?)) > 0');
      args.add(chapter);
    }
    if (from != null) {
      where.add('update_time >= ?');
      args.add(from.toIso8601String());
    }
    if (to != null) {
      where.add('update_time <= ?');
      args.add(to.toIso8601String());
    }
    final filter = where.join(' AND ');
    final db = await database;
    return db.transaction((txn) async {
      final count = await txn.rawQuery(
          'SELECT COUNT(*) AS n FROM $table WHERE $filter', args);
      final rows = await txn.query(table,
          where: filter,
          whereArgs: args,
          orderBy: 'update_time DESC, id DESC',
          limit: limit,
          offset: offset);
      return (
        rows: rows.map(BookNote.fromDb).toList(),
        total: count.single['n'] as int
      );
    });
  }

  Future<BookNote?> selectRandomNote() async {
    return rawQuerySingle(
      'SELECT $table.* FROM $table INNER JOIN tb_books ON tb_books.id = $table.book_id WHERE tb_books.is_deleted = 0 AND $_typeFilter ORDER BY RANDOM() LIMIT 1',
      mapper: BookNote.fromDb,
    );
  }
}

final bookNoteDao = BookNoteDao();
