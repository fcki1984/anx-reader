import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'cloud_sync_client.dart';

typedef _Revision = ({
  int total,
  int external,
  int schema,
  int edits,
  int id,
  int visit
});
typedef _Baseline = ({Database db, _Revision revision, String files});

/// Only a warm, already reconciled library may use compact progress.
/// Nothing in this object is the source of a pending edit. On a restart the
/// ordinary snapshot sees all committed SQLite edits, including offline ones.
class CloudProgressSession {
  _Baseline? _baseline;
  bool _ready = false;

  void reconciled() => _ready = true;

  void invalidate() {
    _ready = false;
    _baseline = null;
  }

  // SQLite counts both the changed book and our trigger's single UPDATE.
  // Any other write, rollback, schema change or another connection's commit
  // invalidates this shortcut. These TEMP objects never enter a backup.
  static Future<_Revision> _read(Transaction txn) async {
    final row = (await txn.rawQuery('SELECT total_changes() AS total, '
            'edits, book_id, visit_id FROM temp.anx_cloud_progress'))
        .single;
    Future<int> pragma(String name) async =>
        (await txn.rawQuery('PRAGMA main.$name')).single.values.single as int;
    return (
      total: row['total'] as int,
      edits: row['edits'] as int,
      id: row['book_id'] as int,
      visit: row['visit_id'] as int,
      external: await pragma('data_version'),
      schema: await pragma('schema_version'),
    );
  }

  static Future<_Revision> _reset(Transaction txn) async {
    await txn.execute('DELETE FROM temp.anx_cloud_progress');
    await txn.execute('INSERT INTO temp.anx_cloud_progress VALUES (0, 0, 0)');
    return _read(txn);
  }

  // New originals, missing covers, local fonts and reading backgrounds also
  // matter even if a file manager made the change outside the book database.
  static Future<String> _files(String root) async {
    final marks = <String>[];
    for (final name in ['file', 'cover', 'font', 'bgimg']) {
      final dir = Directory(p.join(root, name));
      if (await FileSystemEntity.type(dir.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw FileSystemException('Linked reading directory', dir.path);
      }
      final stat = await dir.stat();
      marks.add('$name/${stat.type}/${stat.modified.microsecondsSinceEpoch}');
      if ((name == 'font' || name == 'bgimg') &&
          stat.type == FileSystemEntityType.directory) {
        await for (final file in dir.list(followLinks: false)) {
          if (file is! File) continue;
          final info = await file.stat();
          marks.add(
              '${file.path}/${info.size}/${info.modified.microsecondsSinceEpoch}');
        }
      }
    }
    return jsonEncode(marks..sort());
  }

  /// Arm before taking the snapshot. A concurrent edit cannot become part
  /// of this baseline merely because a slow HTTP response arrived later.
  Future<void> prepare(Database db, String root) async {
    invalidate();
    try {
      final revision = await db.transaction((txn) async {
        await txn.execute('CREATE TEMP TABLE IF NOT EXISTS anx_cloud_progress '
            '(edits INTEGER NOT NULL, book_id INTEGER NOT NULL, visit_id INTEGER NOT NULL)');
        await txn
            .execute('''CREATE TEMP TRIGGER IF NOT EXISTS anx_track_progress
            AFTER UPDATE OF reading_percentage, last_read_position, update_time, last_read_at ON main.tb_books
            WHEN OLD.id = NEW.id AND OLD.is_deleted = 0 AND NEW.is_deleted = 0
              AND OLD.file_md5 IS NEW.file_md5 AND OLD.file_path IS NEW.file_path
              AND OLD.title IS NEW.title AND OLD.author IS NEW.author
              AND OLD.description IS NEW.description AND OLD.rating IS NEW.rating
              AND OLD.cover_path IS NEW.cover_path AND OLD.group_id IS NEW.group_id
              AND OLD.create_time IS NEW.create_time AND OLD.deleted_at_ms IS NEW.deleted_at_ms
            BEGIN
              UPDATE anx_cloud_progress SET edits=edits+1,
                book_id=CASE
                  WHEN OLD.last_read_position IS NEW.last_read_position
                    AND OLD.reading_percentage IS NEW.reading_percentage THEN book_id
                  WHEN book_id=0 OR book_id=NEW.id THEN NEW.id ELSE -1 END,
                visit_id=CASE
                  WHEN OLD.last_read_at IS NEW.last_read_at
                    OR OLD.last_read_position IS NOT NEW.last_read_position
                    OR OLD.reading_percentage IS NOT NEW.reading_percentage THEN visit_id
                  WHEN visit_id=0 OR visit_id=NEW.id THEN NEW.id ELSE -1 END;
            END''');
        return _reset(txn);
      });
      _baseline = (db: db, revision: revision, files: await _files(root));
    } on DatabaseException {
      // A platform with no connection-local SQLite objects uses full sync.
    } on FileSystemException {
      // The file pass will report any errors through the usual module.
    }
  }

  Future<
      ({
        int seq,
        bool pushed,
        bool localDbChanged,
        List<ProgressJumpNotice> notices,
        List<SyncBookChange> changes,
      })?> exchange({
    required Database db,
    required String root,
    required SyncMetaStore meta,
    required CloudSyncClient client,
    required int since,
    required HlcClock clock,
  }) async {
    final before = _baseline;
    if (!_ready || before == null || !identical(before.db, db) || since <= 0) {
      return null;
    }
    final dirtyRevision = SyncDirtyTracker.instance.localRevision;
    final _Revision revision;
    try {
      if (before.files != await _files(root)) return null;
      revision = await db.transaction(_read);
    } on DatabaseException {
      return null;
    } on FileSystemException {
      return null;
    }
    if (revision.id < 0 ||
        revision.visit < 0 ||
        revision.id == 0 &&
            revision.visit == 0 &&
            SyncDirtyTracker.instance.isCoreDirty ||
        revision.external != before.revision.external ||
        revision.schema != before.revision.schema ||
        revision.total != before.revision.total + 2 * revision.edits) {
      return null;
    }

    Future<SyncBookRecord?> local(String key) async {
      if (!key.startsWith('md5:')) return null;
      final rows = await db.query('tb_books',
          columns: [
            'id',
            'last_read_position',
            'reading_percentage',
            'last_read_at',
            'update_time'
          ],
          where: 'file_md5=? AND is_deleted=0',
          whereArgs: [key.substring(4)]);
      if (rows.length != 1) return null;
      final old = await meta.bookBaseline(key);
      if (old == null || old.isDeleted) return null;
      final row = rows.single;
      return old.copyWith(
        lastReadAtIso: row['last_read_at'] as String?,
        lastReadPosition: row['last_read_position'] as String? ?? '',
        readingPercentage: (row['reading_percentage'] as num?)?.toDouble() ?? 0,
        progressUpdateTimeIso: row['update_time'] as String?,
      );
    }

    SyncBookRecord? update;
    if (revision.id > 0) {
      final rows = await db.query('tb_books',
          columns: ['file_md5'], where: 'id=?', whereArgs: [revision.id]);
      if (rows.length != 1 || rows.single['file_md5'] == null) return null;
      update = await local('md5:${rows.single['file_md5']}');
      if (update == null ||
          DateTime.tryParse(update.progressUpdateTimeIso) == null) {
        return null;
      }
    }
    // A passive open and a page turn in another book can share one request.
    // Send no locator for the visit, even if it races another device's turn.
    SyncBookRecord? visit;
    if (revision.visit > 0 && revision.visit != revision.id) {
      final rows = await db.query('tb_books',
          columns: ['file_md5'], where: 'id=?', whereArgs: [revision.visit]);
      if (rows.length != 1 || rows.single['file_md5'] == null) return null;
      visit = await local('md5:${rows.single['file_md5']}');
      if (visit?.lastReadAtIso == null) return null;
    }
    final reply = await client.exchangeProgress(
      since: since,
      update: update,
      base: update?.progressHlc,
      visit: visit,
    );
    if (reply == null) return null;

    final books = <SyncBookRecord>[];
    final moved = <SyncBookRecord>[];
    final confirmedTimes = <SyncBookRecord>[];
    final notices = <ProgressJumpNotice>[];
    final changes = <SyncBookChange>[];
    for (final incoming in reply.progress) {
      final here =
          update?.bookKey == incoming.key ? update : await local(incoming.key);
      if (here == null || incoming.clock < here.progressHlc) return null;
      final book = here.copyWith(
          lastReadAtIso: incoming.lastReadAtIso,
          lastReadPosition: incoming.position,
          readingPercentage: incoming.percentage,
          progressUpdateTimeIso: incoming.updated,
          progressHlc: incoming.clock);
      books.add(book);
      clock.observe(incoming.clock);
      if (here.progressEquals(book)) {
        if (here.lastReadAtIso != book.lastReadAtIso ||
            (update?.bookKey == incoming.key &&
                here.progressUpdateTimeIso != incoming.updated)) {
          confirmedTimes.add(book);
        }
        continue;
      }
      moved.add(book);
      if (here.lastReadPosition.isNotEmpty &&
          incoming.position.isNotEmpty &&
          here.lastReadPosition != incoming.position &&
          incoming.clock.nodeId != client.deviceId) {
        notices.add(ProgressJumpNotice(
          bookKey: incoming.key,
          bookTitle: here.title,
          previousPosition: here.lastReadPosition,
          previousPercentage: here.readingPercentage,
          syncedPosition: incoming.position,
          syncedPercentage: incoming.percentage,
          sourceDeviceName: incoming.clock.nodeId,
          recordedAtIso: DateTime.now().toIso8601String(),
        ));
      }
      changes.add(SyncBookChange(
          digest: SyncBookChange.digestOf(incoming.key),
          from: here.readingPercentage,
          to: incoming.percentage,
          progressSource: incoming.clock.nodeId));
    }

    final after = await db.transaction((txn) async {
      final current = await _read(txn);
      if (current != revision) {
        // Only our own acknowledged page and further turns in the same
        // book can share this shortcut. Store the receipt below, without
        // overwriting the newer page or clearing its SQLite edit counter.
        // The next exchange then sends the live position against this clock.
        if (update != null &&
            books.length == 1 &&
            moved.isEmpty &&
            books.single.progressHlc.nodeId == client.deviceId &&
            current.id == revision.id &&
            current.visit == revision.visit &&
            current.edits > revision.edits &&
            current.external == revision.external &&
            current.schema == revision.schema &&
            current.total == before.revision.total + 2 * current.edits &&
            SyncDirtyTracker.instance.localRevision > dirtyRevision) {
          return before.revision;
        }
        invalidate();
        throw const LibraryChangedDuringSync();
      }
      for (final book in confirmedTimes) {
        final n = await txn.update(
            'tb_books',
            {
              'last_read_at': book.lastReadAtIso,
              if (update?.bookKey == book.bookKey)
                'update_time': book.progressUpdateTimeIso,
            },
            where: 'file_md5=? AND is_deleted=0',
            whereArgs: [book.bookKey.substring(4)]);
        if (n != 1) throw const LibraryChangedDuringSync();
      }
      for (final book in moved) {
        final n = await txn.update(
            'tb_books',
            {
              'last_read_position': book.lastReadPosition,
              'reading_percentage': book.readingPercentage,
              'update_time': book.progressUpdateTimeIso,
              'last_read_at': book.lastReadAtIso,
            },
            where: 'file_md5=? AND is_deleted=0',
            whereArgs: [book.bookKey.substring(4)]);
        if (n != 1) throw const LibraryChangedDuringSync();
      }
      return _reset(txn);
    });
    if (books.isNotEmpty) {
      _ready = false;
      await meta.commitProgress(books, notices, reply.seq, clock);
    }
    _baseline = (db: db, revision: after, files: before.files);
    return (
      seq: reply.seq,
      pushed: reply.pushed,
      localDbChanged: moved.isNotEmpty || confirmedTimes.isNotEmpty,
      notices: notices,
      changes: changes
    );
  }
}
