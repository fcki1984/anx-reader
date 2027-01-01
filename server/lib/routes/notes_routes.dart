import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../services/tool_receipts.dart';
import 'api_helpers.dart';

class NoteWriteConflict implements Exception {
  const NoteWriteConflict();
}

class NotesRoutes {
  NotesRoutes({required this.db, required this.eventBus});

  final CloudDatabase db;
  final CloudEventBus eventBus;
  static const _uuid = Uuid();

  Router get router {
    final r = Router();
    r.get('/api/notes', _listAllNotes);
    r.post('/api/notes/delete-selection', _deleteSelection);
    r.post('/api/books/<bookKey>/notes/import-preview', _previewNotes);
    r.post('/api/books/<bookKey>/notes/import', _importNotes);
    r.get('/api/books/<bookKey>/notes', _listBookNotes);
    r.post('/api/books/<bookKey>/notes', _createNote);
    r.put('/api/notes/<noteKey>', _upsertNote);
    r.post('/api/notes/<noteKey>/resolve-conflict', _resolveConflict);
    r.post('/api/notes/<noteKey>/remove-mark', _removeMark);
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
    final active = db.db
        .select('SELECT book_key FROM books WHERE is_deleted=0')
        .map((r) => r['book_key'])
        .toSet();
    return jsonOk({
      'latestSeq': db.latestSeq,
      'notes': [
        for (final n in notes)
          if (qp['deleted'] == '1' || active.contains(n.record.bookKey))
            n.toApiJson()
      ],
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

  // The mutation and its receipt must survive a lost HTTP response together.
  // Never retain an extra copy of a reader's text in the receipt.
  Future<(int?, CloudNoteRow)> _write(Request req, Map<String, dynamic> body,
      String noteKey, (int?, CloudNoteRow) Function(CloudNoteRow?) apply,
      {void Function(CloudNoteRow)? onSavedInTxn}) {
    final id = req.headers['x-anx-operation'];
    final hash = sha256
        .convert(utf8.encode(jsonEncode(
            [req.method, req.url.path, body, req.headers['x-anx-base-seq']])))
        .toString();
    return db.writeTxn(() {
      if (id != null) {
        if (!RegExp(r'^[a-zA-Z0-9_-]{16,80}$').hasMatch(id))
          throw const NoteWriteConflict();
        final found = db.db.select(
            'SELECT * FROM web_note_receipts WHERE operation_id=?', [id]);
        if (found.isNotEmpty) {
          final row = found.single;
          final saved = db.getNote(row['note_key'] as String);
          if (row['request_hash'] != hash ||
              saved == null ||
              req.method != 'DELETE' &&
                  body.containsKey('fileSha256') &&
                  !matchesReadingEdition(db.getBook(saved.record.bookKey), body))
            throw const NoteWriteConflict();
          return (null, saved);
        }
      }
      final current = db.getNote(noteKey);
      final base = req.headers['x-anx-base-seq'];
      if (base != null &&
          (current == null ||
              current.record.isDeleted ||
              current.serverSeq.toString() != base)) {
        throw const NoteWriteConflict();
      }
      final result = apply(current);
      if (id != null) {
        db.db.execute(
            'INSERT INTO web_note_receipts VALUES(?,?,?)', [id, hash, noteKey]);
      }
      onSavedInTxn?.call(result.$2);
      return result;
    });
  }

  Future<Response> _createNote(Request req, String rawBookKey) async {
    final bookKey = decodePathParam(rawBookKey);
    final body = await readJsonBody(req);
    if (!body.containsKey('fileSha256') && db.getBook(bookKey) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final (seq, saved) = await _insert(req, bookKey, body);
    return jsonOk(saved.toApiJson(), status: seq == null ? 200 : 201);
  }

  Future<CloudNoteRow> saveAiQuestion(Request req, String bookKey,
      Map<String,dynamic> body, String operation, void Function(CloudNoteRow) onSavedInTxn) async {
    if (body['type'] != 'thought' || body['isAi'] == true || body['noteKey'] != null ||
        body['clientThoughtId'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(body['clientThoughtId'])) {
      throw const NoteWriteConflict();
    }
    final (seq, saved) = await _insert(
        req.change(headers: {'x-anx-operation':operation}), bookKey, body,
        onSavedInTxn:onSavedInTxn);
    if (seq == null) throw const NoteWriteConflict();
    return saved;
  }

  Future<CloudNoteRow> saveAiAnswer(
      Request req, CloudNoteRow parent, String text,
      {String? fileSha256,
      required List<Map<String, dynamic>> steps,
      required bool Function() authorized,
      void Function(CloudNoteRow)? onSavedInTxn,
      Set<String> previousReplies = const {},
      int? memoryCount,
      String? interruption}) async {
    final note = parent.record;
    final receipts = messageToolReceipts(const {'type': 'ai'}, steps,
        allowLegacy: false);
    final details = {
      if (receipts.isNotEmpty) 'toolSteps': receipts,
      if (memoryCount != null) 'memoryCount': memoryCount,
      if (interruption != null) 'interruption': interruption,
    };
    final (_, saved) = await _insert(
        req,
        note.bookKey,
        {
          if (fileSha256 != null) 'fileSha256': fileSha256,
          'cfi': note.cfi,
          'chapter': note.chapter,
          'content': note.content,
          'type': 'thought',
          'readerNote': text,
          'replyTo': note.thoughtId,
          'isAi': true,
          'color': note.color,
        },
        expectedParent: parent,
        onSavedInTxn:onSavedInTxn,
        previousReplies: previousReplies,
        authorized: authorized,
        aiReply: details.isEmpty ? null : details);
    return saved;
  }

  Future<(int?, CloudNoteRow)> _insert(
      Request req, String bookKey, Map<String, dynamic> body,
      {CloudNoteRow? expectedParent,
      Set<String> previousReplies = const {},
      void Function(CloudNoteRow)? onSavedInTxn,
      bool Function()? authorized,
      Map<String, dynamic>? aiReply}) async {
    final principal = requirePrincipal(req);
    final cfi = body['cfi']?.toString() ?? '';
    final content = body['content']?.toString() ?? '';
    final chapter = body['chapter']?.toString() ?? '';
    final color = (body['color']?.toString() ?? '66CCFF').replaceFirst('#', '');
    final rawType = body['type']?.toString().trim() ?? 'highlight';
    final isThought = rawType == 'thought' || NoteTypeCodec.isThought(rawType);
    final replyTo = body['replyTo']?.toString();
    // Match a local thought to its cloud row after a lost response, even
    // when the reader posted the same text twice at the same anchor.
    final clientId = body['clientThoughtId'];
    final type = rawType == 'thought'
        ? NoteTypeCodec.buildThoughtType(
            id: clientId is String &&
                    req.headers.containsKey('x-anx-operation') &&
                    RegExp(r'^[a-f0-9]{32}$').hasMatch(clientId)
                ? clientId
                : _uuid.v4().replaceAll('-', '').substring(0, 12),
            isAi: body['isAi'] == true,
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

    final (seq, saved) = await _write(req, body, noteKey, (existing) {
      final book = db.getBook(bookKey);
      if (authorized?.call() == false ||
          book == null ||
          book.record.isDeleted ||
          !matchesReadingEdition(book, body) ||
          existing != null && existing.record.bookKey != bookKey)
        throw const NoteWriteConflict();
      if (isThought && replyTo != null && replyTo.isNotEmpty) {
        final parents = db
            .listNotes(bookKey: bookKey)
            .where((n) => n.record.cfi == cfi && n.record.thoughtId == replyTo);
        if (parents.length != 1 ||
            parents.single.record.versions?.pending == true ||
            (expectedParent != null &&
                (parents.single.record.noteKey !=
                        expectedParent.record.noteKey ||
                    parents.single.serverSeq != expectedParent.serverSeq ||
                    db.listNotes(bookKey: bookKey).any((n) =>
                        n.record.cfi == cfi &&
                        n.record.replyTo == replyTo &&
                        n.record.isAiThought &&
                        !previousReplies.contains(n.record.noteKey))))) {
          throw const NoteWriteConflict();
        }
      }
      if (req.headers.containsKey('x-anx-operation') &&
          existing != null &&
          !existing.record.isDeleted) {
        // A POST with a different operation id may only acknowledge an
        // identical mark. Updates require PUT with the observed serverSeq.
        final old = existing.record;
        if (old.type != type ||
            old.cfi != cfi ||
            old.content != content ||
            old.chapter != chapter ||
            old.color.toUpperCase() != color.toUpperCase() ||
            old.readerNote != readerNote ||
            old.referenceJson != body['referenceJson']?.toString()) {
          throw const NoteWriteConflict();
        }
        return (null, existing);
      }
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
        aiReply: aiReply,
      );
      return (newSeq, db.getNote(noteKey)!);
    }, onSavedInTxn:onSavedInTxn);

    if (seq == null) return (null, saved);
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
    return (seq, saved);
  }

  // Check the entire observed branch under the same lock as the root edit.
  // A new reply, even several levels down, must be reviewed before deletion.
  void _removeReplies(
      CloudNoteRow root, Object? expected, String device, String now) {
    final rec = root.record;
    if (!rec.isThought) return;
    if (rec.versions?.pending == true || rec.isDeleted)
      throw const NoteWriteConflict();
    final branch = expected is Map ? expected : const {};
    final all = db
        .listNotes(bookKey: rec.bookKey)
        .where((row) =>
            row.record.isThought &&
            row.record.cfi == rec.cfi &&
            row.record.noteKey != rec.noteKey)
        .toList();
    final ids = <String>{if (rec.thoughtId != null) rec.thoughtId!};
    final remove = <CloudNoteRow>[];
    while (true) {
      final next =
          all.where((row) => ids.contains(row.record.replyTo)).toList();
      if (next.isEmpty) break;
      for (final n in next) {
        if (n.record.versions?.pending == true ||
            branch[n.record.noteKey] != n.serverSeq)
          throw const NoteWriteConflict();
        all.remove(n);
        if (n.record.thoughtId != null) ids.add(n.record.thoughtId!);
        remove.add(n);
      }
    }
    if (branch.length != remove.length) throw const NoteWriteConflict();
    for (final n in remove) {
      final stamp = db.nextServerHlc(nodeId: device, observe: n.record.maxHlc);
      db.upsertMergedNoteInTxn(
          n.record
              .copyWith(updateTimeIso: now)
              .withHistory(n.record.history.write(stamp, null)),
          sourceDevice: device);
    }
  }

  // The dialog has just refreshed its target. Check the same facts in the
  // write transaction too, including a second mark added by another tab.
  void _checkSelectionAppend(
      Request req, Map<String, dynamic> body, CloudNoteRow? existing) {
    final selection = body['appendSelection'];
    final mark = existing?.record;
    final next = body['readerNote'];
    if (selection is! Map ||
        selection['text'] is! String ||
        selection['text'].trim().isEmpty ||
        !req.headers.containsKey('x-anx-base-seq') ||
        body['fileSha256'] is! String ||
        body.keys.any((key) => !const {
              'appendSelection', 'bookKey', 'fileSha256', 'readerNote'
            }.contains(key)) ||
        mark == null ||
        mark.isDeleted ||
        mark.bookKey != body['bookKey'] ||
        !const {'highlight', 'underline'}.contains(mark.type) ||
        mark.cfi.isEmpty ||
        mark.cfi != selection['locator'] ||
        mark.content.trim() != selection['text'].trim() ||
        next is! String) {
      throw const NoteWriteConflict();
    }
    final previous = mark.readerNote ?? '';
    final prefix = previous.trim().isEmpty ? '' : '$previous\n\n---\n';
    if (!next.startsWith(prefix) ||
        next.substring(prefix.length).trim().isEmpty ||
        db.db.select("""
          SELECT 1 FROM notes WHERE book_key=? AND cfi=? AND is_deleted=0
            AND type IN ('highlight','underline') AND note_key<>? LIMIT 1
        """, [mark.bookKey, mark.cfi, mark.noteKey]).isNotEmpty) {
      throw const NoteWriteConflict();
    }
  }

  Future<Response> _upsertNote(Request req, String rawNoteKey) async {
    final principal = requirePrincipal(req);
    final noteKey = decodePathParam(rawNoteKey);
    final body = await readJsonBody(req);
    final bookKey = body['bookKey']?.toString() ??
        db.getNote(noteKey)?.record.bookKey ??
        '';
    if (bookKey.isEmpty) {
      return jsonError(400, 'missing_book_key', 'bookKey is required.');
    }

    final nowIso = DateTime.now().toUtc().toIso8601String();
    final (seq, saved) = await _write(req, body, noteKey, (existing) {
      if (existing?.record.versions?.pending == true &&
          body.containsKey('readerNote')) {
        throw const NoteWriteConflict();
      }
      final book = db.getBook(bookKey);
      if (book == null ||
          book.record.isDeleted ||
          !matchesReadingEdition(book, body) ||
          existing != null && existing.record.bookKey != bookKey)
        throw const NoteWriteConflict();
      if (body.containsKey('appendSelection')) {
        _checkSelectionAppend(req, body, existing);
      }
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing?.record.maxHlc,
      );
      final type =
          body['type']?.toString() ?? existing?.record.type ?? 'highlight';
      final content =
          body['content']?.toString() ?? existing?.record.content ?? '';
      final chapter =
          body['chapter']?.toString() ?? existing?.record.chapter ?? '';
      final cfi = body['cfi']?.toString() ?? existing?.record.cfi ?? '';
      final color =
          (body['color']?.toString() ?? existing?.record.color ?? '66CCFF')
              .replaceFirst('#', '');
      final readerNote = body.containsKey('readerNote')
          ? body['readerNote']?.toString()
          : existing?.record.readerNote;
      if (existing != null && existing.record.isThought) {
        if (type != existing.record.type ||
            cfi != existing.record.cfi ||
            content != existing.record.content) throw const NoteWriteConflict();
        if (readerNote != existing.record.readerNote) {
          _removeReplies(existing, body['branch'], principal.deviceId, nowIso);
        }
      }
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

    if (seq == null) return jsonOk(saved.toApiJson());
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
      final current = db.getNote(noteKey);
      final book = db.getBook(existing.record.bookKey);
      if (current == null ||
          current.serverSeq != existing.serverSeq ||
          current.record.versions?.pending != true ||
          book == null ||
          book.record.isDeleted ||
          !matchesReadingEdition(book, body) ||
          (body.containsKey('serverSeq') &&
              body['serverSeq'] != current.serverSeq)) {
        throw const NoteWriteConflict();
      }
      // Never strand a newer reply when choosing a deletion from a conflict.
      if (delete &&
          existing.record.isThought &&
          existing.record.thoughtId != null &&
          db.listNotes(bookKey: existing.record.bookKey).any((row) =>
              row.record.cfi == existing.record.cfi &&
              row.record.replyTo == existing.record.thoughtId)) {
        throw const NoteWriteConflict();
      }
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.maxHlc,
      );
      final history = existing.record.history;
      final selected = history.ordered
          .where((s) =>
              history.heads[s] == resolvedText &&
              (body['revision'] == null || body['revision'] == s.encode()))
          .firstOrNull;
      if (body['revision'] != null && selected == null) {
        throw const NoteWriteConflict();
      }
      if (body['keepAll'] == true) {
        if (delete || selected == null || body['serverSeq'] == null)
          throw const NoteWriteConflict();
        final note = existing.record;
        final added = {history.identity(selected)};
        for (final stamp in history.ordered) {
          final text = history.heads[stamp];
          if (text == null || !added.add(history.identity(stamp))) continue;
          // Match the native resolver so two devices keeping the same version
          // produce one copy with the same author, parent and excerpt sources.
          final id = _uuid.v5(Namespace.url.value,
              'anx-reader/${note.thoughtId ?? note.cfi}/${stamp.encode()}');
          final type = note.isThought
              ? (note.type.split(':')..[3] = id).join(':')
              : '${NoteTypeCodec.thoughtPrefix}user:$id';
          final key = SyncKeyBuilder.noteKey(
              bookKey: note.bookKey,
              type: type,
              cfi: note.cfi,
              createTimeIso: note.createTimeIso,
              content: note.content);
          if (db.getNote(key) != null) continue;
          final copy = SyncNoteRecord(
              noteKey: key,
              bookKey: note.bookKey,
              type: type,
              cfi: note.cfi,
              chapter: note.chapter,
              content: note.content,
              color: note.color,
              styleHlc: hlc,
              readerNote: text,
              readerNoteHlc: hlc,
              createTimeIso: note.createTimeIso,
              updateTimeIso: nowIso,
              isDeleted: false,
              deleteHlc: hlc,
              versions: ThoughtVersions.initial(hlc, text)
                  .withSources(history.sources[stamp]),
              referenceJson: note.referenceJson,
              referenceHlc: note.referenceHlc);
          db.upsertMergedNoteInTxn(copy, sourceDevice: principal.deviceId);
        }
      }
      final nextHistory = history.write(hlc, resolvedText,
          sourcesJson: history.sources[selected]);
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

  // Only accept the keys and versions explicitly shown in the confirmation.
  // Checking every immediate child also covers every level of a selected tree.
  Future<Response> _deleteSelection(Request req) async {
    final body = await readJsonBody(req);
    final versions = body['versions'];
    if (versions is! Map || versions.isEmpty) {
      return jsonError(400, 'empty_selection', '请先选择要删除的笔记。');
    }
    final device = requirePrincipal(req).deviceId;
    final now = DateTime.now().toUtc().toIso8601String();
    final changes = <Map<String, dynamic>>[];
    final seq = await db.writeTxn(() {
      final rows = <CloudNoteRow>[];
      final parents = <String, Set<(String, String)>>{};
      for (final entry in versions.entries) {
        final row = db.getNote(entry.key as String);
        if (row == null ||
            row.record.isDeleted ||
            row.serverSeq != entry.value ||
            row.record.versions?.pending == true) {
          throw const NoteWriteConflict();
        }
        final n = row.record;
        final ids = parents.putIfAbsent(n.bookKey, () => {});
        if (n.thoughtId != null) ids.add((n.cfi, n.thoughtId!));
        rows.add(row);
      }
      for (final book in parents.entries) {
        if (db.getBook(book.key)?.record.isDeleted != false)
          throw const NoteWriteConflict();
        if (book.value.isEmpty) continue;
        for (final row in db.listNotes(bookKey: book.key)) {
          final n = row.record;
          if (n.replyTo != null &&
              book.value.contains((n.cfi, n.replyTo!)) &&
              !versions.containsKey(n.noteKey)) throw const NoteWriteConflict();
        }
      }
      for (final row in rows) {
        _deleteRow(row, device, now);
        changes.add({
          'type': 'note.deleted',
          'bookKey': row.record.bookKey,
          'noteKey': row.record.noteKey
        });
      }
      return db.latestSeq;
    });
    _notifyBatch(req, seq, changes);
    return jsonOk({'deleted': changes.length});
  }

  int _deleteRow(CloudNoteRow row, String device, String now) {
    final n = row.record;
    final stamp = db.nextServerHlc(nodeId: device, observe: n.maxHlc);
    final deleted = n.tracksText
        ? n
            .copyWith(updateTimeIso: now)
            .withHistory(n.history.write(stamp, null))
        : n.copyWith(isDeleted: true, deleteHlc: stamp, updateTimeIso: now);
    return db.upsertMergedNoteInTxn(deleted, sourceDevice: device).$3;
  }

  void _notifyBatch(Request req, int seq, List<Map<String, dynamic>> changes) {
    if (changes.isEmpty) return;
    final principal = requirePrincipal(req);
    eventBus.publish(CloudSyncEvent(
      seq: seq,
      sourceDevice: principal.deviceId,
      sourceName: principal.deviceName,
      changes: changes,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    ));
  }

  // A distinct route fails closed on older servers. Removing a style must
  // never fall through to deleting the reader's handwriting.
  Future<Response> _removeMark(Request req, String rawNoteKey) async {
    final device = requirePrincipal(req).deviceId;
    final key = decodePathParam(rawNoteKey);
    if (!req.headers.containsKey('x-anx-base-seq')) {
      throw const NoteWriteConflict();
    }
    final now = DateTime.now().toUtc().toIso8601String();
    CloudNoteRow? preserved;
    final (seq, saved) = await _write(req, const {}, key, (row) {
      if (row == null) throw const NoteWriteConflict();
      final mark = row.record;
      if (!const {'highlight', 'underline'}.contains(mark.type) ||
          mark.isDeleted ||
          mark.versions?.pending == true ||
          db.getBook(mark.bookKey)?.record.isDeleted != false) {
        throw const NoteWriteConflict();
      }
      if (mark.readerNote?.trim().isNotEmpty == true) {
        // A thought and a mark have different identities. Copy the full text
        // history, source excerpts and references under the new identity
        // before removing the old mark, in this same transaction.
        final type =
            NoteTypeCodec.buildThoughtType(id: _uuid.v4().replaceAll('-', ''));
        final thoughtKey = SyncKeyBuilder.noteKey(
          bookKey: mark.bookKey,
          type: type,
          cfi: mark.cfi,
          createTimeIso: now,
          content: mark.content,
        );
        final thought = SyncNoteRecord.fromJson({
          ...mark.toJson(),
          'noteKey': thoughtKey,
          'type': type,
          'updateTimeIso': now,
        });
        db.upsertMergedNoteInTxn(thought, sourceDevice: device);
        preserved = db.getNote(thoughtKey)!;
      }
      final stamp = _deleteRow(row, device, now);
      return (stamp, db.getNote(key)!);
    });
    if (seq != null) {
      _notifyBatch(req, seq, [
        if (preserved != null)
          {
            'type': 'note.created',
            'bookKey': saved.record.bookKey,
            'noteKey': preserved!.record.noteKey
          },
        {
          'type': 'note.deleted',
          'bookKey': saved.record.bookKey,
          'noteKey': key
        },
      ]);
    }
    return jsonOk({
      'ok': true,
      'noteKey': key,
      'seq': seq ?? saved.serverSeq,
      if (preserved != null) 'preserved': preserved!.toApiJson(),
    });
  }

  Future<Response> _previewNotes(Request req, String rawBookKey) =>
      _importNotes(req, rawBookKey, preview: true);

  Future<Response> _importNotes(Request req, String rawBookKey,
      {bool preview = false}) async {
    try {
      final body = await readJsonBody(req);
      final restore = body['restoreMarks'] ?? const {};
      if (restore is! Map || (preview && restore.isNotEmpty))
        throw const FormatException();
      final recoverable = <Map<String, dynamic>>[];
      var restored = 0;
      final fingerprint = body['book'],
          items = body['notes'],
          base = body['latestSeq'];
      if (body['version'] != 1 ||
          fingerprint is! Map ||
          items is! List ||
          base is! int) {
        throw const FormatException();
      }
      final device = requirePrincipal(req).deviceId;
      final bookKey = decodePathParam(rawBookKey);
      final changes = <Map<String, dynamic>>[];
      var added = 0, updated = 0, duplicates = 0, unlocated = 0, deleted = 0;
      final seq = await db.writeTxn(() {
        final book = db.getBook(bookKey);
        if (book == null ||
            book.record.isDeleted ||
            base < 0 ||
            base > db.latestSeq ||
            book.record.metaHlc.encode() != body['metaHlc'])
          throw const NoteWriteConflict();
        String normalized(String? s) => (s ?? '').trim().toLowerCase();
        final digest = normalized(fingerprint['fileMd5'] as String?);
        final title = normalized(fingerprint['title'] as String?);
        final exact =
            digest.isNotEmpty && digest == normalized(book.record.fileMd5);
        if (!exact &&
            !((preview || body['acceptFuzzy'] == true) &&
                title.isNotEmpty &&
                title == normalized(book.record.title) &&
                normalized(fingerprint['author'] as String?) ==
                    normalized(book.record.author))) {
          throw const FormatException();
        }

        // Match native identities. Do not trust keys, clocks, or revision
        // histories from a file, even one exported by this server.
        (String, String) identity(String type, String cfi) =>
            NoteTypeCodec.isThought(type)
                ? ('thought', type)
                : (type == 'bookmark' ? 'bookmark' : 'mark', cfi);
        final existing = {
          for (final row in db.listNotes(bookKey: bookKey))
            if (row.record.thoughtId != null ||
                const {'highlight', 'underline', 'bookmark'}
                    .contains(row.record.type))
              identity(row.record.type, row.record.cfi): row
        };
        final seen = <(String, String)>{};
        final now = DateTime.now().toUtc().toIso8601String();
        for (final (index, item) in items.indexed) {
          if (item is! Map ||
              item['hasConflict'] == true ||
              item['isDeleted'] == true) {
            throw const FormatException();
          }
          final type = item['type'] as String? ?? 'highlight';
          final thought = NoteTypeCodec.isThought(type);
          if (!const {'highlight', 'underline', 'bookmark'}.contains(type) &&
              !RegExp(r'^thought:v1:(ai|me|user):[a-zA-Z0-9_-]+(:[a-zA-Z0-9_-]+)?$')
                  .hasMatch(type)) {
            throw const FormatException();
          }
          final cfi = (item['cfi'] as String? ?? '').trim();
          if (!_hasLocation(book.format, cfi)) {
            unlocated++;
            continue;
          }
          final id = identity(type, cfi);
          var row = existing[id];
          var old = row?.record;
          if (!seen.add(id) || thought && old != null) {
            duplicates++;
            continue;
          }
          final key = old?.noteKey ??
              SyncKeyBuilder.noteKey(bookKey: bookKey, type: type, cfi: cfi);
          // Only an exact edition and an explicit choice of this deleted
          // revision may restore a mark. Never revive deleted discussions,
          // invent a restore from a fuzzy title match or trust file keys.
          final tombstone = old == null ? db.getNote(key) : null;
          if (tombstone != null) {
            final canRestore = exact &&
                tombstone.record.isDeleted &&
                tombstone.record.bookKey == bookKey &&
                tombstone.record.type == type &&
                tombstone.record.cfi.trim() == cfi &&
                tombstone.record.versions?.pending != true &&
                const {'highlight', 'underline'}.contains(type) &&
                item['readerNote'] is String &&
                (item['readerNote'] as String).trim().isNotEmpty;
            if (!canRestore || (!preview && !restore.containsKey(key))) {
              deleted++;
              continue;
            }
            if (!preview && restore[key] != tombstone.serverSeq)
              throw const NoteWriteConflict();
            row = tombstone;
            old = row.record;
          }
          String? field(String name, String? fallback) {
            final value = item[name] as String?;
            return value == null || value.trim().isEmpty ? fallback : value;
          }

          final text = field('readerNote', old?.readerNote);
          final content = field('content', old?.content) ?? '';
          final chapter = field('chapter', old?.chapter) ?? '';
          final color = (field('color', old?.color) ?? '66CCFF')
              .replaceFirst(RegExp('^#'), '');
          // Native bookmarks store the fractional reading position in
          // this legacy field. Older Web exports used a highlight color.
          final fraction = type == 'bookmark' ? double.tryParse(color) : null;
          if (!(fraction != null && fraction >= 0 && fraction <= 1) &&
              !RegExp(r'^[a-fA-F0-9]{6}([a-fA-F0-9]{2})?$').hasMatch(color)) {
            throw const FormatException();
          }
          final reference = NoteReference.fromJson(item['reference']);
          if (item['reference'] != null && reference == null)
            throw const FormatException();
          final rawReference = item['reference'];
          final edition =
              rawReference is Map ? rawReference['fileSha256'] : null;
          final ref = reference == null
              ? old?.referenceJson
              : jsonEncode({
                  ...reference.toJson(),
                  if (edition is String && edition.isNotEmpty)
                    'fileSha256': edition,
                });
          final textChanged =
              old == null || tombstone != null || text != old.readerNote;
          final refChanged = ref != old?.referenceJson;
          if (!textChanged &&
              !refChanged &&
              old.type == type &&
              old.content == content &&
              old.chapter == chapter &&
              old.color == color) {
            duplicates++;
            continue;
          }
          if (row != null &&
              (row.serverSeq > base ||
                  row.record.versions?.pending == true ||
                  (textChanged && row.record.excerptSourcesJson != null))) {
            throw const NoteWriteConflict();
          }
          if (preview) {
            if (tombstone != null) {
              // Validate the same fields and revision as a real restore
              // before offering the checkbox. No server clocks are advanced.
              recoverable.add(
                  {'index': index, 'key': key, 'version': tombstone.serverSeq});
              deleted++;
            } else {
              old == null ? added++ : updated++;
            }
            continue;
          }
          if (tombstone != null) restored++;
          final hlc = db.nextServerHlc(nodeId: device, observe: old?.maxHlc);
          final versions = type == 'bookmark'
              ? null
              : !textChanged
                  ? old.versions
                  : old?.history.write(hlc, text ?? '') ??
                      ThoughtVersions.initial(hlc, text ?? '');
          String date(String name) =>
              DateTime.tryParse(item[name] as String? ?? '')
                  ?.toUtc()
                  .toIso8601String() ??
              now;
          final record = SyncNoteRecord(
              noteKey: key,
              bookKey: bookKey,
              type: type,
              cfi: cfi,
              content: content,
              chapter: chapter,
              color: color,
              styleHlc: hlc,
              readerNote: text,
              readerNoteHlc: textChanged ? hlc : old.readerNoteHlc,
              createTimeIso: old?.createTimeIso ?? date('createTime'),
              updateTimeIso: date('updateTime'),
              isDeleted: false,
              deleteHlc: tombstone != null ? hlc : old?.deleteHlc ?? hlc,
              versions: versions,
              referenceJson: ref,
              referenceHlc:
                  refChanged ? hlc : old?.referenceHlc ?? HlcTimestamp.zero);
          db.upsertMergedNoteInTxn(record, sourceDevice: device);
          if (tombstone == null) old == null ? added++ : updated++;
          changes.add({
            'type': old == null || tombstone != null
                ? 'note.created'
                : 'note.updated',
            'bookKey': bookKey,
            'noteKey': key
          });
        }
        // A selected tombstone may have been restored, replaced or moved
        // after preview. Roll back the complete import if the selection drifted.
        if (restored != restore.length) throw const NoteWriteConflict();
        return db.latestSeq;
      });
      _notifyBatch(req, seq, changes);
      return jsonOk({
        if (preview) 'recoverable': recoverable,
        if (restored != 0) 'restored': restored,
        'added': added,
        'updated': updated,
        'duplicates': duplicates,
        'unlocated': unlocated,
        'deleted': deleted
      });
    } on FormatException {
      return jsonError(400, 'invalid_notes', '请选择匹配的单书笔记 JSON，并先核对冲突。');
    } on TypeError {
      return jsonError(400, 'invalid_notes', '笔记字段无效。');
    }
  }

  bool _hasLocation(String format, String cfi) {
    if (RegExp(r'^ai-note:\d+$').hasMatch(cfi)) return true;
    if (format == 'pdf') {
      final legacy = RegExp(r'^epubcfi\(/6/(\d+)\)$').firstMatch(cfi);
      if (legacy != null) {
        final step = int.tryParse(legacy[1]!);
        return step != null && step > 0 && step.isEven;
      }
      return RegExp(r'^pdf-(dest:|sel:v1:|rect:v1:)p=[1-9]\d*(&|$)')
          .hasMatch(cfi);
    }
    if (format == 'cbz' && RegExp(r'^cbz:1:[1-9]\d*:\d+:').hasMatch(cfi))
      return true;
    return RegExp(r'^epubcfi\(/\d+[^\r\n]*\)$').hasMatch(cfi);
  }

  Future<Response> _deleteNote(Request req, String rawNoteKey) async {
    final principal = requirePrincipal(req);
    final noteKey = decodePathParam(rawNoteKey);
    final existing = db.getNote(noteKey);
    if (existing == null) {
      return jsonError(404, 'note_not_found', 'Note not found.');
    }
    final nowIso = DateTime.now().toUtc().toIso8601String();

    final body = await readJsonBody(req);
    final (seq, saved) = await _write(req, body, noteKey, (existing) {
      if (existing == null || existing.record.versions?.pending == true) {
        throw const NoteWriteConflict();
      }
      final note = existing.record;
      if (const {'highlight', 'underline'}.contains(note.type) &&
          note.readerNote?.trim().isNotEmpty == true &&
          (body['deleteHandwriting'] != true ||
              !req.headers.containsKey('x-anx-base-seq'))) {
        throw const NoteWriteConflict();
      }
      _removeReplies(existing, body['branch'], principal.deviceId, nowIso);
      final newSeq = _deleteRow(existing, principal.deviceId, nowIso);
      return (newSeq, db.getNote(noteKey)!);
    });

    if (seq == null)
      return jsonOk({'ok': true, 'noteKey': noteKey, 'seq': saved.serverSeq});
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
