import 'package:anx_sync_core/epub_extractor.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../search/fts_service.dart';
import '../search/index_schedule.dart';
import '../search/semantic_index.dart';
import '../search/semantic_model.dart';
import 'api_helpers.dart';

class SearchRoutes {
  SearchRoutes({required this.fts, required this.schedule});

  final IndexSchedule schedule;

  final FtsSearchService fts;

  Router get router {
    final r = Router();
    r.get('/api/search', _search);
    r.get('/api/search/status', _status);
    r.get('/api/search/catalog', (Request request) => jsonOk(fts.catalog()));
    r.get('/api/search/pending',
        (Request request) => jsonOk({'books': fts.pendingBooks()}));
    r.get('/api/search/schedule', (Request request) => jsonOk(schedule.status));
    r.post('/api/search/schedule', _schedule);
    r.get('/api/search/semantic', _semanticStatus);
    r.post('/api/search/semantic', _semanticChange);
    r.post('/api/search/semantic/import/<id>', _importModel);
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

    final model = req.url.queryParameters['semanticModel'];
    final exact = req.url.queryParameters['exact'] == '1';
    if (exact && (scope != 'passages' || model != null)) {
      return jsonError(400, 'invalid_search', '精确匹配仅支持正文关键词。');
    }
    if (model != null) {
      if (scope != 'passages' ||
          q.isEmpty ||
          offset != 0 ||
          model.isEmpty ||
          bookKey == '') {
        return jsonError(400, 'invalid_search', '语义检索仅支持正文，请输入问题。');
      }
      try {
        final hits = await fts.searchSemantic(q, model,
            book: bookKey, limit: limit.clamp(1, 20));
        return jsonOk({
          'query': q,
          'scope': scope,
          'count': hits.length,
          'hasMore': false,
          'hits': hits.map((h) => h.toJson()).toList(),
          'status': fts.getStatus(bookKey: bookKey),
          'semanticModel': model
        });
      } on SemanticUnavailable catch (e) {
        return jsonError(409, 'semantic_changed', e.message);
      } catch (_) {
        return jsonError(
            503, 'semantic_unavailable', '本地语义模型暂不可用，请检查模型和运行环境或改用关键词。');
      }
    }

    if (q.isEmpty) {
      return jsonOk({
        'query': '',
        'scope': scope,
        'hits': const <dynamic>[],
        'status': fts.getStatus(bookKey: bookKey),
      });
    }

    // A deletion or a file change can commit while the read-only isolate
    // is ranking a common word. Discard its old snapshot in that case.
    late List<SearchHit> hits;
    for (var attempt = 0;; attempt++) {
      final seq = fts.db.latestSeq;
      hits = await FtsSearchService.searchPage(fts.db.dbPath,
          offset: offset,
          query: q,
          scope: scope,
          exact: exact,
          bookKey: bookKey,
          limit: limit);
      if (fts.db.latestSeq == seq && fts.pdfHitsCurrent(hits)) break;
      if (attempt == 1) return jsonError(409, 'search_changed', '书库正在更新，请重试。');
    }
    return jsonOk({
      'query': q,
      'scope': scope,
      'count': hits.length.clamp(0, limit),
      'hasMore': hits.length > limit,
      'hits': hits.take(limit).map((h) => h.toJson()).toList(),
      'status': fts.getStatus(bookKey: bookKey),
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

  Future<Response> _importModel(Request req, String id) async {
    final m = SemanticModel.values.where((m) => m.key == id).firstOrNull;
    if (m == null) return jsonError(400, 'unknown_model', '请选择已支持的模型版本。');
    final length = req.contentLength;
    if (length != null && length != m.modelBytes + m.tokenizerBytes) {
      return jsonError(400, 'invalid_model', '请检查这两个文件的大小和版本。');
    }
    try {
      await fts.semantics.files.install(m, req.read());
      return jsonOk({'ok': true});
    } on FormatException {
      return jsonError(400, 'invalid_model', '模型或分词器校验失败，请检查版本。');
    } on StateError {
      return jsonError(409, 'model_busy', '模型已存在或正在处理，请刷新后再试。');
    } catch (_) {
      return jsonError(503, 'model_import_failed', '导入未完成，请检查连接和剩余空间。');
    }
  }

  Future<Response> _semanticStatus(Request req) async =>
      jsonOk(await fts.semantics.status(req.url.queryParameters['bookKey']));

  Future<Response> _semanticChange(Request req) async {
    final body = await readJsonBody(req, maxBytes: 2 << 20);
    final selection = body['selection'],
        batch = body['batchSize'],
        sha = body['fileSha256'];
    final action = body['action'],
        model = body['model'],
        book = body['bookKey'];
    if (action is! String ||
        model is! String ||
        (book != null && (book is! String || book.trim().isEmpty)) ||
        (sha != null &&
            (action != 'clear' ||
                book == null ||
                sha is! String ||
                sha.isEmpty)) ||
        (batch != null && (batch is! int || action != 'batch')) ||
        (selection != null &&
            (book != null ||
                action != 'build' ||
                selection is! Map ||
                selection.isEmpty ||
                selection.values.any((v) => v is! String || v.isEmpty))) ||
        !{
          'select',
          'build',
          'rebuild',
          'pause',
          'clear',
          'remove',
          'batch',
          'download',
          'pauseDownload',
          'clearDownload'
        }.contains(action)) {
      return jsonError(400, 'invalid_search', '索引操作无效。');
    }
    try {
      if (sha != null) {
        final current = fts.db.getBook(book);
        if (current == null ||
            current.record.isDeleted ||
            current.fileSha256 != sha ||
            fts.semantics.selected?.key != model) {
          return jsonError(409, 'source_changed', '原件或语义模型已变化，请刷新后重试。');
        }
      }
      if ((action == 'build' || action == 'rebuild') && fts.building) {
        return jsonError(409, 'index_busy', '请等待当前关键词索引完成。');
      }
      await fts.semantics.change(action, model,
          book: book,
          batch: batch,
          selection:
              selection == null ? null : Map<String, String>.from(selection));
      return jsonOk(await fts.semantics.status(book));
    } on SemanticUnavailable catch (e) {
      return jsonError(409, 'semantic_changed', e.message);
    }
  }

  Response _status(Request req) => jsonOk(fts.getStatus());

  Future<Response> _schedule(Request req) async {
    try {
      return jsonOk(
          schedule.configure(await readJsonBody(req, maxBytes: 1024)));
    } on FormatException {
      return jsonError(400, 'invalid_schedule', '请检查定时索引的时间和选项。');
    } on SemanticUnavailable catch (e) {
      return jsonError(409, 'schedule_changed', e.message);
    }
  }

  Future<Response> _reindex(Request req) async {
    try {
      final body = await readJsonBody(req, maxBytes: 2 << 20);
      final force = body['force'] ?? false;
      final background = body['background'] ?? false;
      if (force is! bool || background is! bool) throw const FormatException();
      if (fts.semantics.running || (background && fts.building)) {
        return jsonError(409, 'index_busy', '已有建索引任务正在运行。');
      }
      final key = body['bookKey'], sha = body['fileSha256'];
      final selected = body['selection'];
      Map<String, String>? selection;
      if (selected != null) {
        if (key != null ||
            sha != null ||
            !background ||
            force ||
            selected is! Map ||
            selected.isEmpty ||
            selected.values.any((v) => v is! String || v.isEmpty)) {
          throw const FormatException();
        }
        selection = Map<String, String>.from(selected);
        if (!fts.selectionCurrent(selection)) {
          return jsonError(409, 'source_changed', '所选书籍或版本已变化，请刷新后重试。');
        }
      }
      if (key != null || sha != null) {
        if (key is! String || sha is! String || !background || force) {
          throw const FormatException();
        }
        final row = fts.db.getBook(key);
        if (row == null || row.record.isDeleted || row.fileSha256 != sha) {
          return jsonError(409, 'source_changed', '原件已变化，请刷新后重试。');
        }
      }
      if (background) {
        fts.startBuild(force: force, bookKey: key, selection: selection);
        return jsonOk({'ok': true, ...fts.getStatus()}, status: 202);
      }
      final report = await fts.reindexLibrary(force: force);
      return jsonOk({'ok': true, ...report});
    } on FormatException {
      return jsonError(400, 'invalid_search', '索引操作无效。');
    }
  }
}
