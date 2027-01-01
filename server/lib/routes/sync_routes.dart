import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../services/preference_policy.dart';
import '../events/event_bus.dart';
import '../import/text_source.dart' show matchesTextSource;
import '../storage/blob_store.dart';
import 'api_helpers.dart';
import 'upload_body.dart';

/// Incremental sync & content-addressed blob endpoints for native clients
/// (Android / Windows) and cross-device push/pull verification.
class SyncRoutes {
  SyncRoutes({
    required this.db,
    required this.blobStore,
    required this.eventBus,
    required this.isReplying,
  });

  final CloudDatabase db;
  final BlobStore blobStore;
  final CloudEventBus eventBus;
  final bool Function(String id) isReplying;

  Router get router {
    final r = Router();
    r.get('/api/sync/status', _status);
    r.get('/api/sync/pull', _pull);
    r.post('/api/sync/push', _push);
    r.post('/api/sync/progress', _progress);
    r.post('/api/sync/copy-book', _copyBook);
    r.get('/api/sync/ai-history', _getAiHistory);
    r.put('/api/sync/ai-history', _putAiHistory);
    r.get('/api/sync/reading-data/<kind>', _getReadingData);
    r.put('/api/sync/reading-data/<kind>', _putReadingData);
    r.get('/api/sync/preferences/<group>', _getPreferenceGroup);
    r.put('/api/sync/preferences/<group>', _putPreferenceGroup);
    r.post('/api/blobs/check', _checkBlobs);
    r.add('HEAD', '/api/blobs/<sha256>', _headBlob);
    r.get('/api/blobs/<sha256>', _getBlob);
    r.put('/api/blobs/<sha256>', putBlob);
    return r;
  }

  Response _status(Request req) => jsonOk({
        'libraryId': db.libraryId,
        'latestSeq': db.latestSeq,
        'serverTimeMs': DateTime.now().millisecondsSinceEpoch,
        'protocolVersion': 1,
      });

  Response _pull(Request req) {
    final since = int.tryParse(req.url.queryParameters['since'] ?? '0') ?? 0;
    final limit =
        int.tryParse(req.url.queryParameters['limit'] ?? '500') ?? 500;
    return jsonOk(db.pullChanges(since: since < 0 ? 0 : since, limit: limit));
  }

  // A page turn after a successful reconciliation must not resend a
  // synopsis, a cover or the entire conversation history. Older clients
  // continue to use push/pull. A mixed change log falls back without writing.
  Future<Response> _progress(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } on FormatException {
      return jsonError(400, 'invalid_json', 'Expected a progress document.');
    }
    final since = body['since'];
    final key = body['bookKey'];
    final position = body['lastReadPosition'];
    final fraction = body['readingPercentage'];
    final base = body['base'];
    final readAt = body['progressUpdateTimeIso'];
    final recent =
        SyncBookRecord.absoluteTime(body['lastReadAtIso']?.toString());
    final visitKey = body['visitBookKey'];
    final visitAt = SyncBookRecord.absoluteTime(body['visitAt']?.toString());
    if (since is! int ||
        visitKey != null && (visitKey is! String || visitKey.isEmpty || visitAt == null) ||
        key != null &&
            (key is! String ||
                key.isEmpty ||
                position is! String ||
                fraction is! num ||
                !fraction.isFinite ||
                fraction < 0 ||
                fraction > 1 ||
                base is! String ||
                readAt is! String ||
                DateTime.tryParse(readAt) == null)) {
      return jsonError(400, 'invalid_progress', 'Invalid progress update.');
    }
    final changes = <Map<String, dynamic>>[];
    final reply = await db.writeTxn(() {
      final records = db.progressSinceInTxn(since, key as String?, visitKey: visitKey as String?);
      if (records == null) return {'retry': true};
      if (key != null) {
        final current = records[key]!;
        // A retry after a lost response must not advance the clock twice.
        // Neither clock skew nor a higher percentage overrides a peer edit.
        // Return that position for the client's existing jump/undo notice.
        final differs = current.lastReadPosition != position ||
            current.readingPercentage != fraction;
        final matches = current.progressHlc.encode() == base;
        if (!matches &&
            differs &&
            current.progressHlc.nodeId == principal.deviceId) {
          // A delayed request from our own device may have been overtaken
          // after an uncertain commit. Re-read the live database and use
          // the normal HLC merge instead of stamping an old page as new.
          return {'retry': true};
        }
        var next = current;
        if (matches && differs) {
          next = current.copyWith(
            lastReadPosition: position as String,
            readingPercentage: (fraction as num).toDouble(),
            progressUpdateTimeIso: readAt as String,
            progressHlc: db.nextServerHlc(
              nodeId: principal.deviceId,
              observe: current.progressHlc,
            ),
          );
        }
        // Merge a visit independently even when the location was overtaken.
        // Never allow a delayed open to re-submit the location it restored.
        if (recent != null) {
          next = next.copyWith(
              lastReadAtIso: SyncBookRecord.latestReadAt(
                  current.lastReadAtIso, recent.toIso8601String()));
        }
        if (!next.contentEquals(current)) {
          final (saved, _, _) = db.upsertMergedBookInTxn(next,
              sourceDevice: principal.deviceId,
              onChange: changes.add);
          records[saved.bookKey] = saved;
        }
      }
      if (visitKey != null) {
        final current = records[visitKey]!;
        final when = SyncBookRecord.latestReadAt(current.lastReadAtIso, visitAt!.toIso8601String());
        if (when != current.lastReadAtIso) {
          final (saved, _, _) = db.upsertMergedBookInTxn(
              current.copyWith(lastReadAtIso: when),
              sourceDevice: principal.deviceId, onChange: changes.add);
          records[saved.bookKey] = saved;
        }
      }
      return {
        'libraryId': db.libraryId,
        'seq': db.latestSeq,
        'pushed': changes.isNotEmpty,
        'progress': [
          for (final b in records.values)
            {
              'bookKey': b.bookKey,
              'lastReadPosition': b.lastReadPosition,
              'readingPercentage': b.readingPercentage,
              'progressUpdateTimeIso': b.progressUpdateTimeIso,
              if (b.lastReadAtIso != null) 'lastReadAtIso': b.lastReadAtIso,
              'progressHlc': b.progressHlc.encode(),
            }
        ]
      };
    });
    if (changes.isNotEmpty) {
      eventBus.publish(CloudSyncEvent(
        seq: reply['seq'] as int,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: changes,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    return jsonOk(reply);
  }

  // The ordinary push route deliberately merges offline changes. Explicit
  // copies must instead leave a matching edition, including trash, untouched.
  Future<Response> _copyBook(Request req) async {
    final device = requirePrincipal(req).deviceId;
    late final SyncBookRecord book;
    late final List<SyncNoteRecord> notes;
    late final List<ReadingTimeCounterRecord> times;
    late final String digest;
    String? cover;
    try {
      final body = await readJsonBody(req);
      final raw = (body['books'] as List).single as Map<String, dynamic>;
      book = SyncBookRecord.fromJson(raw);
      digest = raw['fileSha256'] as String;
      cover = raw['coverSha256'] as String?;
      notes = [
        for (final n in body['notes'] as List? ?? const [])
          SyncNoteRecord.fromJson(n)
      ];
      times = [
        for (final t in body['readingTimeCounters'] as List? ?? const [])
          ReadingTimeCounterRecord.fromJson(t)
      ];
      if (book.isDeleted ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(book.fileMd5 ?? '') ||
          book.bookKey !=
              SyncKeyBuilder.bookKey(
                  fileMd5: book.fileMd5, filePath: book.filePath) ||
          book.groupKey != 'group:root' ||
          notes.any((n) =>
              n.bookKey != book.bookKey ||
              n.isDeleted ||
              n.noteKey !=
                  SyncKeyBuilder.noteKey(
                      bookKey: book.bookKey,
                      type: n.type,
                      cfi: n.cfi,
                      createTimeIso: n.createTimeIso,
                      content: n.content)) ||
          times.any((t) =>
              t.bookKey != book.bookKey ||
              t.seconds <= 0 ||
              t.deviceId != device) ||
          book.coverPath.isEmpty != (cover == null)) {
        throw const FormatException();
      }
    } on Object {
      return jsonError(400, 'invalid_copy',
          'Expected one selected edition and its reading records.');
    }
    for (final (sha, folder, path) in [
      (digest, 'file', book.filePath),
      if (cover != null) (cover, 'cover', book.coverPath)
    ]) {
      final row = db.getBlobBySha256(sha);
      if (row == null ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(sha) ||
          !RegExp('^$folder/$sha' + r'\.[a-z0-9]{1,8}(?:\.zip)?$')
              .hasMatch(path)) {
        return jsonError(
            409, 'missing_blob', 'Upload the selected files first.');
      }
      final file = File(blobStore.absolutePath(row['rel_path'] as String));
      if (!await file.exists() ||
          await file.length() == 0 ||
          (await sha256.bind(file.openRead()).first).toString() != sha ||
          folder == 'file' &&
              row['md5'] != book.fileMd5 &&
              !matchesTextSource(file, book.fileMd5!)) {
        return jsonError(409, 'wrong_edition', 'Cannot verify this edition.');
      }
    }
    final seq = await db.writeTxn(() {
      if (db.db.select(
          'SELECT 1 FROM books WHERE book_key=? OR file_md5=? OR file_sha256=? LIMIT 1',
          [book.bookKey, book.fileMd5, digest]).isNotEmpty) return null;
      db.upsertMergedBookInTxn(book,
          sourceDevice: device, fileSha256: digest, coverSha256: cover);
      for (final note in notes) {
        db.upsertMergedNoteInTxn(note, sourceDevice: device);
      }
      for (final time in times) {
        db.upsertReadingCounterInTxn(time, sourceDevice: device);
      }
      return db.latestSeq;
    });
    if (seq != null) _notify(req, seq, 'sync.updated');
    return jsonOk({'copied': seq != null}, status: seq == null ? 200 : 201);
  }

  // Check a native delta as a unit. A folder and its first books may all be
  // new. An existing name on a different shelf must never capture those books.
  Response? _folderConflict(
    Map<String, dynamic> body,
    Map<String, SyncGroupRecord> retained,
    Map<String, String> staleMoves,
  ) {
    final groups = body['groups'] as List? ?? const [];
    final books = body['books'] as List? ?? const [];
    late final existing = {
      for (final g in db.listGroups(includeDeleted: true)) g.groupKey: g,
    };
    final incoming = <String, SyncGroupRecord>{};
    final replacing = <String>{};
    final mustLeave = <String>{};
    final staleSources = <String>{};
    for (final raw in groups.whereType<Map>()) {
      final g = SyncGroupRecord.fromJson(Map<String, dynamic>.from(raw));
      if (g.groupKey == 'group:root') continue;
      if (incoming.containsKey(g.groupKey)) {
        return jsonError(409, 'duplicate_folder', 'Duplicate folder keys.');
      }
      incoming[g.groupKey] = g;
      final old = existing[g.groupKey];
      if (old == null) continue;
      final different = old.differentCreation(g.createTimeIso);
      if (g.isDeleted) {
        // A rename also sends a deletion of the original name. Resolve a
        // stale source before moving any books, including moves to the root.
        if (!old.isDeleted &&
            (different ||
                old.differentCreation(raw['baseGroupCreated']?.toString()))) {
          retained[g.groupKey] = old;
          staleSources.add(g.groupKey);
        }
        continue;
      }
      final basedOnOldFolder = raw['baseGroupHlc'] != null &&
          raw['baseGroupCreated'] == g.createTimeIso;
      if (basedOnOldFolder && (old.isDeleted || different)) {
        // A late edit to a removed folder cannot rename, reorder or revive
        // another folder which has since acquired the same key.
        retained[g.groupKey] = old;
        continue;
      }
      if (old.isDeleted) continue;
      final replacesKnownFolder = different &&
          g.hlc > old.hlc &&
          FolderOrder.shelves.contains(g.shelf) &&
          raw['baseGroupHlc'] == old.hlc.encode() &&
          raw['baseGroupCreated'] == old.createTimeIso &&
          raw['baseShelf'] == old.shelf &&
          _knowsMembers(g, raw['baseGroupMembers'], mustLeave);
      if (replacesKnownFolder) replacing.add(g.groupKey);
      if ((raw['newGroup'] == true && old.createTimeIso != g.createTimeIso) ||
          (different && !replacesKnownFolder) ||
          (!different &&
              old.shelf != null &&
              g.shelf != null &&
              old.shelf != g.shelf)) {
        return jsonOk({
          'error': 'duplicate_folder_${old.shelf ?? "unassigned"}',
          'message': 'Folder name conflict. Review the local folder.',
          'name': old.name,
        }, status: 409);
      }
      if (!different &&
          (old.shelf == 'mixed' || old.shelfOrders != null) &&
          g.shelfOrders == null &&
          g.manualOrder != null &&
          old.manualOrder != g.manualOrder) {
        return jsonError(409, 'wrong_shelf', 'Check folder membership.');
      }
    }
    for (final raw in books.whereType<Map>()) {
      final to = raw['groupKey']?.toString() ?? 'group:root';
      final key = raw['bookKey'] as String;
      if (staleSources.isEmpty &&
          !mustLeave.contains(key) &&
          (to == 'group:root' ||
              (raw['isDeleted'] == true && !replacing.contains(to)))) {
        continue;
      }
      final row = db.db.select(
          'SELECT group_key, format, meta_hlc FROM books WHERE book_key=?',
          [key]).firstOrNull;
      if (row != null &&
          (row['group_key'] == to ||
              HlcTimestamp.parse(raw['metaHlc']?.toString()) <=
                  HlcTimestamp.parse(row['meta_hlc'] as String))) {
        continue;
      }
      if (row != null && staleSources.contains(row['group_key'])) {
        staleMoves[key] = row['group_key'] as String;
        continue;
      }
      if (to == 'group:root') {
        mustLeave.remove(key);
        continue;
      }
      if (raw['isDeleted'] == true &&
          !mustLeave.contains(key) &&
          !replacing.contains(to)) {
        continue;
      }
      final next = incoming[to], current = existing[to];
      final old = current?.isDeleted == true ? null : current;
      if (current != null &&
          (retained.containsKey(to) ||
              (next == null &&
                  raw['groupCreateTimeIso'] != null &&
                  (current.isDeleted ||
                      current.differentCreation(
                          raw['groupCreateTimeIso']?.toString()))))) {
        // Keep a book's last confirmed placement, or use the root for a new
        // local book, rather than adding it to a different generation.
        staleMoves[key] = row?['group_key'] as String? ?? 'group:root';
        retained[to] = current;
        continue;
      }
      mustLeave.remove(key);
      // A legacy full snapshot may legitimately contain a mixed group.
      if (next != null &&
          !next.isDeleted &&
          old == null &&
          next.shelf == null) {
        continue;
      }
      final owner =
          replacing.contains(to) ? next?.shelf : old?.shelf ?? next?.shelf;
      final format = row?['format'] as String? ??
          CloudDatabase.inferFormat(raw['filePath']?.toString() ?? '');
      if (next?.isDeleted == true ||
          !FolderOrder.accepts(owner, FolderOrder.shelfOf(format))) {
        return jsonError(409, 'wrong_shelf', 'Check folder membership.');
      }
    }
    if (mustLeave.isNotEmpty) {
      return jsonError(409, 'group_changed', 'Check folder membership.');
    }
    return null;
  }

  // The same key can be reused for a different shelf only if the caller
  // knew every member and all incompatible members actually move away.
  bool _knowsMembers(
      SyncGroupRecord next, Object? base, Set<String> mustLeave) {
    if (base is! List) return false;
    final known = base.toSet();
    for (final row in db.db.select(
        'SELECT book_key, format FROM books WHERE group_key=?',
        [next.groupKey])) {
      final key = row['book_key'] as String;
      if (!known.contains(key)) return false;
      if (!FolderOrder.accepts(
          next.shelf, FolderOrder.shelfOf(row['format'] as String))) {
        mustLeave.add(key);
      }
    }
    return true;
  }

  // The key is derived from the name, so a deletion can refer to a
  // different folder or a failed local claim. Even an unchanged group HLC
  // does not imply the folder is empty: a peer may have moved a book into it.
  bool _retainFolder(SyncGroupRecord current, SyncGroupRecord deleted, Map raw) {
    if (raw.containsKey('baseGroupHlc')) {
      final base = raw['baseGroupHlc'];
      if (base == null ||
          (base != current.hlc.encode() && raw['baseShelf'] != current.shelf)) {
        return true;
      }
    }
    if (current.hlc >= deleted.hlc ||
        current.differentCreation(deleted.createTimeIso) ||
        (current.shelf != null &&
            deleted.shelf != null &&
            current.shelf != deleted.shelf)) {
      return true;
    }
    return db.db.select('''
      SELECT 1 FROM books WHERE group_key=?
      UNION ALL SELECT 1 FROM groups WHERE parent_key=? AND is_deleted=0
      LIMIT 1
    ''', [current.groupKey, current.groupKey]).isNotEmpty;
  }

  Future<Response> _push(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }

    for (final raw in body['books'] as List? ?? const []) {
      if (raw is! Map) continue;
      final sha = raw['fileSha256']?.toString();
      if (sha != null && sha.isNotEmpty) {
        final blob = db.getBlobBySha256(sha);
        final key = raw['bookKey']?.toString() ?? '';
        if (blob != null &&
            !_matchesBook(
                key,
                raw['fileMd5']?.toString(),
                blob['md5'] as String,
                File(blobStore.absolutePath(blob['rel_path'] as String)))) {
          return jsonError(
              409, 'wrong_edition', 'Cannot bind a different edition.');
        }
      }
      for (final field in ['fileSha256', 'coverSha256']) {
        final sha = raw[field]?.toString();
        if (sha != null && sha.isNotEmpty && db.getBlobBySha256(sha) == null) {
          return jsonError(
              409, 'missing_blob', 'Upload the file before binding it.');
        }
      }
    }
    final idempotencyKey = body['idempotencyKey']?.toString().trim();
    Response? folderConflict;

    final outcome = await db.writeTxn(() {
      if (idempotencyKey != null && idempotencyKey.isNotEmpty) {
        final seen = db.db.select(
          'SELECT response_json FROM push_idempotency WHERE idempotency_key = ?',
          [idempotencyKey],
        );
        if (seen.isNotEmpty) {
          return (
            cachedJson: seen.first['response_json'] as String,
            outcome: null as SyncPushOutcome?,
          );
        }
      }

      final retainedGroups = <String, SyncGroupRecord>{};
      final staleMoves = <String, String>{};
      folderConflict = _folderConflict(body, retainedGroups, staleMoves);
      if (folderConflict != null) {
        return (cachedJson: null as String?, outcome: null as SyncPushOutcome?);
      }
      // Check the whole reviewed batch before any mutation in this transaction.
      for (final raw in body['books'] as List? ?? const []) {
        if (raw is! Map || !raw.containsKey('baseDeleteHlc')) continue;
        final row = db.getBook(raw['bookKey']?.toString() ?? '');
        if (row == null ||
            !row.record.isDeleted ||
            row.record.deleteHlc.encode() != raw['baseDeleteHlc']) {
          return (
            cachedJson: null as String?,
            outcome: null as SyncPushOutcome?
          );
        }
      }

      final prevSeq = db.latestSeq;
      var changedBooks = 0;
      var changedNotes = 0;
      var changedOthers = 0;
      final mergedBooks = <SyncBookRecord>[];
      final mergedNotes = <SyncNoteRecord>[];
      final groupDeletes = <(SyncGroupRecord, Map)>[];
      final events = <Map<String, dynamic>>[];

      for (final raw in (body['groups'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncGroupRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        if (retainedGroups.containsKey(rec.groupKey)) continue;
        if (rec.isDeleted) {
          if (rec.groupKey != 'group:root') groupDeletes.add((rec, raw));
          continue;
        }
        final (_, changed, _) = db.upsertMergedGroupInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) changedOthers++;
      }

      for (final raw in (body['tags'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncTagRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed, _) = db.upsertMergedTagInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) changedOthers++;
      }

      for (final raw in (body['themes'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncThemeRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed, _) = db.upsertMergedThemeInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) changedOthers++;
      }

      for (final raw in (body['books'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final map = raw.map((k, v) => MapEntry(k.toString(), v));
        final rec = SyncBookRecord.fromJson(map);
        final previousGroup = staleMoves[rec.bookKey];
        final (merged, changed, _) = db.upsertMergedBookInTxn(
          previousGroup == null
              ? rec
              : rec.copyWith(
                  groupKey: previousGroup,
                  metaHlc: db.nextServerHlc(observe: rec.metaHlc)),
          sourceDevice: principal.deviceId,
          fileSha256: map['fileSha256']?.toString(),
          coverSha256: map['coverSha256']?.toString(),
          formatOverride: map['format']?.toString(),
          baseProgressHlc: map['baseProgressHlc']?.toString(),
          deviceReimportBase: map['reimportAfter']?.toString() ?? '',
          onChange: events.add,
        );
        if (jsonEncode(merged.toJson()) != jsonEncode(rec.toJson())) {
          mergedBooks.add(merged);
        }
        if (changed) changedBooks++;
      }

      if (groupDeletes.isNotEmpty) {
        final active = {for (final g in db.listGroups()) g.groupKey: g};
        for (final (deleted, raw) in groupDeletes) {
          final current = active[deleted.groupKey];
          // Don't create an orphan tombstone for a folder abandoned offline.
          if (current == null && raw.containsKey('baseGroupHlc')) continue;
          if (current != null && _retainFolder(current, deleted, raw)) {
            retainedGroups[current.groupKey] = current;
            continue;
          }
          final (_, changed, _) = db.upsertMergedGroupInTxn(
            deleted,
            sourceDevice: principal.deviceId,
          );
          if (changed) changedOthers++;
        }
      }

      for (final raw in (body['bookTags'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncBookTagRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed, _) = db.upsertMergedBookTagInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) changedOthers++;
      }

      for (final raw in (body['notes'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncNoteRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (merged, changed, _) = db.upsertMergedNoteInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (jsonEncode(merged.toJson()) != jsonEncode(rec.toJson())) {
          mergedNotes.add(merged);
        }
        if (changed) {
          changedNotes++;
          events.add({
            'type': 'note.updated',
            'bookKey': merged.bookKey,
            'noteKey': merged.noteKey,
            'isDeleted': merged.isDeleted,
            'hasConflict': merged.versions?.pending == true,
          });
        }
      }

      final otherEntitiesChanged = changedOthers > 0;
      final timeBooks = <String>{};
      for (final raw in (body['readingTimeCounters'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = ReadingTimeCounterRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed) = db.upsertReadingCounterInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) {
          changedOthers++;
          timeBooks.add(rec.bookKey);
        }
      }

      for (final raw in (body['readingTimeCleared'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = ReadingTimeClearedRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed) = db.upsertReadingClearedInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) {
          changedOthers++;
          timeBooks.add(rec.bookKey);
        }
      }

      if (otherEntitiesChanged) events.add({'type': 'sync.updated'});
      final timeTotals = db.bookReadingTotals(timeBooks);
      for (final key in timeBooks) {
        events.add({
          'type': 'reading_time.updated',
          'bookKey': key,
          'totalReadingSeconds': timeTotals[key] ?? 0,
        });
      }
      final result = SyncPushOutcome(
        prevSeq: prevSeq,
        appliedSeq: db.latestSeq,
        libraryId: db.libraryId,
        changedBooks: changedBooks,
        changedNotes: changedNotes,
        changedOthers: changedOthers,
        mergedBooks: mergedBooks,
        mergedNotes: mergedNotes,
        retainedGroups: retainedGroups.values.toList(),
        events: events,
      );

      if (idempotencyKey != null && idempotencyKey.isNotEmpty) {
        db.db.execute(
          '''
          INSERT OR REPLACE INTO push_idempotency(idempotency_key, device_id, response_json, created_at_ms)
          VALUES (?, ?, ?, ?)
          ''',
          [
            idempotencyKey,
            principal.deviceId,
            jsonEncode(result.toJson()),
            DateTime.now().millisecondsSinceEpoch,
          ],
        );
      }

      return (cachedJson: null as String?, outcome: result);
    });

    if (outcome.cachedJson != null) {
      return Response.ok(
        outcome.cachedJson,
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'private, no-store',
        },
      );
    }

    if (folderConflict != null) return folderConflict!;
    if (outcome.outcome == null) {
      return jsonError(409, 'deletion_changed', 'Review the latest deletion.');
    }
    final res = outcome.outcome!;
    if (res.changedBooks > 0 || res.changedNotes > 0 || res.changedOthers > 0) {
      eventBus.publish(
        CloudSyncEvent(
          seq: res.appliedSeq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: res.events.isNotEmpty
              ? res.events
              : [
                  {'type': 'sync.updated'},
                ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    return jsonOk(res.toJson());
  }

  Future<Response> _checkBlobs(Request req) async {
    final body = await readJsonBody(req);
    // Releasing the last local copy needs a stronger check than dedup.
    // Verify the live association and the stored bytes, then recheck the
    // association in case it changed during the asynchronous file scan.
    if (body.containsKey('verifyBook')) {
      final key = body['verifyBook'];
      final digest = body['sha256'];
      if (key is! String ||
          digest is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        return jsonError(
            400, 'invalid_verification', 'Book and digest required.');
      }
      bool bound() {
        final row = db.getBook(key);
        return row != null && !row.record.isDeleted && row.fileSha256 == digest;
      }

      final blob = db.getBlobBySha256(digest);
      if (blob == null || !bound()) return jsonOk({'verified': false});
      final file = File(blobStore.absolutePath(blob['rel_path'] as String));
      if (!await file.exists()) return jsonOk({'verified': false});
      final actual = (await sha256.bind(file.openRead()).first).toString();
      return jsonOk({'verified': actual == digest && bound()});
    }
    final shaList = (body['sha256s'] as List? ?? const [])
        .map((e) => e.toString().toLowerCase())
        .toList();
    final md5List = (body['md5s'] as List? ?? const [])
        .map((e) => e.toString().toLowerCase())
        .toList();

    final presentSha = <String>[];
    final byMd5 = <String, String>{};

    for (final sha in shaList) {
      if (db.getBlobBySha256(sha) != null) presentSha.add(sha);
    }
    for (final m in md5List) {
      final found = db.getBlobByMd5(m);
      if (found != null) byMd5[m] = found['sha256'] as String;
    }

    return jsonOk({
      'presentSha256s': presentSha,
      'md5ToSha256': byMd5,
    });
  }

  Future<Response> _headBlob(Request req, String sha) => _getBlob(req, sha);

  Future<Response> _getBlob(Request req, String rawSha) async {
    final sha = decodePathParam(rawSha).toLowerCase();
    final blob = db.getBlobBySha256(sha);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Blob not found.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    return serveFileWithRange(
      req,
      file,
      mimeType: blob['mime_type'] as String,
      etag: sha,
    );
  }

  bool _matchesBook(String key, String? md5, String actual, File file) {
    final expected = key.startsWith('md5:') ? key.substring(4) : md5;
    if (expected == null || expected.isEmpty) return true;
    if (md5 != null && md5.isNotEmpty && md5 != expected) return false;
    return actual == expected || matchesTextSource(file, expected);
  }

  Future<Response> putBlob(Request req, String rawSha,
      {void Function(Map<String, dynamic>)? onCommitted}) async {
    final expectedSha = decodePathParam(rawSha).toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedSha)) {
      return jsonError(400, 'invalid_sha256', 'Expected 64-char hex SHA-256.');
    }
    final kind = req.url.queryParameters['kind'] ?? 'book';
    if (!const {'book', 'cover', 'font', 'bgimg', 'vector'}.contains(kind)) {
      return jsonError(400, 'invalid_blob_kind', 'Unexpected blob category.');
    }
    final bookKey = req.url.queryParameters['bookKey'];
    late final String fileName;
    UploadFailure? bindingError(File file, String digest) {
      if (bookKey == null || bookKey.isEmpty) return null;
      final book = db.getBook(bookKey)?.record;
      if (kind == 'book' &&
          (book == null ||
              book.isDeleted ||
              !_matchesBook(bookKey, book.fileMd5, digest, file))) {
        return const UploadFailure(
            409, 'wrong_edition', 'Cannot bind a different or deleted book.');
      }
      if (kind == 'cover' &&
          (book == null ||
              book.isDeleted ||
              book.coverPath.replaceAll('\\', '/') != 'cover/$fileName')) {
        return const UploadFailure(409, 'cover_changed',
            'The book cover has changed. Pull before retrying.');
      }
      return null;
    }

    final StoredBlob stored;
    try {
      fileName = uploadName(req.headers['x-filename'] ?? 'file.bin');
      stored = await blobStore.putStream(
        uploadBody(req),
        kind: kind,
        originalFileName: fileName,
        expectedSha256: expectedSha,
        beforePromote: (file, digest) {
          final failure = bindingError(file, digest);
          if (failure != null) throw failure;
        },
      );
    } on UploadFailure catch (e) {
      return e.response();
    } on FileSystemException {
      return jsonError(507, 'upload_write_failed', 'Cannot store this file.');
    } on IOException {
      return jsonError(400, 'upload_interrupted', 'Upload interrupted.');
    } on FormatException catch (e) {
      return jsonError(400, 'sha256_mismatch', e.message);
    }

    final principal = requirePrincipal(req);
    int? boundSeq, prevSeq;
    Map<String, dynamic> receipt() => {
          'sha256': stored.sha256,
          'md5': stored.md5,
          'sizeBytes': stored.sizeBytes,
          'mimeType': stored.mimeType,
          if (boundSeq != null) ...{
            'prevSeq': prevSeq,
            'appliedSeq': boundSeq,
          },
        };
    UploadFailure? changed;
    await db.writeTxn(() {
      prevSeq = db.latestSeq;
      // The book may have changed while comparing or promoting a blob.
      changed = bindingError(
          File(blobStore.absolutePath(stored.relPath)), stored.md5);
      if (changed != null) return;
      db.registerBlob(stored);
      if (bookKey != null && bookKey.isNotEmpty) {
        boundSeq = db.bindBookBlobInTxn(
          bookKey: bookKey,
          kind: kind,
          blob: stored,
          sourceDevice: principal.deviceId,
        );
      }
      onCommitted?.call(receipt());
    });

    if (changed != null) return changed!.response();
    if (boundSeq != null && bookKey != null && bookKey.isNotEmpty) {
      eventBus.publish(
        CloudSyncEvent(
          seq: boundSeq!,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'book.blob',
              'bookKey': bookKey,
              'kind': kind,
              'sha256': stored.sha256,
            },
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }

    return jsonOk(receipt(), status: 201);
  }

  Response _getAiHistory(Request req) => jsonOk(db.getAiHistoryBundle());

  void _notify(Request req, int seq, String type, {String? kind}) {
    final principal = requirePrincipal(req);
    eventBus.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': type, if (kind != null) 'kind': kind}
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
  }

  Future<Response> _putAiHistory(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final seq = await db.writeTxn(() => db.putAiHistoryBundleInTxn(
          bundle: body,
          isReplying: isReplying,
          sourceDevice: principal.deviceId,
        ));
    _notify(req, seq, 'ai.updated');
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }

  Response _getReadingData(Request req, String rawKind) {
    final kind = decodePathParam(rawKind);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind)) {
      return jsonError(400, 'invalid_kind', 'Invalid reading data kind.');
    }
    final bundle = db.getReadingDataRecords(kind);
    if (_legacyCatalog(req, kind)) {
      // Preserve whole registers. Filtering individual heads could hide a
      // conflict or turn an edit into a deletion on a legacy reader.
      (bundle['records'] as Map).removeWhere((id, raw) {
        final register = ThoughtVersions.fromJson(raw);
        return register.heads.values.any((text) => !_legacyHead(kind, id, text));
      });
    }
    return jsonOk(bundle);
  }

  bool _legacyCatalog(Request req, String kind) =>
      (kind == 'roles' || kind == 'skills') &&
      req.url.queryParameters['longCatalog'] != '1';

  bool _legacyHead(String kind, String id, String? raw) {
    try {
      ReadingRecord.validate(kind, id, raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<Response> _putReadingData(Request req, String rawKind) async {
    if (retiredReadingKinds.contains(decodePathParam(rawKind))) {
      return jsonError(410, 'retired_kind', 'This archive is read-only.');
    }
    final principal = requirePrincipal(req);
    final kind = decodePathParam(rawKind);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind)) {
      return jsonError(400, 'invalid_kind', 'Invalid reading data kind.');
    }
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final rawRecords = body['records'];
    if (rawRecords is! Map) {
      return jsonError(400, 'invalid_payload', 'Expected records map.');
    }
    final records = rawRecords.map((k, v) => MapEntry(k.toString(), v));
    final seq = await db.writeTxn(() {
      if (_legacyCatalog(req, kind)) {
        // A legacy device sends its entire snapshot, including the last
        // locally known short version of any now-hidden item. Ignore replays,
        // keep genuine concurrent edits for review, and reject any attempt
        // to supersede a revision that this client could not have read.
        final stored = db.getReadingDataRecords(kind)['records'] as Map;
        try {
          records.removeWhere((id, raw) {
            final incoming = ThoughtVersions.fromJson(raw);
            if (incoming.heads.values
                .any((text) => !_legacyHead(kind, id, text))) {
              throw const InvalidReadingRecord();
            }
            if (!stored.containsKey(id)) return false;
            final current = ThoughtVersions.fromJson(stored[id]);
            final merged = current.merge(incoming);
            for (final head in current.heads.entries) {
              if (!_legacyHead(kind, id, head.value) &&
                  merged.heads[head.key] != head.value) {
                throw const InvalidReadingRecord();
              }
            }
            return jsonEncode(current.toJson()) == jsonEncode(merged.toJson());
          });
        } on FormatException {
          throw const InvalidReadingRecord();
        } on TypeError {
          throw const InvalidReadingRecord();
        }
      }
      if (records.isEmpty) return db.latestSeq;
      return db.putReadingDataRecordsInTxn(
        kind: kind,
        incomingRecords: records,
        sourceDevice: principal.deviceId,
      );
    });
    if (records.isNotEmpty) {
      _notify(req, seq, 'reading_data.updated', kind: kind);
    }
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }

  Response _getPreferenceGroup(Request req, String rawGroup) {
    final group = decodePathParam(rawGroup);
    if (!PreferencePolicy.groups.contains(group)) {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final existing = db.getPreferenceGroup(group);
    if (existing == null) {
      return jsonOk(
          {'group': group, 'payload': <String, dynamic>{}, 'hlc': ''});
    }
    return jsonOk({
      ...existing,
      'payload': PreferencePolicy.filter(group, existing['payload'] as Map)
    });
  }

  Future<Response> _putPreferenceGroup(Request req, String rawGroup) async {
    final principal = requirePrincipal(req);
    final group = decodePathParam(rawGroup);
    if (!PreferencePolicy.groups.contains(group)) {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }
    final rawPayload = body['payload'];
    final payload = rawPayload is Map
        ? rawPayload.map((k, v) => MapEntry(k.toString(), v))
        : body;
    final incomingHlc = HlcTimestamp.parse(body['hlc']?.toString());
    final int seq;
    try {
      seq = await db.writeTxn(() {
        final hlc = incomingHlc.isZero
            ? db.nextServerHlc(nodeId: principal.deviceId)
            : incomingHlc;
        return db.upsertPreferenceInTxn(
          prefGroup: group,
          payload: PreferencePolicy.merge(group,
              db.getPreferenceGroup(group)?['payload'] as Map? ?? {}, payload),
          hlc: hlc,
          sourceDevice: principal.deviceId,
        );
      });
    } on FormatException {
      return jsonError(
          400, 'invalid_preference', 'Invalid preference history.');
    } on TypeError {
      return jsonError(
          400, 'invalid_preference', 'Invalid preference history.');
    }
    _notify(req, seq, 'preferences.updated');
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }
}
