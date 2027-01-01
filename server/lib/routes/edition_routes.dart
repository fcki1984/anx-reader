import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/epub_extractor.dart' show validateEpub;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:uuid/uuid.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../import/book_importer.dart';
import '../storage/blob_store.dart';
import '../storage/fb2_document.dart';
import '../storage/pdf_tools.dart';
import 'api_helpers.dart';
import 'upload_body.dart';

class _Changed implements Exception {
  const _Changed();
}

class _Preview {
  _Preview(this.file, this.name, this.digest, this.owner, this.source,
      this.noteRevision, this.compatible, this.expiry);
  final File file;
  final String name, owner;
  final StoredBlob digest;
  final CloudBookRow source;
  final int noteRevision;
  final bool compatible;
  final Timer expiry;
}

/// Cloud books are already shared. Only create a separate edition or direct
/// the user to the existing, digest-pinned missing-original repair route.
class EditionRoutes {
  EditionRoutes(this.db, this.store, this.events);
  final CloudDatabase db;
  final BlobStore store;
  final CloudEventBus events;
  final _pending = <String, _Preview>{};

  Router get router {
    final router = Router();
    router.post('/api/books/<key>/edition/preview', preview);
    router.post('/api/books/<key>/edition', _finish);
    router.delete('/api/books/<key>/edition', _finish);
    return router;
  }

  Future<void> close() async {
    final drafts = _pending.values.toList();
    _pending.clear();
    for (final draft in drafts) {
      draft.expiry.cancel();
      await _discard(draft.file);
    }
  }

  String _owner(Request req) {
    final who = requirePrincipal(req);
    return jsonEncode(
        [db.libraryId, db.generation, who.deviceId, who.sessionHash]);
  }

  static Future<void> _discard(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // BlobStore also cleans abandoned .blob- temp files at startup.
    }
  }

  int _revision(String key) => db.db.select(
      'SELECT COALESCE(MAX(server_seq),0) AS revision FROM notes WHERE book_key=?',
      [key]).single['revision'] as int;

  // Check legacy path-only books and converted TXT editions as well as
  // canonical keys. A trashed edition must never absorb a different book.
  String? _duplicate(String md5, String sha256) => db.db.select(
      'SELECT book_key FROM books WHERE book_key=? OR file_md5=? COLLATE NOCASE OR file_sha256=? LIMIT 1',
      ['md5:$md5', md5, sha256]).firstOrNull?['book_key'] as String?;

  static File stagedFile(Directory staging, String name) {
    final ext = name.toLowerCase().endsWith('.fb2.zip')
        ? '.fb2.zip'
        : p.extension(name).toLowerCase();
    return File(p.join(staging.path, 'edition$ext'));
  }

  /// A resumable upload owns its staging directory and persists the preview
  /// there across restarts. The legacy endpoint keeps its short-lived token.
  Future<Response> preview(Request req, String rawKey,
      {Directory? staging}) async {
    final key = decodePathParam(rawKey);
    final old = db.getBook(key);
    if (old == null ||
        old.record.isDeleted ||
        old.format == 'cbz' ||
        req.headers['x-anx-book-version'] != old.serverSeq.toString()) {
      return jsonError(409, 'book_changed', 'Reopen this book.');
    }
    final name = p.posix.basename(
        decodePathParam(req.headers['x-filename'] ?? '').replaceAll('\\', '/'));
    final ext = name.toLowerCase().endsWith('.fb2.zip')
        ? '.fb2.zip'
        : p.extension(name).toLowerCase();
    if (!BookImporter.supported(name) || ext == '.cbz') {
      return jsonError(400, 'invalid_edition', 'Unsupported edition.');
    }
    final token = const Uuid().v4();
    final file = staging == null
        ? File(p.join(store.tmpRoot, '.blob-edition-$token$ext'))
        : stagedFile(staging, name);
    var staged = false;
    try {
      final stream = uploadBody(req);
      final output = await file.open(mode: FileMode.write);
      try {
        var length = 0;
        await for (final chunk in stream) {
          length += chunk.length;
          await output.writeFrom(chunk);
        }
        if (await output.length() != length) {
          throw const FileSystemException('Incomplete temporary edition');
        }
      } finally {
        await output.close();
      }
      final digest =
          await store.ingestLocalFile(file, kind: 'book', inspectOnly: true);
      // A TXT book's stored EPUB and its original text have different hashes.
      final same = old.fileSha256 == digest.sha256 ||
          (old.fileSha256 == null || ext == '.txt') &&
              old.record.fileMd5?.toLowerCase() == digest.md5;
      final duplicate = _duplicate(digest.md5, digest.sha256);
      final repair = same &&
          old.fileSha256 == null &&
          key == 'md5:${digest.md5}' &&
          (old.format == CloudDatabase.inferFormat(name) ||
              (ext == '.txt' && old.format == 'epub'));
      if (same || duplicate != null) {
        staged = repair && staging != null;
        return jsonOk({
          if (staged) '_sha256': digest.sha256,
          'relation': repair
              ? 'repair'
              : same
                  ? 'same'
                  : 'duplicate',
          if (!same) 'otherTitle': db.getBook(duplicate!)?.record.title,
        });
      }
      try {
        await _validate(file, ext);
      } on FileSystemException {
        rethrow;
      } on Fb2Unavailable {
        return jsonError(503, 'fb2_unavailable', 'Local FB2 parser unavailable.');
      } catch (_) {
        final reason = switch (ext) {
          '.epub' => 'edition_epub_unreadable',
          '.pdf' => 'edition_pdf_unreadable',
          '.txt' => 'edition_txt_unreadable',
          _ => 'invalid_edition',
        };
        return jsonError(400, reason, 'Cannot validate the selected edition.');
      }
      if (db.getBook(key)?.serverSeq != old.serverSeq) throw const _Changed();
      final compatible = ext != '.txt' &&
          old.format == CloudDatabase.inferFormat(name) &&
          old.record.filePath.toLowerCase().endsWith(ext);
      final annotations = db.db.select(
          "SELECT COUNT(*) AS n FROM notes WHERE book_key=? AND is_deleted=0 AND type IN ('highlight','underline','bookmark')",
          [key]).single['n'];
      final revision = _revision(key);
      if (staging == null) {
        final expiry = Timer(const Duration(minutes: 10), () {
          _pending.remove(token);
          unawaited(_discard(file));
        });
        _pending[token] = _Preview(
            file, name, digest, _owner(req), old, revision, compatible, expiry);
      }
      staged = true;
      return jsonOk({
        'relation': 'new',
        if (staging == null) 'token': token,
        if (staging != null) ...{
          '_sha256': digest.sha256,
          '_md5': digest.md5,
          '_noteRevision': revision,
        },
        'compatible': compatible,
        'noteCount': db.getBook(key)!.noteCount,
        'annotationCount': annotations,
      });
    } on _Changed {
      return jsonError(409, 'book_changed', 'Reopen this book.');
    } on FileSystemException {
      return jsonError(507, 'upload_write_failed', 'Cannot store this file.');
    } on UploadFailure catch (e) {
      return e.response();
    } catch (_) {
      return jsonError(
          400, 'invalid_edition', 'Cannot read the selected edition.');
    } finally {
      if (!staged) await _discard(file);
    }
  }

  Future<Response> _finish(Request req, String rawKey) async {
    final key = decodePathParam(rawKey);
    final body = await readJsonBody(req, maxBytes: 4096);
    final token = body['token'];
    final draft = _pending[token];
    if (draft == null ||
        draft.source.record.bookKey != key ||
        draft.owner != _owner(req)) {
      return jsonError(409, 'expired_edition', 'Preview expired.');
    }
    _pending.remove(token);
    draft.expiry.cancel();
    try {
      if (req.method == 'DELETE') return jsonOk({'cancelled': true});
      return await saveEdition(req,
          key: key,
          version: draft.source.serverSeq,
          name: draft.name,
          file: draft.file,
          expectedSha256: draft.digest.sha256,
          expectedMd5: draft.digest.md5,
          noteRevision: draft.noteRevision,
          compatible: draft.compatible,
          progress: body['copyProgress'] == true,
          notes: body['copyNotes'] == true);
    } finally {
      await _discard(draft.file);
    }
  }

  Future<Response> saveEdition(
    Request req, {
    required String key,
    required int version,
    required String name,
    required File file,
    required String expectedSha256,
    required String expectedMd5,
    required int noteRevision,
    required bool compatible,
    required bool progress,
    required bool notes,
    void Function(Map<String, dynamic>)? onCommitted,
  }) async {
    final who = requirePrincipal(req);
    final owner = _owner(req);
    try {
      final source = db.getBook(key);
      if (source == null || source.serverSeq != version) throw const _Changed();
      if ((progress || notes) && !compatible) {
        return jsonError(400, 'incompatible_edition', 'Incompatible locators.');
      }
      void check() {
        if (_owner(req) != owner ||
            db.getBook(key)?.serverSeq != version ||
            notes && _revision(key) != noteRevision ||
            _duplicate(expectedMd5, expectedSha256) != null)
          throw const _Changed();
      }

      check();
      final plain = name.toLowerCase().endsWith('.txt');
      final original = await store.putStream(file.openRead(),
          kind: plain ? 'source' : 'book',
          originalFileName: name,
          expectedSha256: expectedSha256);
      var bookFile = original;
      if (plain) {
        final epub = await BookImporter.convertText(
            File(store.absolutePath(original.relPath)),
            name,
            store.tmpRoot,
            original.md5);
        try {
          bookFile = await store.ingestLocalFile(epub, kind: 'book');
        } finally {
          await _discard(epub);
        }
      }
      final saved = await db.writeTxn(() {
        check();
        if (plain && _duplicate(bookFile.md5, bookFile.sha256) != null)
          throw const _Changed();
        final newKey =
            SyncKeyBuilder.bookKey(fileMd5: original.md5, filePath: name);
        final old = source.record;
        final now = DateTime.now().toUtc().toIso8601String();
        final stamp =
            db.nextServerHlc(nodeId: who.deviceId, observe: old.maxHlc);
        db.registerBlob(bookFile);
        if (plain) {
          db.registerBlob(original);
          db.db.execute(
              'INSERT INTO book_sources(book_key,sha256,filename) VALUES(?,?,?)',
              [newKey, original.sha256, name]);
        }
        final record = SyncBookRecord(
          bookKey: newKey,
          fileMd5: original.md5,
          filePath: 'file/${bookFile.sha256}${bookFile.ext}',
          title: '${old.title}（新版）',
          author: old.author,
          description: old.description,
          rating: old.rating,
          coverPath: old.coverPath,
          groupKey: old.groupKey,
          createTimeIso: now,
          metaHlc: stamp,
          lastReadPosition: progress ? old.lastReadPosition : '',
          readingPercentage: progress ? old.readingPercentage : 0,
          progressUpdateTimeIso: progress ? old.progressUpdateTimeIso : now,
          progressHlc: progress ? stamp : HlcTimestamp.zero,
          isDeleted: false,
          deleteHlc: stamp,
        );
        db.upsertMergedBookInTxn(record,
            sourceDevice: who.deviceId,
            fileSha256: bookFile.sha256,
            coverSha256: source.coverSha256);
        if (notes) {
          for (final row in db.listNotes(bookKey: key)) {
            final note = row.record;
            final id = SyncKeyBuilder.noteKey(
                bookKey: newKey,
                type: note.type,
                cfi: note.cfi,
                createTimeIso: note.createTimeIso,
                content: note.content);
            if (db.getNote(id) != null) throw const _Changed();
            // Keep thread identities, conflict heads and quoted-edition sources.
            db.upsertMergedNoteInTxn(
                SyncNoteRecord.fromJson({
                  ...note.toJson(),
                  'noteKey': id,
                  'bookKey': newKey,
                }),
                sourceDevice: who.deviceId);
          }
        }
        final result = db.getBook(newKey)!;
        onCommitted?.call(result.toApiJson());
        return result;
      });
      events.publish(CloudSyncEvent(
          seq: db.latestSeq,
          sourceDevice: who.deviceId,
          sourceName: who.deviceName,
          changes: [
            {
              'type': 'book.imported',
              'bookKey': saved.record.bookKey,
              'title': saved.record.title
            }
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch));
      return jsonOk(saved.toApiJson(), status: 201);
    } on _Changed {
      return jsonError(
          409, 'edition_changed', 'Book, notes or target edition changed.');
    } on FormatException {
      return jsonError(409, 'edition_changed', 'File changed.');
    }
  }

  Future<void> _validate(File file, String ext) async {
    switch (ext) {
      case '.epub':
        await validateEpub(file.path);
      case '.pdf':
        if ((await PdfTools.thumbnail(file.path, 1)).isEmpty)
          throw const FormatException();
      case '.txt':
        await BookImporter.validateText(file);
      default:
        await BookImporter.validateDocument(file, ext);
    }
  }
}
