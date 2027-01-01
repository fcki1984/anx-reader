import '../services/conversation_codec.dart';
import '../services/tool_receipts.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../events/event_bus.dart';
import '../storage/blob_store.dart';
import 'schema.dart';

class InvalidReadingRecord implements Exception {
  const InvalidReadingRecord();
}

class CloudBookRow {
  const CloudBookRow({
    required this.record,
    required this.format,
    this.fileSha256,
    this.coverSha256,
    this.fileSizeBytes,
    required this.serverSeq,
    this.totalReadingSeconds = 0,
    this.noteCount = 0,
    this.conflictNoteCount = 0,
    this.tagKeys = const [],
  });

  final SyncBookRecord record;
  final String format;
  final String? fileSha256;
  final String? coverSha256;
  final int? fileSizeBytes;
  final int serverSeq;
  final int totalReadingSeconds;
  final int noteCount;
  final int conflictNoteCount;
  final List<String> tagKeys;

  Map<String, dynamic> toApiJson() => {
        ...record.toJson(),
        'format': format,
        'fileSha256': fileSha256,
        'coverSha256': coverSha256,
        'fileSizeBytes': fileSizeBytes,
        'serverSeq': serverSeq,
        'totalReadingSeconds': totalReadingSeconds,
        'noteCount': noteCount,
        'conflictNoteCount': conflictNoteCount,
        'tagKeys': tagKeys,
        'hasFile': fileSha256 != null && fileSha256!.isNotEmpty,
        'hasCover': coverSha256 != null && coverSha256!.isNotEmpty,
      };
}

class CloudNoteRow {
  const CloudNoteRow({
    required this.record,
    required this.serverSeq,
    this.aiReplyJson,
  });

  final SyncNoteRecord record;
  final int serverSeq;
  final String? aiReplyJson;

  // This is Web presentation metadata, never part of the note body, sync
  // record, search index, reader edits or model history.
  Map<String, dynamic> _replyDetails() {
    if (!record.isAiThought || record.isDeleted || aiReplyJson == null) {
      return const {};
    }
    try {
      final data = jsonDecode(aiReplyJson!);
      if (data is! Map) return const {};
      final steps = messageToolReceipts(
          const {'type': 'ai'}, data['toolSteps'], allowLegacy: false);
      return {
        if (steps.isNotEmpty) 'toolSteps': steps,
        if (data['memoryCount'] is int) 'memoryCount': data['memoryCount'],
        if (const {'stopped', 'interrupted'}.contains(data['interruption']))
          'interruption': data['interruption']
        else if (isLegacyToolFailure(record.readerNote, steps))
          'interruption': 'interrupted',
      };
    } on FormatException {
      return const {};
    }
  }

  Map<String, dynamic> toApiJson() {
    final versions = record.versions;
    final hasConflict = versions?.pending == true;
    return {
      ...record.toJson(),
      'serverSeq': serverSeq,
      'isThought': record.isThought,
      'isAiThought': record.isAiThought,
      ..._replyDetails(),
      'thoughtId': record.thoughtId,
      'replyTo': record.replyTo,
      'hasConflict': hasConflict,
      if (hasConflict)
        'conflictHeads': [
          for (final stamp in versions!.ordered)
            {
              'hlc': stamp.encode(),
              'nodeId': stamp.nodeId,
              'wallTimeMs': stamp.wallTimeMs,
              'text': versions.heads[stamp],
            }
        ],
    };
  }
}

class SyncPushOutcome {
  const SyncPushOutcome({
    required this.prevSeq,
    required this.appliedSeq,
    required this.libraryId,
    required this.changedBooks,
    required this.changedNotes,
    required this.changedOthers,
    required this.mergedBooks,
    required this.mergedNotes,
    this.retainedGroups = const [],
    required this.events,
  });

  final int prevSeq;
  final int appliedSeq;
  final String libraryId;
  final int changedBooks;
  final int changedNotes;
  final int changedOthers;
  final List<SyncBookRecord> mergedBooks;
  final List<SyncNoteRecord> mergedNotes;
  final List<SyncGroupRecord> retainedGroups;
  final List<Map<String, dynamic>> events;

  Map<String, dynamic> toJson() => {
        'prevSeq': prevSeq,
        'appliedSeq': appliedSeq,
        'libraryId': libraryId,
        'changedBooks': changedBooks,
        'changedNotes': changedNotes,
        'changedOthers': changedOthers,
        if (mergedBooks.isNotEmpty)
          'mergedBooks': mergedBooks.map((b) => b.toJson()).toList(),
        if (mergedNotes.isNotEmpty)
          'mergedNotes': mergedNotes.map((n) => n.toJson()).toList(),
        if (retainedGroups.isNotEmpty)
          'retainedGroups': retainedGroups.map((g) => g.toJson()).toList(),
      };
}

/// Thread-safe (single-process serialized write) SQLite WAL hub for Anx Cloud.
class CloudDatabase {
  CloudDatabase._(this.dbPath, this.db)
      : _serverClock = HlcClock(nodeId: 'cloud_server') {
    _bootstrap();
  }

  factory CloudDatabase.open(String dataDir) {
    final dbDir = Directory(p.join(dataDir, 'db'));
    dbDir.createSync(recursive: true);
    final dbPath = p.join(dbDir.path, 'anx_cloud.db');
    final db = sqlite3.open(dbPath);
    return CloudDatabase._(dbPath, db);
  }

  final String dbPath;
  final Database db;
  final HlcClock _serverClock;
  Future<void> _writeTail = Future<void>.value();
  static const _uuid = Uuid();

  void _bootstrap() {
    db.execute('PRAGMA journal_mode=WAL;');
    db.execute('PRAGMA foreign_keys=ON;');
    db.execute('PRAGMA busy_timeout=5000;');
    db.execute('PRAGMA synchronous=NORMAL;');

    for (final sql in cloudSchemaStatements) {
      db.execute(sql);
    }
    if (!db.select('PRAGMA table_info(notes)').any((c) => c['name'] == 'ai_reply_json')) {
      db.execute('ALTER TABLE notes ADD COLUMN ai_reply_json TEXT');
    }
    if (!db.select('PRAGMA table_info(web_import_results)').any((c) => c['name'] == 'error_code')) {
      db.execute('ALTER TABLE web_import_results ADD COLUMN error_code TEXT');
    }
    final ocrColumns = db.select('PRAGMA table_info(pdf_ocr_work)');
    if (!ocrColumns.any((c) => c['name'] == 'text_revision')) {
      db.execute("ALTER TABLE pdf_ocr_work ADD COLUMN text_revision TEXT NOT NULL DEFAULT ''");
    }
    if (!db.select('PRAGMA table_info(books)').any((c) => c['name'] == 'last_read_at_iso')) {
      db.execute('ALTER TABLE books ADD COLUMN last_read_at_iso TEXT');
    }

    db.execute(
      'INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?)',
      ['schema_version', '$cloudSchemaVersion'],
    );
    db.execute(
      'INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?)',
      ['library_id', _uuid.v4()],
    );
    db.execute(
      'INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?)',
      ['generation', _uuid.v4()],
    );
    db.execute(
      'INSERT OR IGNORE INTO server_meta(key, value) VALUES (?, ?)',
      ['latest_seq', '0'],
    );

    if (getMeta('fts_sources_version') != ftsSourcesVersion) {
      db.execute('DROP VIEW IF EXISTS fts_current');
    }
    db.execute(ftsCurrentView);

    // A snapshot can be restored multiple times to the same URL. Mint an
    // incarnation at first open, not only when the snapshot was created.
    if (getMeta('pending_restore') == '1') {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute("UPDATE server_meta SET value=? WHERE key='generation'",
            [_uuid.v4()]);
        db.execute("DELETE FROM server_meta WHERE key='pending_restore'");
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    }

    final groupColumns = db.select('PRAGMA table_info(groups)');
    for (final name in ['shelf', 'shelf_orders']) {
      if (!groupColumns.any((c) => c['name'] == name)) {
        db.execute('ALTER TABLE groups ADD COLUMN $name TEXT');
      }
    }
    // A legacy empty folder has no reliable owner. Do not assign by the
    // current screen, a search result or a book in the trash.
    db.execute('''UPDATE groups SET shelf = (
      SELECT CASE WHEN MIN(lower(format)='cbz')=1 THEN 'comic'
                  WHEN MAX(lower(format)='cbz')=0 THEN 'book'
                  WHEN COUNT(*)>0 THEN 'mixed' END
      FROM books WHERE group_key=groups.group_key AND is_deleted=0
    ) WHERE shelf IS NULL AND group_key!='group:root' AND is_deleted=0''');

    // Ensure root group exists (matching tb_groups id=0).
    final nowIso = DateTime.now().toUtc().toIso8601String();
    db.execute(
      '''
      INSERT OR IGNORE INTO groups
        (group_key, name, parent_key, manual_order, create_time_iso, update_time_iso, is_deleted, hlc, server_seq)
      VALUES ('group:root', 'Root', NULL, NULL, ?, ?, 0, ?, 0)
      ''',
      [nowIso, nowIso, HlcTimestamp.zero.encode()],
    );

    // Ensure the two primary default themes exist if themes table is empty.
    final themeCount =
        (db.select('SELECT COUNT(*) AS c FROM themes').first['c'] as int?) ?? 0;
    if (themeCount == 0) {
      for (final pair in const [
        ('fffbfbf3', 'ff343434'),
        ('ff040404', 'fffeffeb'),
      ]) {
        final key = SyncKeyBuilder.themeKey(
          backgroundColor: pair.$1,
          textColor: pair.$2,
          backgroundImagePath: '',
        );
        db.execute(
          '''
          INSERT OR IGNORE INTO themes
            (theme_key, background_color, text_color, background_image_path, is_deleted, hlc, server_seq)
          VALUES (?, ?, ?, '', 0, ?, 0)
          ''',
          [key, pair.$1, pair.$2, HlcTimestamp.zero.encode()],
        );
      }
    }
  }

  /// Runs a write callback inside an exclusive serialized SQLite transaction.
  Future<T> writeTxn<T>(T Function() action) {
    final completer = Completer<T>();
    _writeTail = _writeTail.then((_) async {
      var started = false;
      try {
        db.execute('BEGIN IMMEDIATE;');
        started = true;
        final result = action();
        db.execute('COMMIT;');
        completer.complete(result);
      } catch (e, st) {
        try {
          if (started) db.execute('ROLLBACK;');
        } catch (_) {}
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  HlcTimestamp nextServerHlc({String? nodeId, HlcTimestamp? observe}) {
    if (observe != null && !observe.isZero) {
      _serverClock.observe(observe);
    }
    final tick = _serverClock.tick();
    if (nodeId != null && nodeId.isNotEmpty) {
      return HlcTimestamp(
        wallTimeMs: tick.wallTimeMs,
        counter: tick.counter,
        nodeId: nodeId,
      );
    }
    return tick;
  }

  String getMeta(String key) {
    final rows =
        db.select('SELECT value FROM server_meta WHERE key = ?', [key]);
    return rows.isEmpty ? '' : rows.first['value'] as String;
  }

  void setMeta(String key, String value) {
    db.execute(
      'INSERT OR REPLACE INTO server_meta(key, value) VALUES (?, ?)',
      [key, value],
    );
  }

  String get libraryId => getMeta('library_id');

  String get generation => getMeta('generation');

  int get latestSeq => int.tryParse(getMeta('latest_seq')) ?? 0;

  // Browser preferences and drafts have their own revision. Typing in a
  // draft must not append a library change or invalidate reading progress.
  int get webRevision => int.tryParse(getMeta('web_revision')) ?? 0;

  void forgetWebSessionInTxn(String sessionId) {
    db.execute('DELETE FROM ai_turns WHERE session_id=?', [sessionId]);
    db.execute('DELETE FROM web_sent_drafts WHERE session_id=?', [sessionId]);
    db.execute('DELETE FROM web_state WHERE session_id=?', [sessionId]);
    if (db.updatedRows == 0) return;
    final next = webRevision + 1;
    setMeta('web_revision', '$next');
    setMeta('web_last_delete', '$next');
  }


  int _recordChange({
    required String entityType,
    required String entityKey,
    required String sourceDevice,
    Map<String, dynamic>? summary,
  }) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    db.execute(
      '''
      INSERT INTO change_log(entity_type, entity_key, source_device, summary_json, created_at_ms)
      VALUES (?, ?, ?, ?, ?)
      ''',
      [
        entityType,
        entityKey,
        sourceDevice,
        summary == null ? null : jsonEncode(summary),
        nowMs,
      ],
    );
    final seq = db.lastInsertRowId;
    setMeta('latest_seq', '$seq');
    return seq;
  }

  // ---- Blobs ----

  void registerBlob(StoredBlob blob) {
    db.execute(
      '''
      INSERT OR IGNORE INTO blobs
        (sha256, md5, kind, ext, size_bytes, mime_type, rel_path, created_at_ms)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        blob.sha256,
        blob.md5,
        blob.kind,
        blob.ext,
        blob.sizeBytes,
        blob.mimeType,
        blob.relPath,
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  Map<String, Object?>? getBlobBySha256(String sha256) {
    final rows = db.select('SELECT * FROM blobs WHERE sha256 = ?', [sha256]);
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  Map<String, Object?>? getBlobByMd5(String md5, {String? kind}) {
    final rows = kind == null
        ? db.select('SELECT * FROM blobs WHERE md5 = ? LIMIT 1', [md5])
        : db.select(
            'SELECT * FROM blobs WHERE md5 = ? AND kind = ? LIMIT 1',
            [md5, kind],
          );
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first);
  }

  // ---- Books ----

  static String inferFormat(String filePath) {
    final lower = filePath.toLowerCase();
    if (lower.endsWith('.pdf')) return 'pdf';
    if (lower.endsWith('.cbz') || lower.endsWith('.cbr')) return 'cbz';
    if (lower.endsWith('.mobi') || lower.endsWith('.azw3')) return 'mobi';
    if (lower.endsWith('.fb2') || lower.endsWith('.fb2.zip')) return 'fb2';
    if (lower.endsWith('.txt')) return 'txt';
    if (lower.endsWith('.md')) return 'md';
    if (lower.endsWith('.markdown')) return 'markdown';
    return 'epub';
  }

  SyncBookRecord _bookFromRow(Row r) => SyncBookRecord(
        bookKey: r['book_key'] as String,
        fileMd5: r['file_md5'] as String?,
        title: r['title'] as String,
        author: r['author'] as String,
        description: r['description'] as String?,
        coverPath: r['cover_path'] as String,
        filePath: r['file_path'] as String,
        rating: (r['rating'] as num).toDouble(),
        groupKey: r['group_key'] as String,
        createTimeIso: r['create_time_iso'] as String,
        metaHlc: HlcTimestamp.parse(r['meta_hlc'] as String),
        lastReadPosition: r['last_read_position'] as String,
        readingPercentage: (r['reading_percentage'] as num).toDouble(),
        lastReadAtIso: r['last_read_at_iso'] as String?,
        progressUpdateTimeIso: r['progress_update_time_iso'] as String,
        progressHlc: HlcTimestamp.parse(r['progress_hlc'] as String),
        isDeleted: (r['is_deleted'] as int) != 0,
        deleteHlc: HlcTimestamp.parse(r['delete_hlc'] as String),
        explicitDelete: (r['explicit_delete'] as int) != 0,
        deletedAtMs: r['deleted_at_ms'] as int?,
      );

  CloudBookRow? getBook(String bookKey) {
    final rows = db.select(
      '''
      SELECT bk.*, b.size_bytes AS file_size_bytes
      FROM books bk
      LEFT JOIN blobs b ON b.sha256 = bk.file_sha256
      WHERE bk.book_key = ?
      ''',
      [bookKey],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    final totals = bookReadingTotals({bookKey});
    final noteStats = _noteStatsByBook(bookKeyFilter: bookKey);
    final tags = _tagKeysByBook(bookKeyFilter: bookKey);
    return CloudBookRow(
      record: _bookFromRow(r),
      format: r['format'] as String,
      fileSha256: r['file_sha256'] as String?,
      coverSha256: r['cover_sha256'] as String?,
      fileSizeBytes: r['file_size_bytes'] as int?,
      serverSeq: r['server_seq'] as int,
      totalReadingSeconds: totals[bookKey] ?? 0,
      noteCount: noteStats[bookKey]?.$1 ?? 0,
      conflictNoteCount: noteStats[bookKey]?.$2 ?? 0,
      tagKeys: tags[bookKey] ?? const [],
    );
  }

  List<CloudBookRow> listBooks({
    bool includeDeleted = false,
    String? groupKey,
    String? tagKey,
    String? format,
    String? query,
    String sort = 'recent',
  }) {
    final where = <String>[];
    final args = <Object?>[];
    if (!includeDeleted) {
      where.add('bk.is_deleted = 0');
    } else {
      where.add('bk.is_deleted = 1');
    }
    if (groupKey != null && groupKey.isNotEmpty) {
      where.add('bk.group_key = ?');
      args.add(groupKey);
    }
    if (format != null && format.isNotEmpty) {
      if (format == 'comic') {
        where.add("bk.format = 'cbz'");
      } else if (format == 'book') {
        where.add("bk.format != 'cbz'");
      } else {
        where.add('bk.format = ?');
        args.add(format);
      }
    }
    if (query != null && query.trim().isNotEmpty) {
      final q = '%${query.trim().toLowerCase()}%';
      where.add('(LOWER(bk.title) LIKE ? OR LOWER(bk.author) LIKE ?)');
      args.addAll([q, q]);
    }
    if (tagKey != null && tagKey.isNotEmpty) {
      where.add(
        'bk.book_key IN (SELECT book_key FROM book_tags WHERE tag_key = ? AND is_deleted = 0)',
      );
      args.add(tagKey);
    }

    final orderBy = switch (sort) {
      'title' => 'LOWER(bk.title) ASC',
      'added' => 'bk.create_time_iso DESC',
      'progress' =>
        'bk.reading_percentage DESC, bk.progress_update_time_iso DESC',
      _ => """julianday(COALESCE(bk.last_read_at_iso,
        CASE WHEN bk.last_read_position <> '' OR bk.reading_percentage > 0
          THEN bk.progress_update_time_iso END)) DESC, bk.create_time_iso DESC""",
    };

    final sql = '''
      SELECT bk.*, b.size_bytes AS file_size_bytes
      FROM books bk
      LEFT JOIN blobs b ON b.sha256 = bk.file_sha256
      ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'}
      ORDER BY $orderBy
    ''';
    final rows = db.select(sql, args);
    final totals = bookReadingTotals();
    final noteStats = _noteStatsByBook();
    final tags = _tagKeysByBook();

    return [
      for (final r in rows)
        CloudBookRow(
          record: _bookFromRow(r),
          format: r['format'] as String,
          fileSha256: r['file_sha256'] as String?,
          coverSha256: r['cover_sha256'] as String?,
          fileSizeBytes: r['file_size_bytes'] as int?,
          serverSeq: r['server_seq'] as int,
          totalReadingSeconds: totals[r['book_key'] as String] ?? 0,
          noteCount: noteStats[r['book_key'] as String]?.$1 ?? 0,
          conflictNoteCount: noteStats[r['book_key'] as String]?.$2 ?? 0,
          tagKeys: tags[r['book_key'] as String] ?? const [],
        ),
    ];
  }

  // A fast offline clock is corrected once. A lost acknowledgement and
  // retry, including through another sync route, must not renew the visit.
  // Only skewed clocks need a durable entry in the existing receipt table.
  DateTime _visitTimeInTxn(String device, String bookKey, DateTime value,
      DateTime now) {
    final id = 'visit:${jsonEncode([device, bookKey, value.microsecondsSinceEpoch])}';
    final rows = db.select(
      'SELECT created_at_ms FROM push_idempotency WHERE idempotency_key=? AND device_id=?',
      [id, device],
    );
    if (rows.isEmpty) {
      if (!value.isAfter(now)) return value;
      db.execute(
        'INSERT OR IGNORE INTO push_idempotency '
        "(idempotency_key, device_id, response_json, created_at_ms) VALUES (?, ?, '{}', ?)",
        [id, device, now.millisecondsSinceEpoch],
      );
      return now;
    }
    return DateTime.fromMillisecondsSinceEpoch(
        rows.first['created_at_ms'] as int, isUtc: true);
  }

  // Only normalize new reads. A legacy timestamp without an offset cannot be
  // interpreted in the server's time zone. Leave historical rows untouched.
  SyncBookRecord _readingTimes(
      SyncBookRecord book, SyncBookRecord? before, String sourceDevice) {
    final now = DateTime.now().toUtc();
    final moved = before != null &&
        book.progressHlc != before.progressHlc &&
        !book.progressEquals(before);
    final supplied = SyncBookRecord.absoluteTime(book.progressUpdateTimeIso);
    final when = supplied == null || supplied.isAfter(now) ? now : supplied;
    var recent = SyncBookRecord.absoluteTime(book.lastReadAtIso);
    if (recent != null && book.lastReadAtIso != before?.lastReadAtIso) {
      recent = _visitTimeInTxn(sourceDevice, book.bookKey, recent, now);
      final previous = SyncBookRecord.absoluteTime(before?.lastReadAtIso);
      if (previous != null && previous.isAfter(recent)) recent = previous;
    }
    if (recent != null && recent.isAfter(now)) recent = now;
    // A delayed visit must not sort a legacy book behind its last known
    // movement. Only consider an old time if its offset is unambiguous.
    if ((moved || recent != null) &&
        before != null &&
        before.lastReadAtIso == null &&
        (before.lastReadPosition.isNotEmpty || before.readingPercentage > 0)) {
      final old = SyncBookRecord.absoluteTime(before.progressUpdateTimeIso);
      if (old != null && !old.isAfter(now) && (recent == null || old.isAfter(recent))) {
        recent = old;
      }
    }
    if (moved &&
        (book.lastReadPosition.isNotEmpty || book.readingPercentage > 0) &&
        (recent == null || when.isAfter(recent))) {
      recent = when;
    }
    // The first push can be a whole historical library. Keep an ambiguous
    // old clock as-is on import, and do not synthesize visits (or return every
    // book and synopsis as a changed record) just because it has a locator.
    return book.copyWith(
      progressUpdateTimeIso: moved || (before == null && supplied != null)
          ? when.toIso8601String()
          : null,
      lastReadAtIso: recent?.toIso8601String(),
    );
  }

  /// Returns `(mergedRecord, changed, newSeq)`.
  (SyncBookRecord, bool, int) upsertMergedBookInTxn(
    SyncBookRecord incoming, {
    required String sourceDevice,
    String? fileSha256,
    String? coverSha256,
    String? formatOverride,
    String? baseProgressHlc,
    String? deviceReimportBase,
    String? sourceTab,
    void Function(Map<String, dynamic>)? onChange,
  }) {
    final existingRows = db.select(
      'SELECT * FROM books WHERE book_key = ?',
      [incoming.bookKey],
    );

    final SyncBookRecord finalRec;
    String? resolvedFileSha = fileSha256;
    String? resolvedCoverSha = coverSha256;
    String resolvedFormat = formatOverride ?? inferFormat(incoming.filePath);
    bool changed;
    SyncBookRecord? previous;

    if (existingRows.isEmpty) {
      finalRec = _readingTimes(incoming, null, sourceDevice);
      changed = true;
    } else {
      final row = existingRows.first;
      final existing = previous = _bookFromRow(row);
      // A device can restore its old trash while offline and only stamp the
      // change on reconnect. A later clock alone does not reopen a permanently
      // removed edition. An explicit reimport must refer to the expired version.
      if (deviceReimportBase != null &&
          existing.permanentlyDeleted &&
          incoming.deleteHlc > existing.deleteHlc &&
          !incoming.permanentlyDeleted &&
          (incoming.isDeleted ||
              deviceReimportBase != existing.deleteHlc.encode())) {
        incoming = incoming.copyWith(
            isDeleted: true,
            explicitDelete: true,
            deletedAtMs: SyncBookRecord.permanentDeletionMs,
            deleteHlc: nextServerHlc(observe: incoming.deleteHlc));
      }
      // A cold start may see both offline progress and a different remote
      // version, or a retry of an already accepted position. Keep the
      // confirmed position in both cases and return it for review/undo.
      if (baseProgressHlc != null &&
          baseProgressHlc != existing.progressHlc.encode() &&
          (existing.progressHlc.nodeId != sourceDevice ||
              existing.progressEquals(incoming))) {
        incoming = incoming.copyWith(
            progressHlc: existing.progressHlc,
            lastReadPosition: existing.lastReadPosition,
            readingPercentage: existing.readingPercentage,
            progressUpdateTimeIso: existing.progressUpdateTimeIso);
      }
      final merged = _readingTimes(
          SyncRecordMerger.mergeBook(existing, incoming), existing, sourceDevice);
      // A legacy empty folder may have been assigned while this edition was
      // in the trash. Do not silently restore it onto a different shelf.
      finalRec = existing.isDeleted && !merged.isDeleted &&
              !acceptsGroup(merged.groupKey, formatOverride ?? row['format'] as String)
          ? merged.copyWith(groupKey: 'group:root',
              metaHlc: nextServerHlc(nodeId: sourceDevice, observe: merged.metaHlc))
          : merged;
      resolvedFileSha ??= row['file_sha256'] as String?;
      // Never attach a losing offline edit to the winning cover path.
      if (incoming.coverPath != finalRec.coverPath ||
          incoming.metaHlc < existing.metaHlc) {
        resolvedCoverSha = row['cover_sha256'] as String?;
      } else if (existing.coverPath == finalRec.coverPath) {
        resolvedCoverSha ??= row['cover_sha256'] as String?;
      }
      if (formatOverride == null && (row['format'] as String).isNotEmpty) {
        resolvedFormat = row['format'] as String;
      }
      changed = !finalRec.contentEquals(existing) ||
          finalRec.metaHlc != existing.metaHlc ||
          finalRec.progressHlc != existing.progressHlc ||
          finalRec.deleteHlc != existing.deleteHlc ||
          (resolvedFileSha != row['file_sha256']) ||
          (resolvedCoverSha != row['cover_sha256']);
    }

    // Link existing blob by fileMd5 if fileSha256 wasn't supplied explicitly.
    if ((resolvedFileSha == null || resolvedFileSha.isEmpty) &&
        finalRec.fileMd5 != null &&
        finalRec.fileMd5!.isNotEmpty) {
      final blob = getBlobByMd5(finalRec.fileMd5!, kind: 'book');
      if (blob != null) {
        resolvedFileSha = blob['sha256'] as String;
      }
    }

    if (!changed && existingRows.isNotEmpty) {
      return (finalRec, false, existingRows.first['server_seq'] as int);
    }

    // Remember the last known scope before an older client's final member
    // leaves. New folders already carry an explicit owner.
    if (previous != null && !previous.isDeleted &&
        previous.groupKey != 'group:root' &&
        (finalRec.isDeleted || previous.groupKey != finalRec.groupKey)) {
      final old = db.select('SELECT * FROM groups WHERE group_key=? AND shelf IS NULL AND is_deleted=0',
          [previous.groupKey]).firstOrNull;
      if (old != null) {
        final group = _groupFromRow(old);
        // This records a fact already visible to clients, not a user edit.
        upsertMergedGroupInTxn(group.copyWith(shelf: groupShelf(previous.groupKey)),
            sourceDevice: sourceDevice);
      }
    }

    // A compact progress response is safe only when absolutely nothing
    // else changed, including the edition, cover binding and deletion state.
    final progressOnly = previous != null &&
        !previous.isDeleted &&
        !finalRec.isDeleted &&
        previous.metaHlc == finalRec.metaHlc &&
        previous.deleteHlc == finalRec.deleteHlc &&
        previous.metaEquals(finalRec) &&
        previous.createTimeIso == finalRec.createTimeIso &&
        resolvedFileSha == existingRows.first['file_sha256'] &&
        resolvedCoverSha == existingRows.first['cover_sha256'] &&
        resolvedFormat == existingRows.first['format'];
    // A rename or deletion must not offer a spurious jump. When the same
    // transaction also advances reading, retain both signals on replay.
    final positionChanged = previous != null &&
        !previous.isDeleted &&
        !finalRec.isDeleted &&
        !previous.progressEquals(finalRec);
    final summary = {
      'type': positionChanged
          ? 'book.progress'
          : progressOnly && previous.lastReadAtIso != finalRec.lastReadAtIso
              ? 'book.opened'
              : 'book.updated',
      if (sourceTab != null) 'sourceTab': sourceTab,
      if (finalRec.lastReadAtIso != null) 'lastReadAtIso': finalRec.lastReadAtIso,
      if (!progressOnly && positionChanged) 'metadataChanged': true,
      'bookKey': finalRec.bookKey,
      'title': finalRec.title,
      if (positionChanged) ...{
        if (resolvedFileSha != null) 'fileSha256': resolvedFileSha,
        'readingPercentage': finalRec.readingPercentage,
        'progressHlc': finalRec.progressHlc.encode(),
        'progressUpdateTimeIso': finalRec.progressUpdateTimeIso,
        'lastReadPosition': finalRec.lastReadPosition,
      },
      'isDeleted': finalRec.isDeleted,
    };
    final seq = _recordChange(
      entityType: progressOnly ? 'book_progress' : 'book',
      entityKey: finalRec.bookKey,
      sourceDevice: sourceDevice,
      summary: summary,
    );
    onChange?.call(summary);

    // REPLACE fires the insert trigger even when only the reading position
    // changed. Preserve a pending rename, but do not queue every page turn.
    final alreadyIndexed = progressOnly &&
        db.select("SELECT 1 FROM fts_dirty WHERE kind='book' AND id=?",
            [finalRec.bookKey]).isEmpty;
    db.execute(
      '''
      INSERT OR REPLACE INTO books (
        book_key, file_md5, file_sha256, cover_sha256, format,
        title, author, description, cover_path, file_path, rating, group_key,
        create_time_iso, meta_hlc, last_read_position, reading_percentage,
        progress_update_time_iso, progress_hlc, is_deleted, delete_hlc,
        explicit_delete, deleted_at_ms, server_seq, last_read_at_iso
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.bookKey,
        finalRec.fileMd5,
        resolvedFileSha,
        resolvedCoverSha,
        resolvedFormat,
        finalRec.title,
        finalRec.author,
        finalRec.description,
        finalRec.coverPath,
        finalRec.filePath,
        finalRec.rating,
        finalRec.groupKey,
        finalRec.createTimeIso,
        finalRec.metaHlc.encode(),
        finalRec.lastReadPosition,
        finalRec.readingPercentage,
        finalRec.progressUpdateTimeIso,
        finalRec.progressHlc.encode(),
        finalRec.isDeleted ? 1 : 0,
        finalRec.deleteHlc.encode(),
        finalRec.explicitDelete ? 1 : 0,
        finalRec.deletedAtMs,
        seq,
        finalRec.lastReadAtIso,
      ],
    );
    if (alreadyIndexed) {
      db.execute("DELETE FROM fts_dirty WHERE kind='book' AND id=?",
          [finalRec.bookKey]);
    }

    if (resolvedFileSha?.isNotEmpty == true)
      _markFileAvailable(finalRec.bookKey);
    return (finalRec, true, seq);
  }

  // Once an original has been recovered a later storage error must never
  // be mistaken for an intentionally metadata-only comic.
  void _markFileAvailable(String key) {
    final raw = getMeta('catalogue_only');
    if (raw.isEmpty) return;
    final known = jsonDecode(raw) as Map;
    if (known.remove(key) != null) setMeta('catalogue_only', jsonEncode(known));
  }

  // ---- Notes ----

  SyncNoteRecord _noteFromRow(Row r) {
    ThoughtVersions? versions;
    final rawVersions = r['thought_versions_json'] as String?;
    final rawSources = r['excerpt_sources_json'] as String?;
    if (rawVersions != null && rawVersions.isNotEmpty) {
      try {
        versions = ThoughtVersions.fromJson(
          jsonDecode(rawVersions) as Map,
          excerptSources: rawSources != null && rawSources.isNotEmpty
              ? jsonDecode(rawSources)
              : null,
        );
      } catch (_) {}
    }
    return SyncNoteRecord(
      noteKey: r['note_key'] as String,
      bookKey: r['book_key'] as String,
      cfi: r['cfi'] as String,
      type: r['type'] as String,
      content: r['content'] as String,
      chapter: r['chapter'] as String,
      color: r['color'] as String,
      styleHlc: HlcTimestamp.parse(r['style_hlc'] as String),
      readerNote: r['reader_note'] as String?,
      readerNoteHlc: HlcTimestamp.parse(r['reader_note_hlc'] as String),
      createTimeIso: r['create_time_iso'] as String?,
      updateTimeIso: r['update_time_iso'] as String,
      isDeleted: (r['is_deleted'] as int) != 0,
      deleteHlc: HlcTimestamp.parse(r['delete_hlc'] as String),
      versions: versions,
      referenceJson: r['reference_json'] as String?,
      referenceHlc: HlcTimestamp.parse(r['reference_hlc'] as String),
    );
  }

  CloudNoteRow _cloudNote(Row r) => CloudNoteRow(
        record: _noteFromRow(r),
        serverSeq: r['server_seq'] as int,
        aiReplyJson: r['ai_reply_json'] as String?,
      );

  CloudNoteRow? getNote(String noteKey) {
    final rows = db.select('SELECT * FROM notes WHERE note_key = ?', [noteKey]);
    return rows.isEmpty ? null : _cloudNote(rows.first);
  }

  List<CloudNoteRow> listNotes({
    String? bookKey,
    bool includeDeleted = false,
    String? query,
    String? typePrefix,
  }) {
    final where = <String>[];
    final args = <Object?>[];
    if (!includeDeleted) where.add('is_deleted = 0');
    if (bookKey != null && bookKey.isNotEmpty) {
      where.add('book_key = ?');
      args.add(bookKey);
    }
    if (typePrefix != null && typePrefix.isNotEmpty) {
      where.add('type LIKE ?');
      args.add('$typePrefix%');
    }
    if (query != null && query.trim().isNotEmpty) {
      final q = '%${query.trim().toLowerCase()}%';
      where.add(
          '(LOWER(content) LIKE ? OR LOWER(COALESCE(reader_note, "")) LIKE ? OR LOWER(chapter) LIKE ?)');
      args.addAll([q, q, q]);
    }
    final sql =
        'SELECT * FROM notes ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} ORDER BY update_time_iso DESC';
    return [for (final r in db.select(sql, args)) _cloudNote(r)];
  }

  (SyncNoteRecord, bool, int) upsertMergedNoteInTxn(
    SyncNoteRecord incoming, {
    required String sourceDevice,
    Map<String, dynamic>? aiReply,
  }) {
    final existingRows =
        db.select('SELECT * FROM notes WHERE note_key = ?', [incoming.noteKey]);
    final SyncNoteRecord finalRec;
    bool changed;
    if (existingRows.isEmpty) {
      finalRec = incoming;
      changed = true;
    } else {
      final existing = _noteFromRow(existingRows.first);
      finalRec = SyncRecordMerger.mergeNote(
        existing,
        incoming,
        combineClock: _serverClock,
      );
      changed = !finalRec.contentEquals(existing) ||
          finalRec.maxHlc != existing.maxHlc;
    }

    if (!changed && existingRows.isNotEmpty) {
      return (finalRec, false, existingRows.first['server_seq'] as int);
    }

    final seq = _recordChange(
      entityType: 'note',
      entityKey: finalRec.noteKey,
      sourceDevice: sourceDevice,
      summary: {
        'type': 'note.updated',
        'bookKey': finalRec.bookKey,
        'noteKey': finalRec.noteKey,
        'isDeleted': finalRec.isDeleted,
        'hasConflict': finalRec.versions?.pending == true,
      },
    );

    if (finalRec.isDeleted ||
        existingRows.isNotEmpty &&
            finalRec.readerNoteHlc.encode() != existingRows.first['reader_note_hlc']) {
      db.execute('DELETE FROM ai_turns WHERE note_key=?', [finalRec.noteKey]);
    }
    final versionsJson = finalRec.versions == null
        ? null
        : jsonEncode(finalRec.versions!.toJson(includeSources: false));
    final sourcesMapJson = finalRec.versions?.sources.isNotEmpty == true
        ? jsonEncode(finalRec.versions!.sourceMap)
        : null;

    db.execute(
      '''
      INSERT OR REPLACE INTO notes (
        note_key, book_key, cfi, type, content, chapter, color, style_hlc,
        reader_note, reader_note_hlc, thought_versions_json, excerpt_sources_json,
        reference_json, reference_hlc, create_time_iso, update_time_iso,
        is_deleted, delete_hlc, server_seq, ai_reply_json
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.noteKey,
        finalRec.bookKey,
        finalRec.cfi,
        finalRec.type,
        finalRec.content,
        finalRec.chapter,
        finalRec.color,
        finalRec.styleHlc.encode(),
        finalRec.readerNote,
        finalRec.readerNoteHlc.encode(),
        versionsJson,
        sourcesMapJson,
        finalRec.referenceJson,
        finalRec.referenceHlc.encode(),
        finalRec.createTimeIso,
        finalRec.updateTimeIso,
        finalRec.isDeleted ? 1 : 0,
        finalRec.deleteHlc.encode(),
        seq,
        // A rewritten or deleted answer no longer describes this tool run.
        if (aiReply != null)
          jsonEncode(aiReply)
        else if (existingRows.isNotEmpty &&
            finalRec.isAiThought &&
            !finalRec.isDeleted &&
            finalRec.readerNoteHlc.encode() == existingRows.first['reader_note_hlc'])
          existingRows.first['ai_reply_json']
        else
          null,
      ],
    );

    return (finalRec, true, seq);
  }

  // ---- Groups, Tags, BookTags, Themes ----

  SyncGroupRecord _groupFromRow(Row r) => SyncGroupRecord(
        groupKey: r['group_key'] as String,
        name: r['name'] as String,
        parentKey: r['parent_key'] as String?,
        manualOrder: r['manual_order'] as String?,
        shelf: r['shelf'] as String?,
        shelfOrders: r['shelf_orders'] as String?,
        createTimeIso: r['create_time_iso'] as String?,
        updateTimeIso: r['update_time_iso'] as String?,
        isDeleted: (r['is_deleted'] as int) != 0,
        hlc: HlcTimestamp.parse(r['hlc'] as String),
      );

  List<SyncGroupRecord> listGroups({bool includeDeleted = false}) {
    final rows = db.select(
      includeDeleted
          ? 'SELECT * FROM groups ORDER BY name ASC'
          : 'SELECT * FROM groups WHERE is_deleted = 0 ORDER BY name ASC',
    );
    final folders = [for (final r in rows) _groupFromRow(r)];
    if (!folders.any((g) =>
        g.groupKey != 'group:root' && !g.isDeleted && g.shelf == null)) {
      return folders;
    }
    final inferred = <String, String>{};
    for (final row in db.select('''SELECT DISTINCT group_key, lower(format)='cbz' AS comic
        FROM books WHERE is_deleted=0 AND group_key!='group:root' ''')) {
      final key = row['group_key'] as String;
      final shelf = row['comic'] == 1 ? 'comic' : 'book';
      inferred[key] = inferred.containsKey(key) ? 'mixed' : shelf;
    }
    return [
      for (final g in folders)
        g.shelf != null || g.isDeleted ? g : g.copyWith(shelf: inferred[g.groupKey])
    ];
  }

  String? groupShelf(String key) {
    final row = db.select(
        'SELECT shelf FROM groups WHERE group_key=? AND is_deleted=0', [key]).firstOrNull;
    if (row == null) return null;
    if (row['shelf'] != null) return row['shelf'] as String;
    final formats = db.select(
        "SELECT DISTINCT lower(format)='cbz' AS comic FROM books WHERE group_key=? AND is_deleted=0",
        [key]);
    if (formats.isEmpty) return null;
    return formats.length > 1 ? 'mixed' : formats.single['comic'] == 1 ? 'comic' : 'book';
  }

  bool acceptsGroup(String key, String format) =>
      key == 'group:root' || FolderOrder.accepts(groupShelf(key), FolderOrder.shelfOf(format));

  (SyncGroupRecord, bool, int) upsertMergedGroupInTxn(
    SyncGroupRecord incoming, {
    required String sourceDevice,
  }) {
    final rows = db.select(
        'SELECT * FROM groups WHERE group_key = ?', [incoming.groupKey]);
    final SyncGroupRecord finalRec;
    bool changed;
    if (rows.isEmpty) {
      finalRec = incoming;
      changed = true;
    } else {
      final existing = _groupFromRow(rows.first);
      finalRec = SyncRecordMerger.mergeGroup(existing, incoming);
      changed =
          !finalRec.contentEquals(existing) || finalRec.hlc != existing.hlc;
    }
    if (!changed && rows.isNotEmpty) {
      return (finalRec, false, rows.first['server_seq'] as int);
    }
    final seq = _recordChange(
      entityType: 'group',
      entityKey: finalRec.groupKey,
      sourceDevice: sourceDevice,
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO groups
        (group_key, name, parent_key, manual_order, shelf, shelf_orders, create_time_iso, update_time_iso, is_deleted, hlc, server_seq)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.groupKey,
        finalRec.name,
        finalRec.parentKey,
        finalRec.manualOrder,
        finalRec.shelf,
        finalRec.shelfOrders,
        finalRec.createTimeIso,
        finalRec.updateTimeIso,
        finalRec.isDeleted ? 1 : 0,
        finalRec.hlc.encode(),
        seq,
      ],
    );
    return (finalRec, true, seq);
  }

  SyncTagRecord _tagFromRow(Row r) => SyncTagRecord(
        tagKey: r['tag_key'] as String,
        name: r['name'] as String,
        colorValue: r['color'] as int?,
        isDeleted: (r['is_deleted'] as int) != 0,
        hlc: HlcTimestamp.parse(r['hlc'] as String),
      );

  List<SyncTagRecord> listTags({bool includeDeleted = false}) {
    final rows = db.select(
      includeDeleted
          ? 'SELECT * FROM tags ORDER BY LOWER(name) ASC'
          : 'SELECT * FROM tags WHERE is_deleted = 0 ORDER BY LOWER(name) ASC',
    );
    return [for (final r in rows) _tagFromRow(r)];
  }

  (SyncTagRecord, bool, int) upsertMergedTagInTxn(
    SyncTagRecord incoming, {
    required String sourceDevice,
  }) {
    final rows =
        db.select('SELECT * FROM tags WHERE tag_key = ?', [incoming.tagKey]);
    final SyncTagRecord finalRec;
    bool changed;
    if (rows.isEmpty) {
      finalRec = incoming;
      changed = true;
    } else {
      final existing = _tagFromRow(rows.first);
      finalRec = SyncRecordMerger.mergeTag(existing, incoming);
      changed =
          !finalRec.contentEquals(existing) || finalRec.hlc != existing.hlc;
    }
    if (!changed && rows.isNotEmpty) {
      return (finalRec, false, rows.first['server_seq'] as int);
    }
    final seq = _recordChange(
      entityType: 'tag',
      entityKey: finalRec.tagKey,
      sourceDevice: sourceDevice,
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO tags (tag_key, name, color, is_deleted, hlc, server_seq)
      VALUES (?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.tagKey,
        finalRec.name,
        finalRec.colorValue,
        finalRec.isDeleted ? 1 : 0,
        finalRec.hlc.encode(),
        seq,
      ],
    );
    return (finalRec, true, seq);
  }

  SyncBookTagRecord _bookTagFromRow(Row r) => SyncBookTagRecord(
        key: r['relation_key'] as String,
        bookKey: r['book_key'] as String,
        tagKey: r['tag_key'] as String,
        isDeleted: (r['is_deleted'] as int) != 0,
        hlc: HlcTimestamp.parse(r['hlc'] as String),
      );

  (SyncBookTagRecord, bool, int) upsertMergedBookTagInTxn(
    SyncBookTagRecord incoming, {
    required String sourceDevice,
  }) {
    final rows = db.select(
      'SELECT * FROM book_tags WHERE relation_key = ?',
      [incoming.key],
    );
    final SyncBookTagRecord finalRec;
    bool changed;
    if (rows.isEmpty) {
      finalRec = incoming;
      changed = true;
    } else {
      final existing = _bookTagFromRow(rows.first);
      finalRec = SyncRecordMerger.mergeBookTag(existing, incoming);
      changed =
          !finalRec.contentEquals(existing) || finalRec.hlc != existing.hlc;
    }
    if (!changed && rows.isNotEmpty) {
      return (finalRec, false, rows.first['server_seq'] as int);
    }
    final seq = _recordChange(
      entityType: 'book_tag',
      entityKey: finalRec.key,
      sourceDevice: sourceDevice,
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO book_tags
        (relation_key, book_key, tag_key, is_deleted, hlc, server_seq)
      VALUES (?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.key,
        finalRec.bookKey,
        finalRec.tagKey,
        finalRec.isDeleted ? 1 : 0,
        finalRec.hlc.encode(),
        seq,
      ],
    );
    return (finalRec, true, seq);
  }

  SyncThemeRecord _themeFromRow(Row r) => SyncThemeRecord(
        themeKey: r['theme_key'] as String,
        backgroundColor: r['background_color'] as String,
        textColor: r['text_color'] as String,
        backgroundImagePath: r['background_image_path'] as String,
        isDeleted: (r['is_deleted'] as int) != 0,
        hlc: HlcTimestamp.parse(r['hlc'] as String),
      );

  List<SyncThemeRecord> listThemes({bool includeDeleted = false}) {
    final rows = db.select(
      includeDeleted
          ? 'SELECT * FROM themes ORDER BY theme_key ASC'
          : 'SELECT * FROM themes WHERE is_deleted = 0 ORDER BY theme_key ASC',
    );
    return [for (final r in rows) _themeFromRow(r)];
  }

  (SyncThemeRecord, bool, int) upsertMergedThemeInTxn(
    SyncThemeRecord incoming, {
    required String sourceDevice,
  }) {
    final rows = db.select(
        'SELECT * FROM themes WHERE theme_key = ?', [incoming.themeKey]);
    final SyncThemeRecord finalRec;
    bool changed;
    if (rows.isEmpty) {
      finalRec = incoming;
      changed = true;
    } else {
      final existing = _themeFromRow(rows.first);
      finalRec = SyncRecordMerger.mergeTheme(existing, incoming);
      changed =
          !finalRec.contentEquals(existing) || finalRec.hlc != existing.hlc;
    }
    if (!changed && rows.isNotEmpty) {
      return (finalRec, false, rows.first['server_seq'] as int);
    }
    final seq = _recordChange(
      entityType: 'theme',
      entityKey: finalRec.themeKey,
      sourceDevice: sourceDevice,
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO themes
        (theme_key, background_color, text_color, background_image_path, is_deleted, hlc, server_seq)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ''',
      [
        finalRec.themeKey,
        finalRec.backgroundColor,
        finalRec.textColor,
        finalRec.backgroundImagePath,
        finalRec.isDeleted ? 1 : 0,
        finalRec.hlc.encode(),
        seq,
      ],
    );
    return (finalRec, true, seq);
  }

  // ---- Reading Time (Monotonic G-Counter per device + cleared watermark) ----

  (int, bool) upsertReadingCounterInTxn(
    ReadingTimeCounterRecord counter, {
    required String sourceDevice,
  }) {
    if (counter.seconds <= 0) return (latestSeq, false);
    final rows = db.select(
      '''
      SELECT seconds, server_seq FROM reading_time_counters
      WHERE device_id = ? AND book_key = ? AND date = ?
      ''',
      [counter.deviceId, counter.bookKey, counter.date],
    );
    final existingSeconds = rows.isEmpty ? 0 : (rows.first['seconds'] as int);
    final merged = max<int>(existingSeconds, counter.seconds);
    if (rows.isNotEmpty && merged == existingSeconds) {
      return (rows.first['server_seq'] as int, false);
    }
    final seq = _recordChange(
      entityType: 'reading_time',
      entityKey: '${counter.deviceId}|${counter.bookKey}|${counter.date}',
      sourceDevice: sourceDevice,
      summary: {
        'type': 'reading_time.updated',
        'bookKey': counter.bookKey,
        'date': counter.date,
      },
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO reading_time_counters
        (device_id, book_key, date, seconds, server_seq)
      VALUES (?, ?, ?, ?, ?)
      ''',
      [counter.deviceId, counter.bookKey, counter.date, merged, seq],
    );
    return (seq, true);
  }

  (int, bool) addReadingSecondsDeltaInTxn({
    required String deviceId,
    required String bookKey,
    required String date,
    required int deltaSeconds,
    String? idempotencyKey,
  }) {
    if (deltaSeconds <= 0) return (latestSeq, false);
    if (idempotencyKey != null && idempotencyKey.isNotEmpty) {
      final seen = db.select(
        'SELECT 1 FROM push_idempotency WHERE idempotency_key = ?',
        [idempotencyKey],
      );
      if (seen.isNotEmpty) return (latestSeq, false);
    }
    final rows = db.select(
      '''
      SELECT seconds FROM reading_time_counters
      WHERE device_id = ? AND book_key = ? AND date = ?
      ''',
      [deviceId, bookKey, date],
    );
    final current = rows.isEmpty ? 0 : (rows.first['seconds'] as int);
    final next = current + deltaSeconds;
    final (seq, changed) = upsertReadingCounterInTxn(
      ReadingTimeCounterRecord(
        deviceId: deviceId,
        bookKey: bookKey,
        date: date,
        seconds: next,
      ),
      sourceDevice: deviceId,
    );
    if (idempotencyKey != null && idempotencyKey.isNotEmpty) {
      db.execute(
        '''
        INSERT OR IGNORE INTO push_idempotency(idempotency_key, device_id, response_json, created_at_ms)
        VALUES (?, ?, ?, ?)
        ''',
        [
          idempotencyKey,
          deviceId,
          jsonEncode({'seconds': next, 'seq': seq}),
          DateTime.now().millisecondsSinceEpoch,
        ],
      );
    }
    return (seq, changed);
  }

  (int, bool) upsertReadingClearedInTxn(
    ReadingTimeClearedRecord rec, {
    required String sourceDevice,
  }) {
    if (rec.clearedSeconds <= 0) return (latestSeq, false);
    final rows = db.select(
      '''
      SELECT cleared_seconds, server_seq FROM reading_time_cleared
      WHERE writer_device_id = ? AND book_key = ? AND date = ?
      ''',
      [rec.writerDeviceId, rec.bookKey, rec.date],
    );
    final existing = rows.isEmpty ? 0 : (rows.first['cleared_seconds'] as int);
    final merged = max<int>(existing, rec.clearedSeconds);
    if (rows.isNotEmpty && merged == existing) {
      return (rows.first['server_seq'] as int, false);
    }
    final seq = _recordChange(
      entityType: 'reading_time_cleared',
      entityKey: '${rec.writerDeviceId}|${rec.bookKey}|${rec.date}',
      sourceDevice: sourceDevice,
      summary: {
        'type': 'reading_time.updated',
        'bookKey': rec.bookKey,
        'date': rec.date,
      },
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO reading_time_cleared
        (writer_device_id, book_key, date, cleared_seconds, server_seq)
      VALUES (?, ?, ?, ?, ?)
      ''',
      [rec.writerDeviceId, rec.bookKey, rec.date, merged, seq],
    );
    return (seq, true);
  }

  /// Sets the exact net reading duration for `(bookKey, date)` in a strictly
  /// monotonic CRDT-compatible manner so Android/Windows clients converge to the
  /// edited or deleted total without resurrecting old seconds.
  (int, bool, int) setReadingSecondsInTxn({
    required String bookKey,
    required String date,
    required int targetSeconds,
    required String sourceDevice,
  }) {
    final safeTarget = targetSeconds < 0 ? 0 : targetSeconds;
    final grossByDev = <String, int>{};
    for (final r in db.select(
      '''
      SELECT device_id, seconds FROM reading_time_counters
      WHERE book_key = ? AND date = ?
      ORDER BY device_id ASC
      ''',
      [bookKey, date],
    )) {
      grossByDev[r['device_id'] as String] = r['seconds'] as int;
    }
    final clearedByDev = <String, int>{};
    for (final r in db.select(
      '''
      SELECT writer_device_id, cleared_seconds FROM reading_time_cleared
      WHERE book_key = ? AND date = ?
      ''',
      [bookKey, date],
    )) {
      clearedByDev[r['writer_device_id'] as String] =
          r['cleared_seconds'] as int;
    }

    var currentNet = 0;
    for (final entry in grossByDev.entries) {
      final rem = entry.value - (clearedByDev[entry.key] ?? 0);
      if (rem > 0) currentNet += rem;
    }

    if (safeTarget == currentNet) {
      return (latestSeq, false, currentNet);
    }

    var lastSeq = latestSeq;
    var didChange = false;

    if (safeTarget > currentNet) {
      final (seq, changed) = addReadingSecondsDeltaInTxn(
        deviceId: sourceDevice,
        bookKey: bookKey,
        date: date,
        deltaSeconds: safeTarget - currentNet,
      );
      lastSeq = seq;
      didChange = changed;
    } else {
      var remainingToDeduct = currentNet - safeTarget;
      for (final entry in grossByDev.entries) {
        if (remainingToDeduct <= 0) break;
        final dev = entry.key;
        final gross = entry.value;
        final cleared = clearedByDev[dev] ?? 0;
        final available = gross - cleared;
        if (available <= 0) continue;
        final deduct = min<int>(available, remainingToDeduct);
        final (seq, changed) = upsertReadingClearedInTxn(
          ReadingTimeClearedRecord(
            writerDeviceId: dev,
            bookKey: bookKey,
            date: date,
            clearedSeconds: cleared + deduct,
          ),
          sourceDevice: sourceDevice,
        );
        if (changed) {
          lastSeq = seq;
          didChange = true;
        }
        remainingToDeduct -= deduct;
      }
    }

    return (lastSeq, didChange, safeTarget);
  }

  /// A native push may include days from many books. Compute just the
  /// affected totals in batches, without querying covers, tags or notes.
  Map<String, int> bookReadingTotals([Set<String>? keys]) {
    if (keys != null && keys.isEmpty) return {};
    final values = keys?.toList() ?? const <String>[];
    if (values.length > 500) {
      return {
        for (var i = 0; i < values.length; i += 500)
          ...bookReadingTotals(values.skip(i).take(500).toSet()),
      };
    }
    final filter = keys == null
        ? ''
        : ' WHERE book_key IN (${List.filled(values.length, '?').join(',')})';
    final counters = <String, Map<String, int>>{};
    final cleared = <String, Map<String, int>>{};

    final counterRows = db.select(
        'SELECT device_id, book_key, date, seconds FROM reading_time_counters$filter',
        values);
    for (final r in counterRows) {
      final dev = r['device_id'] as String;
      final cell = SyncKeyBuilder.readingTimeKey(
        r['book_key'] as String,
        r['date'] as String,
      );
      counters.putIfAbsent(dev, () => {})[cell] = r['seconds'] as int;
    }

    final clearedRows = db.select(
        'SELECT writer_device_id, book_key, date, cleared_seconds FROM reading_time_cleared$filter',
        values);
    for (final r in clearedRows) {
      final writer = r['writer_device_id'] as String;
      final cell = SyncKeyBuilder.readingTimeKey(
        r['book_key'] as String,
        r['date'] as String,
      );
      cleared.putIfAbsent(writer, () => {})[cell] = r['cleared_seconds'] as int;
    }

    final perCell = SyncRecordMerger.computeReadingTotals(
      countersByDevice: counters,
      clearedByWriter: cleared,
    );
    final byBook = <String, int>{};
    for (final e in perCell.entries) {
      final parsed = SyncKeyBuilder.parseReadingTimeKey(e.key);
      if (parsed == null) continue;
      byBook[parsed.$1] = (byBook[parsed.$1] ?? 0) + e.value;
    }
    return byBook;
  }

  Map<String, dynamic> getReadingStatistics({String? todayIso}) {
    final counters = <String, Map<String, int>>{};
    final cleared = <String, Map<String, int>>{};
    for (final r in db.select(
        'SELECT device_id, book_key, date, seconds FROM reading_time_counters')) {
      final cell = SyncKeyBuilder.readingTimeKey(
        r['book_key'] as String,
        r['date'] as String,
      );
      counters.putIfAbsent(r['device_id'] as String, () => {})[cell] =
          r['seconds'] as int;
    }
    for (final r in db.select(
        'SELECT writer_device_id, book_key, date, cleared_seconds FROM reading_time_cleared')) {
      final cell = SyncKeyBuilder.readingTimeKey(
        r['book_key'] as String,
        r['date'] as String,
      );
      cleared.putIfAbsent(r['writer_device_id'] as String, () => {})[cell] =
          r['cleared_seconds'] as int;
    }
    final perCell = SyncRecordMerger.computeReadingTotals(
      countersByDevice: counters,
      clearedByWriter: cleared,
    );
    final byDate = <String, int>{};
    final byBook = <String, int>{};
    final entries = <Map<String, dynamic>>[];
    var totalSeconds = 0;
    for (final e in perCell.entries) {
      if (e.value <= 0) continue;
      final parsed = SyncKeyBuilder.parseReadingTimeKey(e.key);
      if (parsed == null) continue;
      totalSeconds += e.value;
      byBook[parsed.$1] = (byBook[parsed.$1] ?? 0) + e.value;
      byDate[parsed.$2] = (byDate[parsed.$2] ?? 0) + e.value;
      entries.add({
        'bookKey': parsed.$1,
        'date': parsed.$2,
        'seconds': e.value,
      });
    }
    entries.sort((a, b) {
      final d = (b['date'] as String).compareTo(a['date'] as String);
      if (d != 0) return d;
      return (b['seconds'] as int).compareTo(a['seconds'] as int);
    });

    final sortedDates = byDate.keys.toList()..sort();
    var longestStreak = 0;
    var run = 0;
    DateTime? prevDate;
    for (final iso in sortedDates) {
      // These are calendar labels, not server-local instants. A DST switch
      // must not turn adjacent dates into a gap or count one date twice.
      final dt = DateTime.tryParse('${iso}T00:00:00Z');
      if (dt == null) continue;
      if (prevDate != null && dt.difference(prevDate).inDays == 1) {
        run++;
      } else {
        run = 1;
      }
      if (run > longestStreak) longestStreak = run;
      prevDate = dt;
    }

    final today = todayIso ?? DateTime.now().toIso8601String().substring(0, 10);
    final todayDt = DateTime.parse('${today}T00:00:00Z');
    var currentStreak = 0;
    var probe = byDate.containsKey(today)
        ? todayDt
        : todayDt.subtract(const Duration(days: 1));
    while (true) {
      final key =
          '${probe.year.toString().padLeft(4, '0')}-${probe.month.toString().padLeft(2, '0')}-${probe.day.toString().padLeft(2, '0')}';
      if ((byDate[key] ?? 0) > 0) {
        currentStreak++;
        probe = probe.subtract(const Duration(days: 1));
      } else {
        break;
      }
    }

    // Match the native dashboard. Trashing a book hides its rank and
    // excerpts, but keeps historical totals. Each conflict is one row.
    final notes = db.select('''
      SELECT COUNT(*) AS total,
             COUNT(CASE WHEN type GLOB 'thought:v1:*' THEN 1 END) AS thoughts,
             COUNT(CASE WHEN type IN ('highlight','underline','bookmark') THEN 1 END) AS annotations
      FROM notes WHERE is_deleted = 0
    ''').single;
    return {
      'latestSeq': latestSeq,
      'totalNotes': notes['total'],
      'thoughts': notes['thoughts'],
      'annotations': notes['annotations'],
      'totalSeconds': totalSeconds,
      'todaySeconds': byDate[today] ?? 0,
      'activeDays': byDate.length,
      'currentStreakDays': currentStreak,
      'longestStreakDays': longestStreak,
      'byDate': byDate,
      'byBook': byBook,
      'entries': entries,
    };
  }

  Map<String, (int, int)> _noteStatsByBook({String? bookKeyFilter}) {
    final rows = bookKeyFilter == null
        ? db.select(
            'SELECT book_key, thought_versions_json FROM notes WHERE is_deleted = 0',
          )
        : db.select(
            'SELECT book_key, thought_versions_json FROM notes WHERE is_deleted = 0 AND book_key = ?',
            [bookKeyFilter],
          );
    final counts = <String, (int, int)>{};
    for (final r in rows) {
      final bk = r['book_key'] as String;
      final prev = counts[bk] ?? (0, 0);
      var isConflict = false;
      final raw = r['thought_versions_json'] as String?;
      if (raw != null && raw.isNotEmpty) {
        try {
          isConflict = ThoughtVersions.fromJson(jsonDecode(raw) as Map).pending;
        } catch (_) {}
      }
      counts[bk] = (prev.$1 + 1, prev.$2 + (isConflict ? 1 : 0));
    }
    return counts;
  }

  Map<String, List<String>> _tagKeysByBook({String? bookKeyFilter}) {
    final rows = bookKeyFilter == null
        ? db.select(
            'SELECT book_key, tag_key FROM book_tags WHERE is_deleted = 0')
        : db.select(
            'SELECT book_key, tag_key FROM book_tags WHERE is_deleted = 0 AND book_key = ?',
            [bookKeyFilter],
          );
    final out = <String, List<String>>{};
    for (final r in rows) {
      out
          .putIfAbsent(r['book_key'] as String, () => [])
          .add(r['tag_key'] as String);
    }
    return out;
  }

  // ---- Delta Pull & Replay ----

  // Called in the same writer transaction as the proposed progress change.
  // A truncated log or any other kind of edit needs the normal paged pull.
  Map<String, SyncBookRecord>? progressSinceInTxn(int since, String? localKey, {String? visitKey}) {
    final current = latestSeq;
    if (since <= 0 || since > current || current - since > 64) return null;
    final rows = db.select(
        'SELECT entity_type, entity_key FROM change_log WHERE seq > ?',
        [since]);
    if (rows.length != current - since ||
        rows.any((r) => r['entity_type'] != 'book_progress')) return null;
    final keys = {
      for (final row in rows) row['entity_key'] as String,
      if (localKey != null) localKey,
      if (visitKey != null) visitKey,
    };
    final books = <String, SyncBookRecord>{};
    for (final key in keys) {
      final rows = db.select('SELECT * FROM books WHERE book_key=?', [key]);
      if (rows.isEmpty || rows.single['is_deleted'] == 1) return null;
      books[key] = _bookFromRow(rows.single);
    }
    return books;
  }

  Map<String, dynamic> pullChanges({required int since, int limit = 500}) {
    final safeLimit = limit.clamp(1, 2000);
    final latest = latestSeq;

    // Determine upper seq boundary by taking up to safeLimit rows from change_log.
    final logRows = db.select(
      'SELECT seq FROM change_log WHERE seq > ? ORDER BY seq ASC LIMIT ?',
      [since, safeLimit + 1],
    );
    final hasMore = logRows.length > safeLimit;
    final pageLog = hasMore ? logRows.sublist(0, safeLimit) : logRows;
    final toSeq = pageLog.isEmpty ? latest : (pageLog.last['seq'] as int);

    final books = [
      for (final r in db.select(
        '''
        SELECT bk.*, b.size_bytes AS file_size_bytes
        FROM books bk
        LEFT JOIN blobs b ON b.sha256 = bk.file_sha256
        WHERE bk.server_seq > ? AND bk.server_seq <= ?
        ORDER BY bk.server_seq ASC
        ''',
        [since, toSeq],
      ))
        {
          ..._bookFromRow(r).toJson(),
          'format': r['format'],
          'fileSha256': r['file_sha256'],
          'coverSha256': r['cover_sha256'],
          'fileSizeBytes': r['file_size_bytes'],
          'serverSeq': r['server_seq'],
        }
    ];
    final notes = [
      for (final r in db.select(
        'SELECT * FROM notes WHERE server_seq > ? AND server_seq <= ? ORDER BY server_seq ASC',
        [since, toSeq],
      ))
        {
          ..._noteFromRow(r).toJson(),
          'serverSeq': r['server_seq'],
        }
    ];
    final groups = [
      for (final r in db.select(
        'SELECT * FROM groups WHERE server_seq > ? AND server_seq <= ? ORDER BY server_seq ASC',
        [since, toSeq],
      ))
        _groupFromRow(r).toJson()
    ];
    final tags = [
      for (final r in db.select(
        'SELECT * FROM tags WHERE server_seq > ? AND server_seq <= ? ORDER BY server_seq ASC',
        [since, toSeq],
      ))
        _tagFromRow(r).toJson()
    ];
    final bookTags = [
      for (final r in db.select(
        'SELECT * FROM book_tags WHERE server_seq > ? AND server_seq <= ? ORDER BY server_seq ASC',
        [since, toSeq],
      ))
        _bookTagFromRow(r).toJson()
    ];
    final themes = [
      for (final r in db.select(
        'SELECT * FROM themes WHERE server_seq > ? AND server_seq <= ? ORDER BY server_seq ASC',
        [since, toSeq],
      ))
        _themeFromRow(r).toJson()
    ];
    final readingTimeCounters = [
      for (final r in db.select(
        '''
        SELECT device_id, book_key, date, seconds
        FROM reading_time_counters
        WHERE server_seq > ? AND server_seq <= ?
        ORDER BY server_seq ASC
        ''',
        [since, toSeq],
      ))
        ReadingTimeCounterRecord(
          deviceId: r['device_id'] as String,
          bookKey: r['book_key'] as String,
          date: r['date'] as String,
          seconds: r['seconds'] as int,
        ).toJson()
    ];
    final readingTimeCleared = [
      for (final r in db.select(
        '''
        SELECT writer_device_id, book_key, date, cleared_seconds
        FROM reading_time_cleared
        WHERE server_seq > ? AND server_seq <= ?
        ORDER BY server_seq ASC
        ''',
        [since, toSeq],
      ))
        ReadingTimeClearedRecord(
          writerDeviceId: r['writer_device_id'] as String,
          bookKey: r['book_key'] as String,
          date: r['date'] as String,
          clearedSeconds: r['cleared_seconds'] as int,
        ).toJson()
    ];

    return {
      'libraryId': libraryId,
      'since': since,
      'nextSeq': toSeq,
      'latestSeq': latest,
      'hasMore': hasMore,
      'books': books,
      'notes': notes,
      'groups': groups,
      'tags': tags,
      'bookTags': bookTags,
      'themes': themes,
      'readingTimeCounters': readingTimeCounters,
      'readingTimeCleared': readingTimeCleared,
    };
  }

  List<CloudSyncEvent> replayEventsSince(int since, {int limit = 100}) {
    final latest = latestSeq;
    // Do not hand out only the first page of a long gap. EventSource would
    // stay connected and the next live frame would skip the missing suffix.
    if (latest - since > limit) {
      return [
        CloudSyncEvent(
          seq: latest,
          sourceDevice: '',
          sourceName: '',
          changes: const [
            {'type': 'sync.reconcile'}
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      ];
    }
    final rows = db.select(
      '''
      SELECT c.seq, c.entity_type, c.entity_key, c.source_device, c.summary_json, c.created_at_ms,
             COALESCE(d.device_name, c.source_device) AS source_name
      FROM change_log c
      LEFT JOIN devices d ON d.device_id = c.source_device
      WHERE c.seq > ?
      ORDER BY c.seq ASC
      LIMIT ?
      ''',
      [since, limit],
    );
    final summaries = <Map<String, dynamic>>[
      for (final row in rows)
        if (row['summary_json'] != null)
          jsonDecode(row['summary_json'] as String) as Map<String, dynamic>
        else
          {'type': '${row['entity_type']}.updated', 'key': row['entity_key']},
    ];
    // Time entries are logged before all writers in a batch have merged.
    // Send the net result on replay as well as over a live connection.
    final totals = bookReadingTotals({
      for (final item in summaries)
        if (item['type'] == 'reading_time.updated' && item['bookKey'] is String)
          item['bookKey'] as String,
    });
    for (final item in summaries) {
      if (item['type'] == 'reading_time.updated' && item['bookKey'] is String) {
        item['totalReadingSeconds'] = totals[item['bookKey']] ?? 0;
      }
    }
    return [
      for (final (i, r) in rows.indexed)
        CloudSyncEvent(
          seq: r['seq'] as int,
          sourceDevice: r['source_device'] as String,
          sourceName: r['source_name'] as String,
          changes: [summaries[i]],
          timestampMs: r['created_at_ms'] as int,
        ),
    ];
  }

  // ---- Blob Binding ----

  /// Binds an uploaded book or cover blob to an existing book row and advances
  /// `books.server_seq` so other clients discover the blob on their next pull.
  int? bindBookBlobInTxn({
    required String bookKey,
    required String kind,
    required StoredBlob blob,
    required String sourceDevice,
  }) {
    final rows = db.select(
      'SELECT file_sha256, cover_sha256 FROM books WHERE book_key = ?',
      [bookKey],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    if (kind == 'book') {
      if (row['file_sha256'] == blob.sha256) return null;
      final seq = _recordChange(
        entityType: 'book',
        entityKey: bookKey,
        sourceDevice: sourceDevice,
        summary: {
          'type': 'book.blob',
          'bookKey': bookKey,
          'kind': 'book',
          'sha256': blob.sha256,
        },
      );
      db.execute(
        '''
        UPDATE books
        SET file_sha256 = ?,
            file_md5 = COALESCE(NULLIF(file_md5, ''), ?),
            server_seq = ?
        WHERE book_key = ?
        ''',
        [blob.sha256, blob.md5, seq, bookKey],
      );
      _markFileAvailable(bookKey);
      return seq;
    }
    if (kind == 'cover') {
      if (row['cover_sha256'] == blob.sha256) return null;
      final seq = _recordChange(
        entityType: 'book',
        entityKey: bookKey,
        sourceDevice: sourceDevice,
        summary: {
          'type': 'book.blob',
          'bookKey': bookKey,
          'kind': 'cover',
          'sha256': blob.sha256,
        },
      );
      db.execute(
        'UPDATE books SET cover_sha256 = ?, server_seq = ? WHERE book_key = ?',
        [blob.sha256, seq, bookKey],
      );
      return seq;
    }
    return null;
  }

  // ---- Preferences & Optional Modules ----

  // Opening an older installation seals the existing row before serving HTTP.
  void setPrivateServiceConfig(Map<String, dynamic> sealed) {
    db.execute(
        "UPDATE user_preferences SET payload_json=? WHERE pref_group='_cloud_services'",
        [jsonEncode(sealed)]);
  }

  Map<String, dynamic> getAllPreferences() {
    final rows =
        db.select('SELECT pref_group, payload_json, hlc FROM user_preferences');
    return {
      for (final r in rows)
        r['pref_group'] as String: {
          'payload': jsonDecode(r['payload_json'] as String),
          'hlc': r['hlc'],
        },
    };
  }

  Map<String, dynamic> listAllPreferences() => getAllPreferences();

  int nextServerSeqForEntity({
    required String entityType,
    required String entityKey,
    required String sourceDevice,
    Map<String, dynamic>? summary,
  }) =>
      _recordChange(
        entityType: entityType,
        entityKey: entityKey,
        sourceDevice: sourceDevice,
        summary: summary,
      );

  Map<String, dynamic>? getPreferenceGroup(String prefGroup) {
    final rows = db.select(
      'SELECT payload_json, hlc, server_seq FROM user_preferences WHERE pref_group = ?',
      [prefGroup],
    );
    if (rows.isEmpty) return null;
    final r = rows.first;
    return {
      'group': prefGroup,
      'payload': jsonDecode(r['payload_json'] as String),
      'hlc': r['hlc'],
      'serverSeq': r['server_seq'],
    };
  }

  int upsertPreferenceInTxn({
    required String prefGroup,
    required Map<String, dynamic> payload,
    required HlcTimestamp hlc,
    required String sourceDevice,
  }) {
    final seq = _recordChange(
      entityType: 'preference',
      entityKey: prefGroup,
      sourceDevice: sourceDevice,
    );
    db.execute(
      '''
      INSERT OR REPLACE INTO user_preferences
        (pref_group, payload_json, hlc, updated_at_ms, server_seq)
      VALUES (?, ?, ?, ?, ?)
      ''',
      [
        prefGroup,
        jsonEncode(payload),
        hlc.encode(),
        DateTime.now().millisecondsSinceEpoch,
        seq,
      ],
    );
    return seq;
  }

  int get historyRevision {
    final row =
        db.select("SELECT MAX(server_seq) AS seq FROM ai_sessions").single;
    return max(row['seq'] as int? ?? 0,
        getPreferenceGroup('_ai_history_meta')?['serverSeq'] as int? ?? 0);
  }

  Map<String, dynamic> getAiHistoryBundle({bool web = false}) {
    final rows = db.select(
      'SELECT payload_json, server_seq FROM ai_sessions WHERE is_deleted = 0 ORDER BY server_seq DESC',
    );
    final conversations = <dynamic>[];
    for (final r in rows) {
      final original = jsonDecode(r['payload_json'] as String) as Document;
      if (web) {
        conversations
            .add(ConversationCodec.web(original, r['server_seq'] as int));
      } else {
        final data = ConversationCodec.forClient(original);
        conversations.add({
          for (final e in data.entries)
            if (!{'contextSummary', '_webMeta', '_memoryAnchors', 'skillId', 'scope'}
                .contains(e.key))
              e.key: e.value
        });
      }
    }
    final meta = getPreferenceGroup('_ai_history_meta');
    final metaPayload =
        (meta?['payload'] as Map?)?.cast<String, dynamic>() ?? const {};
    return {
      'schemaVersion': syncV2SchemaVersion,
      'revision': historyRevision,
      'conversations': conversations,
      'tombstones': metaPayload['tombstones'] ?? const <String, dynamic>{},
      if (metaPayload['deletedMessages'] != null)
        'deletedMessages': metaPayload['deletedMessages'],
      if (metaPayload['ordinaryClears'] != null)
        'ordinaryClears': metaPayload['ordinaryClears'],
    };
  }

  int putAiHistoryBundleInTxn({
    required Map<String, dynamic> bundle,
    required String sourceDevice,
    bool Function(String id)? isReplying,
  }) {
    // A native upload contains the whole library. Unchanged rows may pass
    // through, but any actual mutation of a live turn conflicts atomically.
    // The device keeps its local edits until a later merge succeeds.
    void checkWritable(String id) {
      if (isReplying?.call(id) == true) throw const ConversationConflict();
    }

    if (bundle['baseRevision'] != historyRevision)
      throw const ConversationConflict();
    final seq = _recordChange(
      entityType: 'ai_history',
      entityKey: 'bundle',
      sourceDevice: sourceDevice,
    );
    final hlc = nextServerHlc(nodeId: sourceDevice);
    final conversations = bundle['conversations'] as List? ?? const [];
    final meta = getPreferenceGroup('_ai_history_meta')?['payload'] as Map?;
    final tombstones = <String, dynamic>{
      ...?(meta?['tombstones'] as Map?)?.cast<String, dynamic>(),
      ...?(bundle['tombstones'] as Map?)?.cast<String, dynamic>(),
    };
    Map<String, List<String>> versionUnion(String name) {
      final sets = <String, Set<String>>{};
      for (final source in [meta?[name], bundle[name]]) {
        if (source == null) continue;
        if (source is! Map) throw const ConversationConflict();
        for (final e in source.entries) {
          if (e.value is! List || !(e.value as List).every((v) => v is String))
            throw const ConversationConflict();
          (sets[e.key] ??= <String>{}).addAll(List<String>.from(e.value));
        }
      }
      return {for (final e in sets.entries) e.key: e.value.toList()..sort()};
    }

    final deleted = versionUnion('deletedMessages');
    final cleared = versionUnion('ordinaryClears');
    final keepIds = <String>{};
    for (final raw in conversations) {
      if (raw is! Map) continue;
      var map = Document.from(raw)..remove('_memoryAnchors');
      final id = map['id']?.toString() ?? '';
      if (id.isEmpty || tombstones.containsKey(id)) continue;
      if (map['updatedAt'] is! int || map['messages'] is! List)
        throw const ConversationConflict();
      final previous = db.select(
          'SELECT payload_json,is_deleted FROM ai_sessions WHERE session_id=?',
          [id]);
      if (previous.isNotEmpty) {
        if (previous.single['is_deleted'] == 1) continue;
        final existing =
            jsonDecode(previous.single['payload_json'] as String) as Document;
        map = ConversationCodec.mergeNative(existing, map);
        if (const DeepCollectionEquality().equals(existing, map)) {
          keepIds.add(id);
          continue;
        }
      }
      checkWritable(id);
      keepIds.add(id);
      db.execute(
        '''
        INSERT OR REPLACE INTO ai_sessions
          (session_id, book_key, title, pinned, archived, payload_json, hlc, is_deleted, server_seq)
        VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
        ''',
        [
          id,
          map['bookKey']?.toString(),
          map['customTitle']?.toString() ??
              map['generatedTitle']?.toString() ??
              map['title']?.toString() ??
              '',
          map['pinned'] == true ? 1 : 0,
          map['archived'] == true ? 1 : 0,
          jsonEncode(map),
          hlc.encode(),
          seq,
        ],
      );
    }
    for (final id in tombstones.keys) {
      checkWritable(id);
      forgetWebSessionInTxn(id);
      db.execute(
        'UPDATE ai_sessions SET is_deleted = 1, server_seq = ? WHERE session_id = ?',
        [seq, id],
      );
    }
    final requested = bundle['ordinaryClears'] as Map? ?? const {};
    for (final id in requested.keys) {
      if (keepIds.contains(id) || tombstones.containsKey(id)) continue;
      final rows = db.select(
        'SELECT payload_json FROM ai_sessions WHERE session_id=? AND pinned=0 AND archived=0 AND is_deleted=0',
        [id],
      );
      if (rows.isEmpty) continue;
      final current =
          jsonDecode(rows.single['payload_json'] as String) as Document;
      final version = ConversationCodec.cleanupVersion(current);
      if ((requested[id] as List).contains(version)) {
        checkWritable(id);
        db.execute('DELETE FROM ai_sessions WHERE session_id=?', [id]);
        forgetWebSessionInTxn(id);
      }
    }
    upsertPreferenceInTxn(
      prefGroup: '_ai_history_meta',
      payload: {
        'tombstones': tombstones,
        if (deleted.isNotEmpty) 'deletedMessages': deleted,
        if (cleared.isNotEmpty) 'ordinaryClears': cleared,
      },
      hlc: hlc,
      sourceDevice: sourceDevice,
    );
    return seq;
  }

  Map<String, dynamic> getReadingDataRecords(String kind) {
    final rows = db.select(
      'SELECT item_key, payload_json FROM reading_data_items WHERE kind = ?',
      [kind],
    );
    final records = <String, dynamic>{};
    for (final r in rows) {
      try {
        records[r['item_key'] as String] =
            jsonDecode(r['payload_json'] as String);
      } catch (_) {}
    }
    return {
      'version': 1,
      'kind': kind,
      'records': records,
    };
  }

  int putReadingDataRecordsInTxn({
    required String kind,
    required Map<String, dynamic> incomingRecords,
    required String sourceDevice,
  }) {
    if (ReadingRecord.kinds.contains(kind)) {
      for (final entry in incomingRecords.entries) {
        try {
          final versions = ThoughtVersions.fromJson(entry.value as Map);
          if (versions.heads.isEmpty) throw const FormatException();
          for (final raw in versions.heads.values) {
            ReadingRecord.validate(kind, entry.key, raw, longCatalog: true);
          }
        } on Object {
          throw const InvalidReadingRecord();
        }
      }
    }
    final seq = _recordChange(
      entityType: 'reading_data',
      entityKey: kind,
      sourceDevice: sourceDevice,
    );
    final hlc = nextServerHlc(nodeId: sourceDevice);
    for (final entry in incomingRecords.entries) {
      final itemKey = entry.key;
      final incomingRaw = entry.value;
      if (incomingRaw is! Map) continue;
      ThoughtVersions merged;
      try {
        final incVersions = ThoughtVersions.fromJson(incomingRaw);
        final existingRows = db.select(
          'SELECT payload_json FROM reading_data_items WHERE kind = ? AND item_key = ?',
          [kind, itemKey],
        );
        if (existingRows.isNotEmpty) {
          final existingVersions = ThoughtVersions.fromJson(
            jsonDecode(existingRows.first['payload_json'] as String) as Map,
          );
          merged = existingVersions.merge(incVersions);
        } else {
          merged = incVersions;
        }
      } catch (_) {
        continue;
      }
      db.execute(
        '''
        INSERT OR REPLACE INTO reading_data_items
          (kind, item_key, payload_json, hlc, is_deleted, server_seq)
        VALUES (?, ?, ?, ?, ?, ?)
        ''',
        [
          kind,
          itemKey,
          jsonEncode(merged.toJson()),
          hlc.encode(),
          merged.deleted ? 1 : 0,
          seq,
        ],
      );
    }
    return seq;
  }

  // ---- Hot Backup (VACUUM INTO) ----

  Future<File> createHotBackup(String backupsDir) async {
    Directory(backupsDir).createSync(recursive: true);
    final ts = DateTime.now()
        .toUtc()
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final targetPath = p.join(backupsDir, 'anx_cloud_$ts.db');
    final completer = Completer<void>();
    _writeTail = _writeTail.then((_) async {
      try {
        writeHotSnapshot(db, targetPath);
        completer.complete();
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    await completer.future;
    return File(targetPath);
  }

  // The HTTP service runs this on a separate WAL reader. Cold backups and
  // command-line snapshots use the same restore and credential safeguards.
  static void writeHotSnapshot(Database source, String targetPath,
      {String? managedName}) {
    source.execute('VACUUM INTO ?', [targetPath]);
    // Every backup is a different incarnation when opened. Existing
    // sessions and device tokens must never resume against an older copy.
    final copy = sqlite3.open(targetPath);
    try {
      copy.execute('BEGIN IMMEDIATE');
      copy.execute("UPDATE server_meta SET value=? WHERE key='generation'",
          [_uuid.v4()]);
      copy.execute(
          "INSERT OR REPLACE INTO server_meta(key,value) VALUES ('pending_restore','1')");
      copy.execute("DELETE FROM server_meta WHERE key='hot_backup_name'");
      if (managedName != null) {
        copy.execute(
            "INSERT INTO server_meta(key,value) VALUES ('hot_backup_name',?)",
            [managedName]);
      }
      copy.execute('DELETE FROM web_sessions');
      // Staging files and upload receipts belong to the live generation.
      copy.execute('DELETE FROM uploads');
      copy.execute('UPDATE devices SET revoked_at_ms = ?',
          [DateTime.now().millisecondsSinceEpoch]);
      copy.execute('COMMIT');
      copy.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      copy.dispose();
    }
  }

  void close() {
    db.dispose();
  }
}
