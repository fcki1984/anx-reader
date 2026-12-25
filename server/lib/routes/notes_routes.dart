import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import 'api_helpers.dart';

class NotesRoutes {
  NotesRoutes({required this.db, required this.eventBus});

  final CloudDatabase db;
  final CloudEventBus eventBus;
  static const _uuid = Uuid();

  Router get router {
    final r = Router();
    r.get('/api/notes', _listAllNotes);
    r.get('/api/books/<bookKey>/notes', _listBookNotes);
    r.post('/api/books/<bookKey>/notes', _createNote);
    r.put('/api/notes/<noteKey>', _upsertNote);
    r.post('/api/notes/<noteKey>/resolve-conflict', _resolveConflict);
    r.delete('/api/notes/<noteKey>', _deleteNote);
    return r;
  }

  Response _listAllNotes(Request req) {
    final qp = req.url.queryParameters;
    final notes = db.listNotes(
      bookKey: qp['bookKey'],
      includeDeleted: qp['deleted'] == '1',
      query: qp['q'],
      typePrefix: qp['typePrefix'],
    );
    return jsonOk({
      'latestSeq': db.latestSeq,
      'notes': notes.map((n) => n.toApiJson()).toList(),
    });
  }

  Response _listBookNotes(Request req, String rawBookKey) {
    final bookKey = decodePathParam(rawBookKey);
    final notes = db.listNotes(
      bookKey: bookKey,
      includeDeleted: req.url.queryParameters['deleted'] == '1',
    );
    return jsonOk({
      'bookKey': bookKey,
      'latestSeq': db.latestSeq,
      'notes': notes.map((n) => n.toApiJson()).toList(),
    });
  }

  Future<Response> _createNote(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    if (db.getBook(bookKey) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final body = await readJsonBody(req);
    final cfi = body['cfi']?.toString() ?? '';
    final content = body['content']?.toString() ?? '';
    final chapter = body['chapter']?.toString() ?? '';
    final color = (body['color']?.toString() ?? '66CCFF').replaceFirst('#', '');
    final rawType = body['type']?.toString().trim() ?? 'highlight';
    final isThought = rawType == 'thought' || NoteTypeCodec.isThought(rawType);
    final replyTo = body['replyTo']?.toString();
    final type = rawType == 'thought'
        ? NoteTypeCodec.buildThoughtType(
            id: _uuid.v4().replaceAll('-', '').substring(0, 12),
            replyToId: replyTo,
          )
        : rawType;
    final readerNote = body['readerNote']?.toString();
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final noteKey = body['noteKey']?.toString().trim().isNotEmpty == true
        ? body['noteKey']!.toString().trim()
        : SyncKeyBuilder.noteKey(
            bookKey: bookKey,
            type: type,
            cfi: cfi,
            createTimeIso: nowIso,
            content: content,
          );

    final (seq, saved) = await db.writeTxn(() {
      final existing = db.getNote(noteKey);
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing?.record.maxHlc,
      );
      final baseHistory = existing?.record.history;
      final nextVersions = type == 'bookmark'
          ? null
          : (baseHistory != null
              ? baseHistory.write(hlc, readerNote ?? '')
              : ThoughtVersions.initial(hlc, readerNote ?? ''));

      final record = SyncNoteRecord(
        noteKey: noteKey,
        bookKey: bookKey,
        cfi: cfi,
        type: type,
        content: content,
        chapter: chapter,
        color: color,
        styleHlc: hlc,
        readerNote: isThought || readerNote != null ? (readerNote ?? '') : null,
        readerNoteHlc: hlc,
        createTimeIso: existing?.record.createTimeIso ?? nowIso,
        updateTimeIso: nowIso,
        isDeleted: false,
        deleteHlc: hlc,
        versions: nextVersions,
        referenceJson: body['referenceJson']?.toString(),
        referenceHlc:
            body.containsKey('referenceJson') ? hlc : HlcTimestamp.zero,
      );
      final (_, _, newSeq) = db.upsertMergedNoteInTxn(
        record,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getNote(noteKey)!);
    });

    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'note.created', 'bookKey': bookKey, 'noteKey': noteKey},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(saved.toApiJson(), status: 201);
  }

  Future<Response> _upsertNote(Request req, String rawNoteKey) async {
    final principal = requirePrincipal(req);
    final noteKey = decodePathParam(rawNoteKey);
    final body = await readJsonBody(req);
    final existing = db.getNote(noteKey);

    final bookKey = body['bookKey']?.toString() ?? existing?.record.bookKey ?? '';
    if (bookKey.isEmpty) {
      return jsonError(400, 'missing_book_key', 'bookKey is required.');
    }

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final (seq, saved) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing?.record.maxHlc,
      );
      final type = body['type']?.toString() ?? existing?.record.type ?? 'highlight';
      final content = body['content']?.toString() ?? existing?.record.content ?? '';
      final chapter = body['chapter']?.toString() ?? existing?.record.chapter ?? '';
      final cfi = body['cfi']?.toString() ?? existing?.record.cfi ?? '';
      final color = (body['color']?.toString() ?? existing?.record.color ?? '66CCFF')
          .replaceFirst('#', '');
      final readerNote = body.containsKey('readerNote')
          ? body['readerNote']?.toString()
          : existing?.record.readerNote;
      final referenceJson = body.containsKey('referenceJson')
          ? body['referenceJson']?.toString()
          : existing?.record.referenceJson;

      ThoughtVersions? versions = existing?.record.versions;
      if (type != 'bookmark' && body.containsKey('readerNote')) {
        final base = existing?.record.history;
        versions = base == null
            ? ThoughtVersions.initial(hlc, readerNote ?? '')
            : base.write(hlc, readerNote ?? '');
      }

      final incoming = SyncNoteRecord(
        noteKey: noteKey,
        bookKey: bookKey,
        cfi: cfi,
        type: type,
        content: content,
        chapter: chapter,
        color: color,
        styleHlc: (body.containsKey('color') ||
                body.containsKey('content') ||
                body.containsKey('chapter') ||
                body.containsKey('type') ||
                existing == null)
            ? hlc
            : existing.record.styleHlc,
        readerNote: readerNote,
        readerNoteHlc: body.containsKey('readerNote') || existing == null
            ? hlc
            : existing.record.readerNoteHlc,
        createTimeIso: existing?.record.createTimeIso ?? nowIso,
        updateTimeIso: nowIso,
        isDeleted: false,
        deleteHlc: existing?.record.isDeleted == true
            ? hlc
            : (existing?.record.deleteHlc ?? HlcTimestamp.zero),
        versions: versions,
        referenceJson: referenceJson,
        referenceHlc: body.containsKey('referenceJson')
            ? hlc
            : (existing?.record.referenceHlc ?? HlcTimestamp.zero),
      );
      final (_, _, newSeq) = db.upsertMergedNoteInTxn(
        incoming,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getNote(noteKey)!);
    });

    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'note.updated', 'bookKey': bookKey, 'noteKey': noteKey},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(saved.toApiJson());
  }

  Future<Response> _resolveConflict(Request req, String rawNoteKey) async {
    final principal = requirePrincipal(req);
    final noteKey = decodePathParam(rawNoteKey);
    final existing = db.getNote(noteKey);
    if (existing == null) {
      return jsonError(404, 'note_not_found', 'Note not found.');
    }
    final body = await readJsonBody(req);
    final delete = body['delete'] == true;
    final resolvedText = delete ? null : (body['readerNote']?.toString() ?? '');
    final nowIso = DateTime.now().toUtc().toIso8601String();

    final (seq, saved) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.maxHlc,
      );
      final nextHistory = existing.record.history.write(hlc, resolvedText);
      final resolved = existing.record
          .copyWith(updateTimeIso: nowIso)
          .withHistory(nextHistory);
      final (_, _, newSeq) = db.upsertMergedNoteInTxn(
        resolved,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getNote(noteKey)!);
    });

    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {
            'type': 'note.conflict_resolved',
            'bookKey': saved.record.bookKey,
            'noteKey': noteKey,
          },
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(saved.toApiJson());
  }

  Future<Response> _deleteNote(Request req, String rawNoteKey) async {
    final principal = requirePrincipal(req);
    final noteKey = decodePathParam(rawNoteKey);
    final existing = db.getNote(noteKey);
    if (existing == null) {
      return jsonError(404, 'note_not_found', 'Note not found.');
    }
    final nowIso = DateTime.now().toUtc().toIso8601String();

    final (seq, saved) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.maxHlc,
      );
      final SyncNoteRecord deleted;
      if (existing.record.tracksText) {
        final nextHistory = existing.record.history.write(hlc, null);
        deleted = existing.record
            .copyWith(updateTimeIso: nowIso)
            .withHistory(nextHistory);
      } else {
        deleted = existing.record.copyWith(
          isDeleted: true,
          deleteHlc: hlc,
          updateTimeIso: nowIso,
        );
      }
      final (_, _, newSeq) = db.upsertMergedNoteInTxn(
        deleted,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getNote(noteKey)!);
    });

    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {
            'type': 'note.deleted',
            'bookKey': saved.record.bookKey,
            'noteKey': noteKey,
          },
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk({'ok': true, 'noteKey': noteKey, 'seq': seq});
  }
}
