import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/comic_archive.dart';
import '../services/cloud_services_config.dart';
import '../storage/comic_crop.dart';
import '../storage/pdf_ocr_engines.dart';
import 'api_helpers.dart';

/// Per-page streaming endpoints for CBZ comics so browsers render comics
/// page-by-page without ever downloading the entire `.cbz` archive.
class ComicRoutes {
  ComicRoutes({
    required this.db,
    required this.blobStore,
    required this.comics,
    required this.configStore,
  });

  final CloudServicesConfigStore configStore;
  final CloudDatabase db;
  final BlobStore blobStore;
  final ComicArchiveService comics;

  Router get router {
    final r = Router();
    r.get('/api/comics/<bookKey>/manifest', _manifest);
    r.get('/api/comics/<bookKey>/page/<index>', _page);
    r.add('HEAD', '/api/comics/<bookKey>/page/<index>', _page);
    r.get('/api/comics/translation', _translationModel);
    r.post('/api/comics/<bookKey>/translate/<index>', _translate);
    return r;
  }

  // Only an explicit request for one versioned page can call a provider.
  // Never attach book metadata, chat history or the rest of the archive.
  Response? _translationPermission() {
    if (db.db
        .select("SELECT 1 FROM web_state WHERE state_key IN "
            "('ai-scene-off-v1.ocr', 'ai-scene-off-v1.translate')")
        .isNotEmpty) {
      return jsonError(403, 'scene_disabled', '漫画翻译需要同时开启 AI 文字识别与 AI 翻译。');
    }
    return null;
  }

  Response _translationModel(Request request) {
    final denied = _translationPermission();
    if (denied != null) return denied;
    final engine = PdfOcrEngine.read(configStore, 'vision');
    return engine == null
        ? jsonError(400, 'no_vision', '请在 AI 设置中为「AI 文字识别与校对」配置支持图片的模型。')
        : jsonOk(engine.description);
  }

  Future<Response> _translate(
      Request req, String rawBookKey, String index) async {
    final key = decodePathParam(rawBookKey);
    final number = int.tryParse(index);
    final denied = _translationPermission();
    if (denied != null) return denied;
    Response invalid() => jsonError(400, 'invalid_crop', '请重新选择漫画页或框选范围。');
    Response stale() => jsonError(409, 'comic_changed', '漫画已更换，请重新打开。');
    Response changed() => jsonError(409, 'changed_service', '识别模型已更换，请重新确认。');
    late Map<String, dynamic> body;
    try {
      body = await readJsonBody(req, maxBytes: 4096);
    } on FormatException {
      return invalid();
    }
    final sha = body['sha'], turns = body['turns'], language = body['target'];
    final box = body['box'], size = body['size'];
    if (body['confirm'] != true ||
        number == null ||
        number < 0 ||
        turns is! int ||
        turns < 0 ||
        turns > 3 ||
        language is! String ||
        !RegExp(r'^[a-z]{2,3}(-[A-Za-z]{2,4})?$').hasMatch(language) ||
        box is! List ||
        box.length != 4 ||
        !box.every((v) => v is int) ||
        size is! List ||
        size.length != 2 ||
        !size.every((v) => v is int)) {
      return invalid();
    }
    bool matches() {
      final current = db.getBook(key);
      return current != null &&
          !current.record.isDeleted &&
          current.format == 'cbz' &&
          current.fileSha256 == sha;
    }

    if (sha is! String || !matches()) return stale();
    final engine = PdfOcrEngine.read(configStore, 'vision');
    if (engine == null || body['scope'] != engine.scope) return changed();
    final blob = db.getBlobBySha256(sha);
    if (blob == null) return stale();
    final Uint8List crop;
    try {
      crop = await comics.withPage(
        filePath: blobStore.absolutePath(blob['rel_path'] as String),
        cacheKey: sha,
        index: number,
        variant: 'original',
        use: (page) =>
            comicCrop(page.bytes, turns, size.cast<int>(), box.cast<int>()),
      );
    } catch (_) {
      return invalid();
    }
    final blocked = _translationPermission();
    if (blocked != null) return blocked;
    if (!matches()) return stale();
    final confirmed = PdfOcrEngine.read(configStore, 'vision');
    if (confirmed == null || confirmed.scope != engine.scope) return changed();
    try {
      final result = await confirmed.translateComic(crop, language);
      if (!matches()) return stale();
      final denied = _translationPermission();
      if (denied != null) return denied;
      if (PdfOcrEngine.read(configStore, 'vision')?.scope != engine.scope) {
        return changed();
      }
      return jsonOk({
        'bubbles': result.bubbles,
        if (result.skipped > 0) 'skipped': result.skipped,
      });
    } on FormatException {
      return jsonError(502, 'invalid_translation', '模型未返回可用的气泡译文，可缩小框选范围后重试。');
    } on Exception {
      return jsonError(502, 'translation_failed', '漫画翻译未完成，请核对模型是否支持图片及服务配置。');
    }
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
