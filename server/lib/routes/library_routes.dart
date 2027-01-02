import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_sync_core/anx_sync_core.dart' show SyncBookRecord;
import 'package:anx_sync_core/cover_format.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../events/event_bus.dart';
import '../storage/blob_store.dart';
import '../storage/fb2_document.dart';
import '../storage/comic_archive.dart';
import '../storage/cover_thumbnails.dart';
import '../storage/epub_metadata.dart';
import '../storage/pdf_tools.dart';
import '../import/book_importer.dart';
import '../services/shelf_cabinets.dart';
import 'api_helpers.dart';
import 'book_trash.dart';
import 'import_results.dart';
import 'scan_import.dart';
import 'taxonomy_routes.dart';
import 'upload_body.dart';

class _VectorCleared implements Exception {
  const _VectorCleared();
}

class LibraryRoutes {
  LibraryRoutes({
    required this.db,
    required this.blobStore,
    required this.eventBus,
    ComicArchiveService? comics,
    String importDir = '/import',
  })  : comics = comics ?? ComicArchiveService(),
        _scan = ScanImport(importDir);

  final ScanImport _scan;

  final CloudDatabase db;
  final BlobStore blobStore;
  final CloudEventBus eventBus;
  final ComicArchiveService comics;
  final _thumbnails = CoverThumbnails();
  late final _importer = BookImporter(db, blobStore, comics);

  Router get router {
    final r = Router();
    r.post('/api/browser/cache/clear', (Request req) {
      // Only remove the HTTP cache. Clearing storage or cookies would
      // discard unsent reading records or sign the browser out.
      return jsonOk({'ok': true}, headers: {'clear-site-data': '"cache"'});
    });
    r.get('/api/books', _listBooks);
    r.post('/api/books/import', importBook);
    r.post('/api/books/trash',
        (Request req) => changeBookTrash(req, db, eventBus));
    r.post('/api/import/scan', _scan.list);
    r.post('/api/import/selected',
        (Request req) => importBook(req, scanned: true));
    r.get('/api/books/<bookKey>', _getBook);
    r.patch('/api/books/<bookKey>', _patchBook);
    r.delete('/api/books/<bookKey>', _deleteBook);
    r.post('/api/books/<bookKey>/restore', _restoreBook);
    r.patch('/api/books/<bookKey>/progress', _updateProgress);
    r.post('/api/books/<bookKey>/opened', _recordOpen);
    r.post('/api/books/<bookKey>/reading-time', _addReadingTime);
    r.get('/api/books/<bookKey>/file/<fileName>', _serveBookFileNamed);
    r.add('HEAD', '/api/books/<bookKey>/file/<fileName>', _serveBookFileNamed);
    r.get('/api/books/<bookKey>/original', _serveOriginal);
    r.add('HEAD', '/api/books/<bookKey>/original', _serveOriginal);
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

  // Same portable book key as the native rule editor and reading proposals.
  String _replacementScope(String key) =>
      sha256.convert(utf8.encode(jsonEncode(key))).toString();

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
    final now = DateTime.now().millisecondsSinceEpoch;
    final textSources = db.db
        .select('SELECT book_key FROM book_sources')
        .map((row) => row['book_key'])
        .toSet();
    return jsonOk({
      'latestSeq': db.latestSeq,
      'books': [
        for (final book in books)
          if (!book.record.isDeleted || book.record.daysInTrashLeft(now) > 0)
            {
              ...book.toApiJson(),
              if (qp['replacementScopes'] == '1')
                'replacementScope': _replacementScope(book.record.bookKey),
              if (textSources.contains(book.record.bookKey))
                'convertedFromTxt': true,
              if (book.record.isDeleted)
                'daysLeft': book.record.daysInTrashLeft(now)
            }
      ],
    });
  }

  Response _getBook(Request req, String rawBookKey) {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    return jsonOk({
      ...book.toApiJson(),
      'replacementScope': _replacementScope(bookKey),
      'latestSeq': db.latestSeq,
    });
  }

  Future<Response> importBook(
    Request req, {
    bool scanned = false,
    int? repairVersion,
    void Function(Map<String, dynamic>)? onCommitted,
  }) async {
    final timer = Stopwatch()..start();
    var received = 0;
    Map<String, String> timing() => {
          'server-timing':
              'receive;dur=$received, process;dur=${timer.elapsedMilliseconds - received}',
        };
    final principal = requirePrincipal(req);
    final contentType = req.headers['content-type'] ?? '';
    final group = req.url.queryParameters['groupKey'] ?? 'group:root';
    final expected = req.url.queryParameters['groupCreatedAt'];
    final cabinetPath = req.url.queryParameters['cabinetPath'];
    if (cabinetPath != null &&
        (scanned || group != 'group:root' || req.url.queryParameters.containsKey('repairKey'))) {
      return jsonError(400, 'invalid_cabinet', 'Invalid import target.');
    }
    final cabinets = ShelfCabinets(db);
    void checkDestination(String name) {
      if (cabinetPath != null &&
          cabinets.destination(cabinetPath, CloudDatabase.inferFormat(name)) == null) {
        throw const ImportTargetChanged.folder();
      }
    }

    Stream<List<int>> timed(Stream<List<int>> source, String name) async* {
      yield* source;
      received = timer.elapsedMilliseconds;
      // A folder may disappear while the body is arriving. Detect this
      // before promoting the temporary file, and recheck at commit.
      checkDestination(name);
    }

    int? cabinetRevision;
    final created =
        group == 'group:root' ? null : BookImporter.folderCreatedAt(db, group);
    if (group != 'group:root' &&
        (created == null || expected != null && expected != created)) {
      return jsonError(409, 'group_changed', 'Folder has changed.');
    }
    final CloudBookRow saved;
    final bool repaired;
    BookForm? form;
    String? acceptedName;
    // Resumable uploads record their own receipt in the commit transaction.
    // The scan endpoint and older single-POST clients have no upload row.
    void record(Map<String, dynamic> result) {
      if (principal.viaCookie && onCommitted == null && acceptedName != null) {
        ImportResults.save(db, acceptedName, result,
            source: scanned ? 'scan' : 'shelf');
      }
    }

    try {
      final String fileName;
      final Stream<List<int>> input;
      if (scanned) {
        final selected = await _scan.selected(req);
        fileName = selected.name;
        input = selected.input;
      } else {
        final multipart =
            contentType.toLowerCase().startsWith('multipart/form-data');
        if (multipart) {
          form = BookForm(uploadBody(req, multipart: true),
              _extractBoundary(contentType) ?? '');
        }
        fileName = form == null
            ? uploadName(req.headers['x-filename'] ?? 'book.epub')
            : await form.firstFile();
        input = form == null
            ? uploadBody(req)
            : checkedUpload(form.file(),
                limit: maxUploadBytes,
                expected: uploadSize(req.headers['x-anx-file-size'], maxUploadBytes));
      }
      checkDestination(fileName);
      acceptedName = fileName;
      final result = await _importer.add(
        fileName: fileName,
        upload: timed(input, fileName),
        repairKey: scanned ? null : req.url.queryParameters['repairKey'],
        device: principal.deviceId,
        groupKey: group,
        groupCreatedAt: created,
        onCommitted: (previous, book, repaired) {
          if (repairVersion != null && previous?.serverSeq != repairVersion) {
            throw const ImportTargetChanged.book();
          }
          if (!repaired) {
            cabinetRevision = cabinets.importBook(previous, book, cabinetPath);
          }
          final result = {...book.toApiJson(), if (repaired) 'repaired': true};
          onCommitted?.call(result);
          record(result);
        },
      );
      saved = result.book;
      repaired = result.repaired;
      if (!result.added) {
        final duplicate = {...saved.toApiJson(), 'alreadyExists': true};
        record(duplicate);
        return jsonOk(duplicate, headers: timing());
      }
    } on UploadFailure catch (e) {
      record({'error': e.code});
      return e.response();
    } on Fb2Unavailable {
      record({'error': 'fb2_unavailable'});
      return jsonError(503, 'fb2_unavailable', 'Local FB2 parser unavailable.');
    } on FileSystemException {
      record({'error': 'upload_write_failed'});
      return jsonError(507, 'upload_write_failed', 'Cannot store this file.');
    } on IOException {
      record({'error': 'upload_interrupted'});
      return jsonError(400, 'upload_interrupted', 'Upload interrupted.');
    } on ImportTargetChanged catch (e) {
      record({'error': e.code});
      return jsonError(409, e.code, e.message);
    } on FormatException catch (e) {
      final code = e.message == 'Different edition' ? 'different_edition' : 'invalid_book';
      record({'error': code});
      return jsonError(400, code, e.message);
    } finally {
      await form?.cancel();
    }
    if (cabinetRevision != null) eventBus.publishCabinets(cabinetRevision!);
    final seq = saved.serverSeq;
    final bookKey = saved.record.bookKey;
    final title = saved.record.title;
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

    return jsonOk({...saved.toApiJson(), if (repaired) 'repaired': true},
        status: 201, headers: timing());
  }

  // Re-read the immutable edition, never an old user-selected cover blob.
  Future<StoredBlob?> _originalCover(CloudBookRow book) async {
    final hash = book.fileSha256;
    final blob = hash == null ? null : db.getBlobBySha256(hash);
    if (blob == null || hash == null) return null;
    final path = blobStore.absolutePath(blob['rel_path'] as String);
    late final Uint8List? bytes;
    late final String ext;
    try {
      switch (book.format) {
        case 'epub':
          final meta =
              EpubMetadataExtractor.fromFile(path, book.record.filePath);
          bytes = meta.coverBytes;
          ext = meta.coverExt ?? '.png';
        case 'cbz':
          final page = await comics.extractCover(filePath: path, cacheKey: hash);
          bytes = page?.bytes;
          ext = page?.ext ?? '.png';
        case 'pdf':
          bytes = await PdfTools.thumbnail(path, 1);
          ext = '.jpg';
        default:
          return null;
      }
      if (bytes == null || bytes.isEmpty) return null;
      if (!hasSvgRoot(bytes)) {
        final info = img.findDecoderForData(bytes)?.startDecode(bytes);
        if (info == null || info.width <= 0 || info.height <= 0) return null;
      }
    } catch (_) {
      return null;
    }
    return blobStore.putBytes(bytes,
        kind: 'cover', originalFileName: 'cover$ext');
  }

  Future<Response> _patchBook(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final existing = db.getBook(bookKey);
    if (existing == null) {
      return jsonError(404, 'book_not_found', 'Book not found.');
    }
    // Decode on the wire, so a long description and its cover don't require
    // retaining separate copies of the entire encoded request.
    final Map<String, dynamic> body;
    try {
      final decoded = await json.decoder.bind(utf8.decoder.bind(req.read())).single;
      if (decoded is! Map<String, dynamic>) {
        return jsonError(400, 'invalid_book', 'Invalid fields.');
      }
      body = decoded;
    } on FormatException {
      return jsonError(400, 'invalid_book', 'Invalid book details.');
    }
    final title = body['title']?.toString().trim();
    final rating = body['rating'];
    if (title == '' ||
        rating != null && (rating is! num || rating < 0 || rating > 5)) {
      return jsonError(400, 'invalid_book', 'Check title and rating.');
    }
    final add = (body['addTags'] as List? ?? const []).cast<String>().toSet();
    final remove =
        (body['removeTags'] as List? ?? const []).cast<String>().toSet();
    final group = body['groupKey']?.toString();
    final restore = body['restoreCover'] == true;
    final checkCover = restore || body.containsKey('expectedCoverSha256');
    bool changed(CloudBookRow book) =>
        book.record.isDeleted ||
        body['metaHlc'] != book.record.metaHlc.encode() ||
        body['expectedFileSha256'] != book.fileSha256 ||
        body['expectedCoverSha256'] != book.coverSha256;
    StoredBlob? cover;
    if (checkCover && changed(existing)) {
      return jsonError(409, 'book_changed', 'Book or cover changed.');
    }
    if (restore) {
      if (body['coverJpeg'] != null) {
        return jsonError(400, 'invalid_cover', 'Choose one cover source.');
      }
      cover = await _originalCover(existing);
      if (cover == null) {
        return jsonError(
            422, 'no_original_cover', 'No readable original cover.');
      }
    } else if (body['coverJpeg'] != null) {
      final image = base64Decode(body['coverJpeg'] as String);
      final info = img.JpegDecoder().startDecode(image);
      if (info == null ||
          info.width < 1 ||
          info.height < 1 ||
          info.width > 1600 ||
          info.height > 1600 ||
          image[image.length - 2] != 255 ||
          image.last != 217) {
        return jsonError(400, 'invalid_cover', 'A JPEG cover is required.');
      }
      cover = await blobStore.putBytes(image,
          kind: 'cover', originalFileName: 'cover.jpg');
    }
    final updated = await db.writeTxn(() {
      final row = db.getBook(bookKey);
      if (row == null || (checkCover && changed(row))) return null;
      final current = row.record;
      if (current.isDeleted ||
          (body['metaHlc'] != null &&
              body['metaHlc'] != current.metaHlc.encode()) ||
          (group != null &&
              group != current.groupKey &&
              !db.acceptsGroup(group, row.format)) ||
          (add.isNotEmpty &&
              !db.listTags().map((t) => t.tagKey).toSet().containsAll(add)))
        return null;
      if (cover != null) db.registerBlob(cover);
      final next = current.copyWith(
        title: title,
        author: body['author']?.toString(),
        description: body['description']?.toString(),
        rating: (rating as num?)?.toDouble(),
        groupKey: group,
        coverPath: cover == null ? null : 'cover/${cover.sha256}${cover.ext}',
      );
      if (!current.metaEquals(next) || cover != null) {
        db.upsertMergedBookInTxn(
            next.copyWith(
                metaHlc: db.nextServerHlc(
                    nodeId: principal.deviceId, observe: current.metaHlc)),
            sourceDevice: principal.deviceId,
            coverSha256: cover?.sha256);
      }
      for (final tag in add.union(remove)) {
        TaxonomyRoutes.setTagInTxn(
            db, principal.deviceId, bookKey, tag, add.contains(tag));
      }
      return db.getBook(bookKey)!;
    });
    if (updated == null)
      return jsonError(409, 'book_changed', 'Book or classification changed.');
    final seq = db.latestSeq;
    eventBus.publish(
      CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {
            'type': 'book.updated',
            'bookKey': bookKey,
            'title': updated.record.title
          },
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    return jsonOk(updated.toApiJson());
  }

  Future<Response> _recordOpen(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final body = await readJsonBody(req);
    final readAt = SyncBookRecord.absoluteTime(body['readAt']?.toString());
    if (readAt == null) {
      return jsonError(
          400, 'invalid_read_time', 'An absolute read time is required.');
    }
    // Normalize skew in the transaction so a retry uses the same receipt.
    final when = readAt.toIso8601String();
    final tab = req.headers['x-anx-tab'];
    Map<String, dynamic>? event;
    final result = await db.writeTxn(() {
      final current = db.getBook(bookKey);
      if (current == null ||
          current.record.isDeleted ||
          body['fileSha256'] != null &&
              body['fileSha256'] != current.fileSha256) {
        return null;
      }
      final recent =
          SyncBookRecord.latestReadAt(current.record.lastReadAtIso, when);
      if (recent == current.record.lastReadAtIso) return current;
      db.upsertMergedBookInTxn(
        current.record.copyWith(lastReadAtIso: recent),
        sourceDevice: principal.deviceId,
        sourceTab:
            tab != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(tab) ? tab : null,
        onChange: (value) => event = value,
      );
      return db.getBook(bookKey);
    });
    if (result == null)
      return jsonError(404, 'book_not_found', 'Book not found.');
    if (event != null) {
      eventBus.publish(CloudSyncEvent(
        seq: result.serverSeq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [event!],
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      ));
    }
    // Never return a location receipt for an open-only operation.
    return jsonOk({
      'lastReadAtIso': result.record.lastReadAtIso,
      'serverSeq': result.serverSeq,
    });
  }

  Future<Response> _updateProgress(Request req, String rawBookKey) async {
    final principal = requirePrincipal(req);
    final bookKey = decodePathParam(rawBookKey);
    final body = await readJsonBody(req);
    if (!body.containsKey('fileSha256') && db.getBook(bookKey) == null) {
      return _readingBookUnavailable(body);
    }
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
    final now = DateTime.now().toUtc();
    final readAt = SyncBookRecord.absoluteTime(body['readAt']?.toString());
    final resolution = body['resolveProgressHlc'];
    final expected = resolution ?? body['baseProgressHlc'];
    final when = resolution != null || readAt == null || readAt.isAfter(now)
        ? now
        : readAt;

    final tab = req.headers['x-anx-tab'];
    final sourceTab =
        tab != null && RegExp(r'^[a-f0-9]{32}$').hasMatch(tab) ? tab : null;
    final result = await db.writeTxn(() {
      final current = db.getBook(bookKey);
      if (current == null || !matchesReadingEdition(current, body)) return null;
      final previous =
          SyncBookRecord.absoluteTime(current.record.progressUpdateTimeIso);
      // A matching base proves causality even after a clock correction or
      // an old offset-free write. Legacy unversioned queues need comparable
      // timestamps to move an existing position. Otherwise return both sides
      // through the client's ordinary conflict receipt.
      if (current.record.isDeleted ||
          (expected != null &&
              expected != current.record.progressHlc.encode()) ||
          (expected == null &&
              // The original, immediate API has neither a queue id nor a
              // timestamp. A replayable operation must supply evidence.
              (body.containsKey('readAt') || req.headers.containsKey('x-anx-operation')) &&
              current.record.lastReadPosition.isNotEmpty &&
              (readAt == null ||
                  previous == null ||
                  !when.isAfter(previous))) ||
          (position == current.record.lastReadPosition &&
              clampedPct == current.record.readingPercentage)) {
        return (current.serverSeq, false, current);
      }
      final hlc = db.nextServerHlc(
        nodeId: principal.deviceId,
        observe: current.record.progressHlc,
      );
      final next = current.record.copyWith(
        lastReadPosition: position,
        readingPercentage: clampedPct,
        progressUpdateTimeIso: when.toIso8601String(),
        progressHlc: hlc,
      );
      final (_, didChange, newSeq) = db.upsertMergedBookInTxn(
        next,
        sourceDevice: principal.deviceId,
        sourceTab: sourceTab,
      );
      return (newSeq, didChange, db.getBook(bookKey)!);
    });
    if (result == null) return _readingBookUnavailable(body);
    final (seq, changed, updated) = result;
    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'book.progress',
              if (sourceTab != null) 'sourceTab': sourceTab,
              if (updated.fileSha256 != null) 'fileSha256': updated.fileSha256,
              'progressHlc': updated.record.progressHlc.encode(),
              'progressUpdateTimeIso': updated.record.progressUpdateTimeIso,
              'lastReadAtIso': updated.record.lastReadAtIso,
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
    final body = await readJsonBody(req);
    if (!body.containsKey('fileSha256') && db.getBook(bookKey) == null) {
      return _readingBookUnavailable(body);
    }
    final delta = body['deltaSeconds'];
    if (delta is! int || delta <= 0 || delta > 9007199254740991) {
      return jsonError(
          400, 'invalid_delta', 'deltaSeconds must be a positive safe integer.');
    }
    final today = DateTime.now().toIso8601String().substring(0, 10);
    final date = body['date']?.toString().trim();
    final validDate =
        (date != null && RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(date))
            ? date
            : today;
    final idempotencyKey = body['idempotencyKey']?.toString();

    final result = await db.writeTxn(() {
      final current = db.getBook(bookKey);
      if (current == null || !matchesReadingEdition(current, body)) return null;
      return db.addReadingSecondsDeltaInTxn(
        deviceId: principal.deviceId,
        bookKey: bookKey,
        date: validDate,
        deltaSeconds: delta,
        idempotencyKey: idempotencyKey,
      );
    });
    if (result == null) return _readingBookUnavailable(body);
    final (seq, changed) = result;
    final total = db.bookReadingTotals({bookKey})[bookKey] ?? 0;
    if (changed) {
      eventBus.publish(
        CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {
              'type': 'reading_time.updated',
              if (RegExp(r'^[a-f0-9]{32}$').hasMatch(req.headers['x-anx-tab'] ?? ''))
                'sourceTab': req.headers['x-anx-tab'],
              'totalReadingSeconds': total,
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
      'totalReadingSeconds': total,
    });
  }

  Response _readingBookUnavailable(Map<String, dynamic> body) =>
      body.containsKey('fileSha256')
          ? jsonError(409, 'book_changed', 'Reopen this book.')
          : jsonError(404, 'book_not_found', 'Book not found.');

  Future<Response> _deleteBook(Request req, String rawBookKey) =>
      _changeDeletion(req, rawBookKey, deleted: true);

  Future<Response> _restoreBook(Request req, String rawBookKey) =>
      _changeDeletion(req, rawBookKey, deleted: false);

  Future<Response> _changeDeletion(Request req, String rawBookKey,
      {required bool deleted}) async {
    final principal = requirePrincipal(req);
    final key = decodePathParam(rawBookKey);
    final version = req.headers['x-anx-delete-version'];
    CloudSyncEvent? event;
    final response = await db.writeTxn(() {
      final current = db.getBook(key);
      if (current == null)
        return jsonError(404, 'book_not_found', 'Book not found.');
      final book = current.record;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (book.isDeleted == deleted) return jsonOk(current.toApiJson());
      if (version != null &&
          Uri.encodeComponent(book.deleteHlc.encode()) != version) {
        return jsonError(
            409, 'book_changed', 'Book changed. Refresh the shelf.');
      }
      if (!deleted && book.daysInTrashLeft(now) == 0) {
        return jsonError(
            410, 'restore_expired', 'Outside the 30-day recovery period.');
      }
      final next = book.copyWith(
        isDeleted: deleted,
        deleteHlc: db.nextServerHlc(
            nodeId: principal.deviceId, observe: book.deleteHlc),
        explicitDelete: deleted,
        deletedAtMs: deleted ? now : null,
      );
      final (_, _, seq) =
          db.upsertMergedBookInTxn(next, sourceDevice: principal.deviceId);
      event = CloudSyncEvent(
          seq: seq,
          sourceDevice: principal.deviceId,
          sourceName: principal.deviceName,
          changes: [
            {'type': deleted ? 'book.deleted' : 'book.restored', 'bookKey': key}
          ],
          timestampMs: now);
      return jsonOk(db.getBook(key)!.toApiJson());
    });
    if (event != null) eventBus.publish(event!);
    return response;
  }

  Future<Response> _serveOriginal(Request req, String rawBookKey) async {
    final key = decodePathParam(rawBookKey);
    final book = db.getBook(key);
    if (book == null)
      return jsonError(404, 'book_not_found', 'Book not found.');
    final source = db.db.select(
        'SELECT sha256, filename FROM book_sources WHERE book_key=?', [key]);
    if (source.isEmpty) return _serveBookFile(req, rawBookKey);
    final row = source.single;
    final blob = db.getBlobBySha256(row['sha256'] as String);
    if (blob == null)
      return jsonError(404, 'original_missing', 'Original text is missing.');
    return serveFileWithRange(
        req, File(blobStore.absolutePath(blob['rel_path'] as String)),
        mimeType: 'text/plain',
        etag: blob['sha256'] as String,
        cacheControl: browserFileCache(req),
        contentDisposition:
            "attachment; filename*=UTF-8''${Uri.encodeComponent(row['filename'] as String)}");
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
    final version = req.url.queryParameters['v'];
    if (version != null && version != book.fileSha256) {
      return jsonError(409, 'source_changed', '原件已更新，请重新打开。');
    }
    final blob = db.getBlobBySha256(book.fileSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Book blob missing on server.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    // Older blobs can have a MIME inferred by a previous client. Always
    // serve raw text as inert source, including the original download.
    const textFormats = {'txt', 'md', 'markdown'};
    final text = textFormats.contains(book.format.toLowerCase()) ||
        textFormats.contains(CloudDatabase.inferFormat(book.record.filePath));
    return serveFileWithRange(
      req,
      file,
      mimeType:
          text ? 'text/plain; charset=utf-8' : blob['mime_type'] as String,
      etag: blob['sha256'] as String,
      // Reuse individual PDF blocks and comic pages, never a download of
      // the entire PDF or comic archive.
      cacheControl:
          text || const {'epub', 'mobi', 'azw3', 'fb2'}.contains(book.format)
              ? browserFileCache(req)
              : 'private, no-store',
    );
  }

  Future<Response> _serveCover(Request req, String rawBookKey) async {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null || book.coverSha256 == null) {
      return jsonError(404, 'cover_not_found', 'Cover not found.');
    }
    final version = req.url.queryParameters['v'];
    if (version != null && version != book.coverSha256) {
      return jsonError(409, 'cover_changed', '封面已更新，请刷新书架。');
    }
    final blob = db.getBlobBySha256(book.coverSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Cover blob missing.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    final variant = req.url.queryParameters['variant'] ?? 'original';
    if (variant == 'thumb') {
      final sha = book.coverSha256!;
      if (!await file.exists()) {
        return jsonError(404, 'cover_not_found', 'Cover not found.');
      }
      final headers = {
        'etag': '"$sha-${CoverThumbnails.version}"',
        'cache-control': browserFileCache(req),
      };
      if (req.headers['if-none-match'] == headers['etag']) {
        return Response.notModified(headers: headers);
      }
      try {
        final thumb = await _thumbnails.get(file, sha);
        if (db.getBook(bookKey)?.coverSha256 != sha) {
          return jsonError(409, 'cover_changed', '封面已更新，请刷新书架。');
        }
        return Response.ok(req.method == 'HEAD' ? null : thumb.bytes, headers: {
          ...headers,
          'content-type': thumb.mimeType,
          'content-length': '${thumb.bytes.length}',
        });
      } on FormatException {
        return jsonError(422, 'invalid_cover', '无法生成封面缩略图。');
      }
    }
    if (variant != 'original') {
      return jsonError(400, 'invalid_variant', 'Invalid cover variant.');
    }
    return serveFileWithRange(
      req,
      file,
      mimeType: await BlobStore.coverType(file),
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
            'url':
                '/api/assets/$kind/${Uri.encodeComponent(r['name'] as String)}',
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
      return jsonError(
          400, 'missing_filename', 'X-Filename header is required.');
    }
    final String safeName;
    try {
      safeName =
          p.basename(uploadName(rawName)).replaceAll(RegExp(r'[\r\n/\\]'), '_');
    } on UploadFailure catch (e) {
      return e.response();
    }
    final vector = kind == 'vector' && safeName.endsWith('.bin');
    final clearing = kind == 'vector' && safeName.endsWith('.deleted');
    final base = p.posix.withoutExtension(safeName);
    bool staleVector() {
      if (!vector) return false;
      final rows = db.db.select(
          "SELECT blob_sha256 FROM assets_registry WHERE kind='vector' AND name=?",
          ['$base.deleted']);
      final marker = rows.isEmpty ? null : rows.single['blob_sha256'];
      // Only a deliberate single-book restore may replace this exact clear.
      return marker != req.headers['x-anx-vector-restore'];
    }

    Response cleared() => jsonError(
        409, 'vector_cleared', 'The cloud index changed. Review it again.');
    Stream<List<int>> vectorBody() async* {
      yield* uploadBody(req);
      // Keep interrupted uploads in the temporary-file cleanup path.
      if (staleVector()) throw const _VectorCleared();
    }

    final StoredBlob blob;
    try {
      if (staleVector()) {
        await uploadBody(req).drain<void>();
        return cleared();
      }
      blob = await blobStore.putStream(
        vector ? vectorBody() : uploadBody(req),
        kind: kind,
        originalFileName: safeName,
      );
    } on _VectorCleared {
      return cleared();
    } on UploadFailure catch (e) {
      return e.response();
    } on FileSystemException {
      return jsonError(507, 'upload_write_failed', 'Cannot store this file.');
    } on IOException {
      return jsonError(400, 'upload_interrupted', 'Upload interrupted.');
    }
    var invalidated = false;
    final saved = await db.writeTxn(() {
      // The upload can outlive a clear or restore from another device.
      if (staleVector()) {
        invalidated = true;
        return null;
      }
      if (req.headers['if-none-match'] == '*' &&
          db.db.select('SELECT 1 FROM assets_registry WHERE kind=? AND name=?',
              [kind, safeName]).isNotEmpty) return null;
      if (clearing || vector) {
        db.db.execute(
            "DELETE FROM assets_registry WHERE kind='vector' AND name=?",
            [clearing ? '$base.bin' : '$base.deleted']);
      }
      db.registerBlob(blob);
      db.db.execute(
        '''
        INSERT OR REPLACE INTO assets_registry(kind, name, blob_sha256, created_at_ms)
        VALUES (?, ?, ?, ?)
        ''',
        [kind, safeName, blob.sha256, DateTime.now().millisecondsSinceEpoch],
      );
      return _recordAssetChange(req, kind);
    });
    if (invalidated) return cleared();
    if (saved == null)
      return jsonError(
          412, 'asset_exists', 'An asset with this name already exists.');
    _notifyAssetChange(req, kind, saved);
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
    final version = req.url.queryParameters['v'];
    if (version != null && version != r['sha256']) {
      return jsonError(409, 'asset_changed', '文件已更新，请重新选择。');
    }
    final file = File(blobStore.absolutePath(r['rel_path'] as String));
    return serveFileWithRange(
      req,
      file,
      mimeType: r['mime_type'] as String,
      etag: r['sha256'] as String,
      cacheControl: kind == 'font' || kind == 'bgimg'
          ? browserFileCache(req)
          : 'private, no-store',
    );
  }

  Future<Response> _deleteAsset(
      Request req, String kind, String rawName) async {
    final name = decodePathParam(rawName);
    final seq = await db.writeTxn(() {
      db.db.execute(
        'DELETE FROM assets_registry WHERE kind = ? AND name = ?',
        [kind, name],
      );
      if (db.db.updatedRows == 0) return null;
      return _recordAssetChange(req, kind);
    });
    if (seq != null) _notifyAssetChange(req, kind, seq);
    return jsonOk({'ok': true});
  }

  int _recordAssetChange(Request req, String kind) => db.nextServerSeqForEntity(
      entityType: 'asset',
      entityKey: kind,
      sourceDevice: requirePrincipal(req).deviceId);

  void _notifyAssetChange(Request req, String kind, int seq) {
    final principal = requirePrincipal(req);
    eventBus.publish(CloudSyncEvent(
        seq: seq,
        sourceDevice: principal.deviceId,
        sourceName: principal.deviceName,
        changes: [
          {'type': 'asset.updated', 'kind': kind}
        ],
        timestampMs: DateTime.now().millisecondsSinceEpoch));
  }

  static String? _extractBoundary(String contentType) {
    final match =
        RegExp(r'boundary=(?:"([^"]+)"|([^;\s]+))', caseSensitive: false)
            .firstMatch(contentType);
    return match?.group(1) ?? match?.group(2);
  }
}
