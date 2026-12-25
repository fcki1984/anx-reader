import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../storage/blob_store.dart';
import 'api_helpers.dart';

/// Incremental sync & content-addressed blob endpoints for native clients
/// (Android / Windows) and cross-device push/pull verification.
class SyncRoutes {
  SyncRoutes({
    required this.db,
    required this.blobStore,
    required this.eventBus,
  });

  final CloudDatabase db;
  final BlobStore blobStore;
  final CloudEventBus eventBus;

  Router get router {
    final r = Router();
    r.get('/api/sync/status', _status);
    r.get('/api/sync/pull', _pull);
    r.post('/api/sync/push', _push);
    r.get('/api/sync/ai-history', _getAiHistory);
    r.put('/api/sync/ai-history', _putAiHistory);
    r.get('/api/sync/reading-data/<kind>', _getReadingData);
    r.put('/api/sync/reading-data/<kind>', _putReadingData);
    r.get('/api/sync/preferences/<group>', _getPreferenceGroup);
    r.put('/api/sync/preferences/<group>', _putPreferenceGroup);
    r.post('/api/blobs/check', _checkBlobs);
    r.add('HEAD', '/api/blobs/<sha256>', _headBlob);
    r.get('/api/blobs/<sha256>', _getBlob);
    r.put('/api/blobs/<sha256>', _putBlob);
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
    final limit = int.tryParse(req.url.queryParameters['limit'] ?? '500') ?? 500;
    return jsonOk(db.pullChanges(since: since < 0 ? 0 : since, limit: limit));
  }

  Future<Response> _push(Request req) async {
    final principal = requirePrincipal(req);
    final Map<String, dynamic> body;
    try {
      body = await readJsonBody(req);
    } catch (_) {
      return jsonError(400, 'invalid_json', 'Request body must be valid JSON.');
    }

    final idempotencyKey = body['idempotencyKey']?.toString().trim();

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

      final prevSeq = db.latestSeq;
      var changedBooks = 0;
      var changedNotes = 0;
      var changedOthers = 0;
      final mergedBooks = <SyncBookRecord>[];
      final mergedNotes = <SyncNoteRecord>[];
      final events = <Map<String, dynamic>>[];

      for (final raw in (body['groups'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = SyncGroupRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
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
        final (merged, changed, _) = db.upsertMergedBookInTxn(
          rec,
          sourceDevice: principal.deviceId,
          fileSha256: map['fileSha256']?.toString(),
          coverSha256: map['coverSha256']?.toString(),
          formatOverride: map['format']?.toString(),
        );
        if (jsonEncode(merged.toJson()) != jsonEncode(rec.toJson())) {
          mergedBooks.add(merged);
        }
        if (changed) {
          changedBooks++;
          events.add({
            'type': 'book.progress',
            'bookKey': merged.bookKey,
            'title': merged.title,
            'lastReadPosition': merged.lastReadPosition,
            'readingPercentage': merged.readingPercentage,
            'isDeleted': merged.isDeleted,
          });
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

      for (final raw in (body['readingTimeCounters'] as List? ?? const [])) {
        if (raw is! Map) continue;
        final rec = ReadingTimeCounterRecord.fromJson(
          raw.map((k, v) => MapEntry(k.toString(), v)),
        );
        final (_, changed) = db.upsertReadingCounterInTxn(
          rec,
          sourceDevice: principal.deviceId,
        );
        if (changed) changedOthers++;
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
        if (changed) changedOthers++;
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

  Future<Response> _putBlob(Request req, String rawSha) async {
    final expectedSha = decodePathParam(rawSha).toLowerCase();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(expectedSha)) {
      return jsonError(400, 'invalid_sha256', 'Expected 64-char hex SHA-256.');
    }
    final kind = req.url.queryParameters['kind'] ?? 'book';
    final fileName = req.headers['x-filename'] != null
        ? Uri.decodeComponent(req.headers['x-filename']!)
        : 'file.bin';

    final StoredBlob stored;
    try {
      stored = await blobStore.putStream(
        req.read(),
        kind: kind,
        originalFileName: fileName,
        expectedSha256: expectedSha,
      );
    } on FormatException catch (e) {
      return jsonError(400, 'sha256_mismatch', e.message);
    }

    final principal = requirePrincipal(req);
    int? boundSeq;
    final bookKey = req.url.queryParameters['bookKey'];
    await db.writeTxn(() {
      db.registerBlob(stored);
      if (bookKey != null && bookKey.isNotEmpty) {
        boundSeq = db.bindBookBlobInTxn(
          bookKey: bookKey,
          kind: kind,
          blob: stored,
          sourceDevice: principal.deviceId,
        );
      }
    });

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

    return jsonOk(
      {
        'sha256': stored.sha256,
        'md5': stored.md5,
        'sizeBytes': stored.sizeBytes,
        'mimeType': stored.mimeType,
      },
      status: 201,
    );
  }

  Response _getAiHistory(Request req) => jsonOk(db.getAiHistoryBundle());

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
          sourceDevice: principal.deviceId,
        ));
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }

  Response _getReadingData(Request req, String rawKind) {
    final kind = decodePathParam(rawKind);
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(kind)) {
      return jsonError(400, 'invalid_kind', 'Invalid reading data kind.');
    }
    return jsonOk(db.getReadingDataRecords(kind));
  }

  Future<Response> _putReadingData(Request req, String rawKind) async {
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
    final seq = await db.writeTxn(() => db.putReadingDataRecordsInTxn(
          kind: kind,
          incomingRecords: records,
          sourceDevice: principal.deviceId,
        ));
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }

  Response _getPreferenceGroup(Request req, String rawGroup) {
    final group = decodePathParam(rawGroup);
    if (!RegExp(r'^[a-zA-Z0-9_.-]{1,64}$').hasMatch(group) ||
        group.startsWith('_')) {
      return jsonError(400, 'invalid_group', 'Invalid preference group.');
    }
    final existing = db.getPreferenceGroup(group);
    if (existing == null) {
      return jsonOk({'group': group, 'payload': <String, dynamic>{}, 'hlc': ''});
    }
    return jsonOk(existing);
  }

  Future<Response> _putPreferenceGroup(Request req, String rawGroup) async {
    final principal = requirePrincipal(req);
    final group = decodePathParam(rawGroup);
    if (!RegExp(r'^[a-zA-Z0-9_.-]{1,64}$').hasMatch(group) ||
        group.startsWith('_')) {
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
    final seq = await db.writeTxn(() {
      final hlc = incomingHlc.isZero
          ? db.nextServerHlc(nodeId: principal.deviceId)
          : incomingHlc;
      return db.upsertPreferenceInTxn(
        prefGroup: group,
        payload: payload,
        hlc: hlc,
        sourceDevice: principal.deviceId,
      );
    });
    return jsonOk({'ok': true, 'appliedSeq': seq});
  }
}
