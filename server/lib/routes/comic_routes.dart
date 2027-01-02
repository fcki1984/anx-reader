import 'dart:io';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/comic_archive.dart';
import 'api_helpers.dart';

/// Per-page streaming endpoints for CBZ comics so browsers render comics
/// page-by-page without ever downloading the entire `.cbz` archive.
class ComicRoutes {
  ComicRoutes({
    required this.db,
    required this.blobStore,
    required this.comics,
  });

  final CloudDatabase db;
  final BlobStore blobStore;
  final ComicArchiveService comics;

  Router get router {
    final r = Router();
    r.get('/api/comics/<bookKey>/manifest', _manifest);
    r.get('/api/comics/<bookKey>/page/<index>', _page);
    r.add('HEAD', '/api/comics/<bookKey>/page/<index>', _page);
    return r;
  }

  Response _manifest(Request req, String rawBookKey) {
    final bookKey = decodePathParam(rawBookKey);
    final book = db.getBook(bookKey);
    if (book == null || book.record.isDeleted || book.fileSha256 == null) {
      return jsonError(404, 'comic_not_found', 'Comic file is not available.');
    }
    if (book.format.toLowerCase() != 'cbz') {
      return jsonError(400, 'not_a_comic', 'Book is not a CBZ comic archive.');
    }
    final blob = db.getBlobBySha256(book.fileSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Comic blob not found.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    if (!file.existsSync()) {
      return jsonError(404, 'file_missing', 'Comic file missing on disk.');
    }

    final etag = '"cbz-manifest-${book.fileSha256}"';
    if (req.headers[HttpHeaders.ifNoneMatchHeader] == etag) {
      return Response.notModified(headers: {
        HttpHeaders.etagHeader: etag,
        HttpHeaders.cacheControlHeader: 'private, no-cache',
      });
    }

    try {
      final comic = comics.manifest(
        filePath: file.path,
        cacheKey: book.fileSha256!,
      );
      return jsonOk(
        {
          'bookKey': bookKey,
          'title': book.record.title,
          'format': 'cbz',
          'pageCount': comic.pages.length,
          if (comic.unsupported.isNotEmpty) 'unsupportedImages': comic.unsupported,
          'etag': etag,
          'pages': [for (final p in comic.pages) p.toJson(bookKey)],
        },
      ).change(
        headers: {
          HttpHeaders.etagHeader: etag,
          HttpHeaders.cacheControlHeader: 'private, no-cache',
        },
      );
    } on FormatException catch (e) {
      return jsonError(422, 'invalid_cbz',
          e is ComicDirectoryError ? e.message : '漫画目录无法读取，请核对压缩包是否完整。');
    }
  }

  Future<Response> _page(
      Request req, String rawBookKey, String rawIndex) async {
    final bookKey = decodePathParam(rawBookKey);
    final index = int.tryParse(rawIndex);
    if (index == null || index < 0) {
      return jsonError(400, 'invalid_page_index', 'Page index must be >= 0.');
    }
    final book = db.getBook(bookKey);
    if (book == null || book.record.isDeleted || book.fileSha256 == null) {
      return jsonError(404, 'comic_not_found', 'Comic file is not available.');
    }
    if (book.format.toLowerCase() != 'cbz') {
      return jsonError(400, 'not_a_comic', 'Book is not a CBZ comic archive.');
    }
    final blob = db.getBlobBySha256(book.fileSha256!);
    if (blob == null) {
      return jsonError(404, 'blob_not_found', 'Comic blob not found.');
    }
    final file = File(blobStore.absolutePath(blob['rel_path'] as String));
    if (!file.existsSync()) {
      return jsonError(404, 'file_missing', 'Comic file missing on disk.');
    }

    final variant = req.url.queryParameters['variant'] ?? 'original';
    if (!['display', 'thumb', 'original'].contains(variant)) {
      return jsonError(400, 'invalid_variant', 'Invalid page variant');
    }
    final version = req.url.queryParameters['v'];
    if (version != null && version != book.fileSha256) {
      return jsonError(409, 'comic_changed', 'Comic file changed.');
    }
    final cache = browserFileCache(req);
    final etag = '"${book.fileSha256}-p$index-$variant"';
    if (req.headers[HttpHeaders.ifNoneMatchHeader] == etag) {
      return Response.notModified(headers: {
        HttpHeaders.etagHeader: etag,
        HttpHeaders.cacheControlHeader: cache,
      });
    }

    try {
      final page = await comics.readPage(
        variant: variant,
        filePath: file.path,
        cacheKey: book.fileSha256!,
        index: index,
      );
      final current = db.getBook(bookKey);
      if (current == null ||
          current.record.isDeleted ||
          current.fileSha256 != book.fileSha256) {
        return jsonError(409, 'comic_changed', '漫画已更换，请重新打开。');
      }
      final headers = <String, String>{
        HttpHeaders.contentTypeHeader: page.mimeType,
        HttpHeaders.contentLengthHeader: page.bytes.length.toString(),
        HttpHeaders.etagHeader: etag,
        HttpHeaders.cacheControlHeader: cache,
      };
      if (req.method == 'HEAD') {
        return Response.ok(null, headers: headers);
      }
      return Response.ok(page.bytes, headers: headers);
    } on RangeError {
      return jsonError(404, 'page_out_of_range', 'Page index out of range.');
    } on FormatException catch (e) {
      return jsonError(422, 'invalid_cbz_page', e.message);
    }
  }
}
