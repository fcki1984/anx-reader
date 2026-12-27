import 'package:anx_sync_core/epub_extractor.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../search/fts_service.dart';
import 'api_helpers.dart';

class SearchRoutes {
  SearchRoutes({required this.fts});

  final FtsSearchService fts;

  Router get router {
    final r = Router();
    r.get('/api/search', _search);
    r.get('/api/search/status', _status);
    r.get('/api/search/pdf-gaps', (Request request) {
      final offset =
          int.tryParse(request.url.queryParameters['offset'] ?? '0') ?? 0;
      return jsonOk(fts.pdfGaps(offset.clamp(0, 0x7fffffff)));
    });
    r.post('/api/search/epub', _epubPreview);
    r.post('/api/search/reindex', _reindex);
    return r;
  }

  Future<Response> _search(Request req) async {
    final q = (req.url.queryParameters['q'] ?? '').trim();
    final scope =
        (req.url.queryParameters['scope'] ?? 'all').trim().toLowerCase();
    final bookKey = req.url.queryParameters['bookKey']?.trim();
    final limit = (int.tryParse(req.url.queryParameters['limit'] ?? '40') ?? 40)
        .clamp(1, 100);
    final offset = (int.tryParse(req.url.queryParameters['offset'] ?? '0') ?? 0)
        .clamp(0, 0x7fffffff);
    if (q.length > 256 ||
        !const {'all', 'books', 'notes', 'ai', 'passages'}.contains(scope)) {
      return jsonError(400, 'invalid_search', '请检查范围或缩短关键词。');
    }

    if (q.isEmpty) {
      return jsonOk({
        'query': '',
        'scope': scope,
        'hits': const <dynamic>[],
        'status': fts.getStatus(),
      });
    }

    // A deletion or a file change can commit while the read-only isolate
    // is ranking a common word. Discard its old snapshot in that case.
    late List<SearchHit> hits;
    late Map<String, dynamic> status;
    for (var attempt = 0;; attempt++) {
      await fts.prepare(scope, bookKey);
      final seq = fts.db.latestSeq;
      status = fts.getStatus();
      hits = await FtsSearchService.searchPage(fts.db.dbPath,
          offset: offset,
          query: q,
          scope: scope,
          bookKey: bookKey,
          limit: limit);
      if (fts.db.latestSeq == seq) break;
      if (attempt == 1) return jsonError(409, 'search_changed', '书库正在更新，请重试。');
    }
    return jsonOk({
      'query': q,
      'scope': scope,
      'count': hits.length.clamp(0, limit),
      'hasMore': hits.length > limit,
      'hits': hits.take(limit).map((h) => h.toJson()).toList(),
      'status': status,
    });
  }

  // Reading this context must never open the reader or write progress.
  Future<Response> _epubPreview(Request req) async {
    final body = await readJsonBody(req);
    final key = body['bookKey'],
        sha = body['fileSha256'],
        id = body['entityKey'],
        query = body['query'];
    if (key is! String ||
        sha is! String ||
        id is! String ||
        query is! String ||
        query.isEmpty ||
        query.length > 256) {
      return jsonError(400, 'invalid_search', '缺少检索信息。');
    }
    final db = fts.db.db;
    final row = db.select('''
      SELECT p.section_index,p.locator,p.body_raw,bl.rel_path,s.first_row,s.last_row
      FROM fts_current s JOIN books b ON s.book_key=b.book_key
        JOIN blobs bl ON bl.sha256=s.file_sha256
        JOIN fts_passages p ON p.rowid BETWEEN s.first_row AND s.last_row
      WHERE s.book_key=? AND s.file_sha256=? AND lower(b.format)='epub'
        AND p.book_key=s.book_key AND p.entity_type='passage' AND p.entity_key=?
    ''', [key, sha, id]).firstOrNull;
    Response changed() => jsonError(409, 'source_changed', '原件或索引已更新，请重新选择。');
    if (row == null) return changed();
    final rows = db.select('''
      SELECT entity_key,body_raw FROM fts_passages WHERE rowid BETWEEN ? AND ?
        AND entity_type='passage' AND book_key=? AND section_index=? ORDER BY rowid
    ''', [row['first_row'], row['last_row'], key, row['section_index']]);
    final at = rows.indexWhere((r) => r['entity_key'] == id);
    if (at < 0) return changed();
    final match = FtsSearchService.extractSnippet(row['body_raw'], query).match;
    String? cfi;
    if (match.isNotEmpty) {
      final pattern = RegExp(
          match.split(RegExp(r'\s+')).map(RegExp.escape).join(r'\s+'),
          caseSensitive: false);
      var total = 0, occurrence = 0;
      for (final (index, chunk) in rows.indexed) {
        if (index == at) occurrence = total;
        total += pattern.allMatches(chunk['body_raw']).length;
      }
      try {
        cfi = await locateEpubQuote(fts.blobStore.absolutePath(row['rel_path']),
            spineIndex: row['section_index'],
            href: row['locator'],
            text: match,
            occurrence: occurrence,
            totalOccurrences: total);
      } catch (_) {
        // Keep the text preview when this edition cannot be anchored safely.
      }
    }
    if (db.select(
        'SELECT 1 FROM fts_current WHERE book_key=? AND file_sha256=?',
        [key, sha]).isEmpty) return changed();
    return jsonOk({
      'cfi': cfi,
      'before': rows
          .take(at)
          .skip(at > 3 ? at - 3 : 0)
          .map((r) => r['body_raw'])
          .join('\n'),
      'after': rows.skip(at + 1).take(3).map((r) => r['body_raw']).join('\n'),
      'hasEarlier': at > 3,
      'hasLater': at + 4 < rows.length,
    });
  }

  Response _status(Request req) => jsonOk(fts.getStatus());

  Future<Response> _reindex(Request req) async {
    var force = false;
    try {
      final body = await readJsonBody(req);
      force = body['force'] == true;
    } catch (_) {}
    final report = await fts.reindexLibrary(force: force);
    return jsonOk({'ok': true, ...report});
  }
}
