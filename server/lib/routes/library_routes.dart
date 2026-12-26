import 'dart:io';
import 'dart:typed_data';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../storage/blob_store.dart';
import '../storage/comic_archive.dart';
import '../storage/epub_metadata.dart';
import 'api_helpers.dart';

class LibraryRoutes {
  LibraryRoutes({
    required this.db,
    required this.blobStore,
    required this.eventBus,
    ComicArchiveService? comics,
  }) : comics = comics ?? ComicArchiveService();

  final CloudDatabase db;
  final BlobStore blobStore;
  final CloudEventBus eventBus;
  final ComicArchiveService comics;

  Router get router {
    final r = Router();
    r.get('/api/books', _listBooks);
    r.post('/api/books/import', _importBook);
    r.get('/api/books/<bookKey>', _getBook);
    r.patch('/api/books/<bookKey>', _patchBook);
    r.delete('/api/books/<bookKey>', _deleteBook);
    r.post('/api/books/<bookKey>/restore', _restoreBook);
    r.patch('/api/books/<bookKey>/progress', _updateProgress);
    r.post('/api/books/<bookKey>/reading-time', _addReadingTime);
    r.get('/api/books/<bookKey>/file/<fileName>', _serveBookFileNamed);
    r.add('HEAD', '/api/books/<bookKey>/file/<fileName>', _serveBookFileNamed);
    r.get('/api/books/<bookKey>/file', _serveBookFile);
    r.add('HEAD', '/api/books/<bookKey>/file', _serveBookFile);
    r.get('/api/books/<bookKey>/cover', _serveCover);
    r.add('HEAD', '/api/books/<bookKey>/cover', _serveCover);
    r.get('/api/assets/<kind>', _listAssets);
    r.post('/api/assets/<kind>', _uploadAsset);
    r.get('/api/assets/<kind>/<name>', _serveAsset);
    r.delete('/api/assets/<kind>/<name>', _deleteAsset);
    return r;
  }

  Response _listBooks(Request req) {
    final qp = req.url.queryParameters;
    final books = db.listBooks(
      includeDeleted: qp['deleted'] == '1' || qp['deleted'] == 'true',
      groupKey: qp['groupKey'],
      tagKey: qp['tagKey'],
      format: qp['format'],
      query: qp['q'],
      sort: qp['sort'] ?? 'recent',
    );
    return jsonOk({
      'latestSeq': db.latestSeq,
      'books': books.map((b) => b.toApiJson()).toList(),
    });
  }

  Response _getBook(Request req, String rawBookKey) {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    return jsonOk(book.toApiJson());
  }

  Future<Response> _importBook(Request req) async {
    final principal = requirePrincipal(req);
    final contentType = req.headers['content-type'] ?? '';
    String fileName = req.headers['x-filename'] != null
        ? Uri.decodeComponent(req.headers['x-filename']!)
        : 'book.epub';
    Uint8List? bytes;

    if (contentType.toLowerCase().startsWith('multipart/form-data')) {
      final boundary = _extractBoundary(contentType);
      if (boundary == null) {
        return jsonError(400, 'invalid_multipart', 'Missing multipart boundary.');
      }
      final transformer = MimeMultipartTransformer(boundary);
      await for (final part in transformer.bind(req.read())) {
        final cd = part.headers['content-disposition'] ?? '';
        final match = RegExp(r'''filename\*?=(?:UTF-8''|")?([^";]+)''')
            .firstMatch(cd);
        if (match != null) {
          fileName = Uri.decodeComponent(match.group(1)!.replaceAll('"', ''));
          final chunks = BytesBuilder(copy: false);
          await for (final c in part) {
            chunks.add(c);
          }
          bytes = chunks.takeBytes();
          break;
        }
      }
    } else {
      final chunks = BytesBuilder(copy: false);
      await for (final c in req.read()) {
        chunks.add(c);
      }
      bytes = chunks.takeBytes();
    }

    if (bytes == null || bytes.isEmpty) {
      return jsonError(400, 'empty_file', 'Uploaded book file is empty.');
    }

    final safeName = p.basename(fileName).replaceAll(RegExp(r'[\r\n/\\]'), '_');
    final format = CloudDatabase.inferFormat(safeName);
    final bookBlob = await blobStore.putBytes(
      bytes,
      kind: 'book',
      originalFileName: safeName,
    );

    String title = p.basenameWithoutExtension(safeName);
    String author = '';
    String? description;
    StoredBlob? coverBlob;

    if (format == 'epub') {
      final meta =
          EpubMetadataExtractor.extract(bytes, fallbackFileName: safeName);
      title = meta.title;
      author = meta.author;
      description = meta.description;
      if (meta.coverBytes != null && meta.coverBytes!.isNotEmpty) {
        coverBlob = await blobStore.putBytes(
          meta.coverBytes!,
          kind: 'cover',
          originalFileName: 'cover${meta.coverExt ?? '.png'}',
        );
      }
    } else if (format == 'cbz') {
      final cover = comics.extractCover(
        filePath: blobStore.absolutePath(bookBlob.relPath),
        cacheKey: bookBlob.sha256,
      );
      if (cover != null && cover.bytes.isNotEmpty) {
        coverBlob = await blobStore.putBytes(
          cover.bytes,
          kind: 'cover',
          originalFileName: 'cover${cover.ext}',
        );
      }
    }

    final bookKey = SyncKeyBuilder.bookKey(
      fileMd5: bookBlob.md5,
      filePath: 'file/$safeName',
      title: title,
    );
    final nowIso = DateTime.now().toUtc().toIso8601String();
    final groupKey = req.url.queryParameters['groupKey'] ?? 'group:root';

    final (seq, saved) = await db.writeTxn(() {
      db.registerBlob(bookBlob);
      if (coverBlob != null) db.registerBlob(coverBlob);

      final existing = db.getBook(bookKey);
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing?.record.maxHlc,
      );
      final incoming = SyncBookRecord(
        bookKey: bookKey,
        fileMd5: bookBlob.md5,
        title: title,
        author: author,
        description: description,
        coverPath: coverBlob != null ? 'cover/${coverBlob.sha256}${coverBlob.ext}' : '',
        filePath: 'file/$safeName',
        rating: existing?.record.rating ?? 0.0,
        groupKey: existing?.record.groupKey ?? groupKey,
        createTimeIso: existing?.record.createTimeIso ?? nowIso,
        metaHlc: hlc,
        lastReadPosition: existing?.record.lastReadPosition ?? '',
        readingPercentage: existing?.record.readingPercentage ?? 0.0,
        progressUpdateTimeIso: existing?.record.progressUpdateTimeIso ?? nowIso,
        progressHlc: existing?.record.progressHlc ?? HlcTimestamp.zero,
        isDeleted: false,
        deleteHlc: hlc,
      );
      final (_, _, newSeq) = db.upsertMergedBookInTxn(
        incoming,
        sourceDevice: principal.deviceId,
        fileSha256: bookBlob.sha256,
        coverSha256: coverBlob?.sha256,
        formatOverride: format,
      );
      return (newSeq, db.getBook(bookKey)!);
    });

    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'book.imported', 'bookKey': bookKey, 'title': title},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    return jsonOk(saved.toApiJson(), status: 201);
  }

  Future<Response> _patchBook(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final existing = db.getBook(bookKey);
    if (existing == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final body = await readJsonBody(req);
    final (seq, updated) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.metaHlc,
      );
      final next = existing.record.copyWith(
        title: body['title']?.toString(),
        author: body['author']?.toString(),
        description: body.containsKey('description')
            ? body['description']?.toString()
            : existing.record.description,
        rating: (body['rating'] as num?)?.toDouble(),
        groupKey: body['groupKey']?.toString(),
        metaHlc: hlc,
      );
      final (_, _, newSeq) = db.upsertMergedBookInTxn(
        next,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getBook(bookKey)!);
    });
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'book.updated', 'bookKey': bookKey, 'title': updated.record.title},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(updated.toApiJson());
  }

  Future<Response> _updateProgress(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final existing = db.getBook(bookKey);
    if (existing == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final body = await readJsonBody(req);
    final position = body['lastReadPosition']?.toString();
    final pct = (body['readingPercentage'] as num?)?.toDouble();
    if (position == null || pct == null || !pct.isFinite) {
      return jsonError(
        400,
        'invalid_progress',
        'lastReadPosition and finite readingPercentage are required.',
      );
    }
    final clampedPct = pct.clamp(0.0, 1.0);
    final nowIso = DateTime.now().toUtc().toIso8601String();

    final (seq, changed, updated) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.progressHlc,
      );
      final next = existing.record.copyWith(
        lastReadPosition: position,
        readingPercentage: clampedPct,
        progressUpdateTimeIso: nowIso,
        progressHlc: hlc,
      );
      final (_, didChange, newSeq) = db.upsertMergedBookInTxn(
        next,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, didChange, db.getBook(bookKey)!);
    });

    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'book.progress',
              'bookKey': bookKey,
              'title': updated.record.title,
              'lastReadPosition': updated.record.lastReadPosition,
              'readingPercentage': updated.record.readingPercentage,
              'chapterTitle': body['chapterTitle']?.toString(),
            },
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    return jsonOk(updated.toApiJson());
  }

  Future<Response> _addReadingTime(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    if (db.getBook(bookKey) == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final body = await readJsonBody(req);
    final delta = (body['deltaSeconds'] as num?)?.toInt() ?? 0;
    if (delta <= 0 || delta > 86400) {
      return jsonError(400, 'invalid_delta', 'deltaSeconds must be in 1..86400.');
    }
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final date = body['date']?.toString().trim();
    final validDate =
        (date != null && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date))
            ? date
            : today;
    final idempotencyKey = body['idempotencyKey']?.toString();

    final (seq, changed) = await db.writeTxn(() {
      return db.addReadingSecondsDeltaInTxn(
        deviceId: principal.deviceId,
        bookKey: bookKey,
        date: validDate,
        deltaSeconds: delta,
        idempotencyKey: idempotencyKey,
      );
    });

    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'reading_time.updated',
              'bookKey': bookKey,
              'date': validDate,
            },
          ],
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    }
    return jsonOk({
      'ok': true,
      'seq': seq,
      'totalReadingSeconds': db.getBook(bookKey)?.totalReadingSeconds ?? 0,
    });
  }

  Future<Response> _deleteBook(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final existing = db.getBook(bookKey);
    if (existing == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final (seq, updated) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.deleteHlc,
      );
      final next = existing.record.copyWith(
        isDeleted: true,
        deleteHlc: hlc,
        explicitDelete: true,
        deletedAtMs: nowMs,
      );
      final (_, _, newSeq) = db.upsertMergedBookInTxn(
        next,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getBook(bookKey)!);
    });
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'book.deleted', 'bookKey': bookKey},
        ],
        timestampMs: nowMs,
      ),
    );
    return jsonOk(updated.toApiJson());
  }

  Future<Response> _restoreBook(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final existing = db.getBook(bookKey);
    if (existing == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    final (seq, updated) = await db.writeTxn(() {
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: existing.record.deleteHlc,
      );
      final next = existing.record.copyWith(
        isDeleted: false,
        deleteHlc: hlc,
        explicitDelete: false,
      );
      final (_, _, newSeq) = db.upsertMergedBookInTxn(
        next,
        sourceDevice: principal.deviceId,
      );
      return (newSeq, db.getBook(bookKey)!);
    });
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'book.restored', 'bookKey': bookKey},
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(updated.toApiJson());
  }

  Future<Response> _serveBookFileNamed(
    Request req,
    String rawBookKey,
    String fileName,
  ) =>
      _serveBookFile(req, rawBookKey);

  Future<Response> _serveBookFile(Request req, String rawBookKey) async {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null || book.fileSha256 == null) {
      return jsonError(404, 'file_not_found', 'Book file is not available.');
    }
    final blob = db.getBlobBySha256(book.fileSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Book blob missing on server.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    return serveFileWithRange(
      req,
      file,
      mimeType: blob['mime_type'] as String,
      etag: blob['sha256'] as String,
    );
  }

  Future<Response> _serveCover(Request req, String rawBookKey) async {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null || book.coverSha256 == null) {
      return jsonError(404, 'cover_not_found', 'Cover not found.');
    }
    final blob = db.getBlobBySha256(book.coverSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Cover blob missing.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    return serveFileWithRange(
      req,
      file,
      mimeType: blob['mime_type'] as String,
      etag: blob['sha256'] as String,
    );
  }

  static const _allowedAssetKinds = {'font', 'bgimg', 'vector'};

  Response _listAssets(Request req, String kind) {
    if (!_allowedAssetKinds.contains(kind)) {
      return jsonError(
        400,
        'invalid_kind',
        'Supported asset kinds: font, bgimg, vector',
      );
    }
    final rows = db.db.select(
      '''
      SELECT a.name, a.blob_sha256, a.created_at_ms, b.size_bytes, b.mime_type
      FROM assets_registry a
      JOIN blobs b ON b.sha256 = a.blob_sha256
      WHERE a.kind = ?
      ORDER BY LOWER(a.name) ASC
      ''',
      [kind],
    );
    return jsonOk({
      'kind': kind,
      'items': [
        for (final r in rows)
          {
            'name': r['name'],
            'sha256': r['blob_sha256'],
            'sizeBytes': r['size_bytes'],
            'mimeType': r['mime_type'],
            'url': '/api/assets/$kind/${Uri.encodeComponent(r['name'] as String)}',
          },
      ],
    });
  }

  Future<Response> _uploadAsset(Request req, String kind) async {
    if (!_allowedAssetKinds.contains(kind)) {
      return jsonError(
        400,
        'invalid_kind',
        'Supported asset kinds: font, bgimg, vector',
      );
    }
    final rawName = req.headers['x-filename'];
    if (rawName == null || rawName.trim().isEmpty) {
      return jsonError(400, 'missing_filename', 'X-Filename header is required.');
    }
    final safeName =
        p.basename(Uri.decodeComponent(rawName)).replaceAll(RegExp(r'[\r\n/\\]'), '_');
    final blob = await blobStore.putStream(
      req.read(),
      kind: kind,
      originalFileName: safeName,
    );
    await db.writeTxn(() {
      db.registerBlob(blob);
      db.db.execute(
        '''
        INSERT OR REPLACE INTO assets_registry(kind, name, blob_sha256, created_at_ms)
        VALUES (?, ?, ?, ?)
        ''',
        [kind, safeName, blob.sha256, DateTime.now().millisecondsSinceEpoch],
      );
    });
    return jsonOk(
      {
        'name': safeName,
        'sha256': blob.sha256,
        'sizeBytes': blob.sizeBytes,
        'url': '/api/assets/$kind/${Uri.encodeComponent(safeName)}',
      },
      status: 201,
    );
  }

  Future<Response> _serveAsset(Request req, String kind, String rawName) async {
    final name = decodePathParam(rawName);
    final rows = db.db.select(
      '''
      SELECT b.rel_path, b.mime_type, b.sha256
      FROM assets_registry a
      JOIN blobs b ON b.sha256 = a.blob_sha256
      WHERE a.kind = ? AND a.name = ?
      ''',
      [kind, name],
    );
    if (rows.isEmpty) {
      return jsonError(404, 'asset_not_found', 'Asset not found.');
    }
    final r = rows.first;
    final file = File(blobStore.absolutePath(r['rel_path'] as String));
    return serveFileWithRange(
      req,
      file,
      mimeType: r['mime_type'] as String,
      etag: r['sha256'] as String,
    );
  }

  Future<Response> _deleteAsset(Request req, String kind, String rawName) async {
    final name = decodePathParam(rawName);
    await db.writeTxn(() {
      db.db.execute(
        'DELETE FROM assets_registry WHERE kind = ? AND name = ?',
        [kind, name],
      );
    });
    return jsonOk({'ok': true});
  }

  static String? _extractBoundary(String contentType) {
    final match = RegExp(r'boundary=(?:"([^"]+)"|([^;\s]+))', caseSensitive: false)
        .firstMatch(contentType);
    return match?.group(1) ?? match?.group(2);
  }
}
