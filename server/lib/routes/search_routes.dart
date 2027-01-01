import 'dart:async';

import 'package:anx_sync_core/epub_extractor.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../search/fts_service.dart';
import '../search/index_schedule.dart';
import '../search/semantic_index.dart';
import '../search/search_read.dart';
import '../search/semantic_model.dart';
import 'api_helpers.dart';

class SearchRoutes {
  SearchRoutes({required this.fts, required this.schedule});

  final IndexSchedule schedule;

  final FtsSearchService fts;

  Router get router {
    final r = Router();
    r.get('/api/search', _search);
    r.post('/api/search', _search);
    r.post('/api/search/cancel', _cancel);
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

  final _running = <(String, String, String, String), Completer<void>>{};

  (String, String, String, String)? _key(Request req) {
    final id = req.headers['x-anx-search-id'];
    if (id == null || !RegExp(r'^[a-f0-9]{32}$').hasMatch(id)) return null;
    return (
      fts.db.libraryId,
      fts.db.generation,
      requirePrincipal(req).deviceId,
      id
    );
  }

  Response _cancel(Request req) {
    final task = _running[_key(req)];
    if (task != null && !task.isCompleted) task.complete();
    // A stranger cannot learn whether the original request exists.
    return jsonOk({'ok': true});
  }

  Future<Response> _search(Request req) async {
    final key = _key(req);
    if (key == null) return _run(req, null);
    if (_running.containsKey(key))
      return jsonError(409, 'search_busy', '检索正在进行。');
    final task = Completer<void>();
    _running[key] = task;
    try {
      final response = await _run(req, task.future);
      if (!task.isCompleted) return response;
    } on SearchCancelled {
      // The caller abandoned this window. Never return partial counts.
    } finally {
      _running.remove(key);
    }
    return jsonError(409, 'search_cancelled', '检索已取消。');
  }

  Future<Response> _run(Request req, Future<void>? abort) async {
    final params = req.method == 'POST'
        ? await readJsonBody(req)
        : req.url.queryParameters;
    final q = (params['q'] ?? '').toString().trim();
    final scope = (params['scope'] ?? 'all').toString().trim().toLowerCase();
    final bookKey = params['bookKey']?.toString().trim();
    final limit = (int.tryParse('${params['limit']}') ??
            (params['semanticModel'] == null ? 40 : 20))
        .clamp(1, 100);
    final offset = int.tryParse('${params['offset'] ?? 0}');
    final model = params['semanticModel']?.toString();
    final exact = params['exact'] == true ||
        params['exact'] == '1' ||
        params['exact'] == 1;
    if (!const {'all', 'books', 'notes', 'ai', 'passages'}.contains(scope) ||
        offset == null ||
        offset < 0 ||
        bookKey == '' ||
        exact && (scope != 'passages' || model != null) ||
        model != null && (scope != 'passages' || q.isEmpty || model.isEmpty)) {
      return jsonError(400, 'invalid_search', '请检查检索范围或翻页位置。');
    }
    late PassagePage page;
    if (model != null) {
      try {
        page = await fts.semanticPage(q, model,
            book: bookKey, offset: offset, limit: limit, abort: abort);
      } on SemanticUnavailable catch (e) {
        return jsonError(409, 'semantic_changed', e.message);
      } catch (_) {
        return jsonError(
            503, 'semantic_unavailable', '本地语义模型暂不可用，请检查模型和运行环境或改用关键词。');
      }
    } else {
      for (var attempt = 0;; attempt++) {
        final seq = fts.db.latestSeq;
        page = await FtsSearchService.page(fts.db.dbPath,
            abort: abort,
            offset: offset,
            query: q,
            scope: scope,
            exact: exact,
            bookKey: bookKey,
            limit: limit);
        if (fts.db.latestSeq == seq && fts.pdfHitsCurrent(page.hits)) break;
        if (attempt == 1)
          return jsonError(409, 'search_changed', '书库正在更新，请重试。');
      }
    }
    return jsonOk({
      'query': q,
      'scope': scope,
      'count': page.hits.length,
      'total': page.total,
      'offset': offset,
      'hasMore': page.hasMore,
      'nextOffset': page.nextOffset,
      if (scope == 'passages') 'matchedBooks': page.matchedBooks,
      'hits': page.hits.map((h) => h.toJson()).toList(),
      'status': fts.getStatus(bookKey: bookKey),
      if (model != null) 'semanticModel': model,
    });
  }

  Future<Response> _epubPreview(Request req) async {
    final body = await readJsonBody(req);
    final key = body['bookKey'],
        sha = body['fileSha256'],
        id = body['entityKey'],
        query = body['query'],
        anchor = body['anchor'],
        left = body['beforeOffset'] ?? 0,
        right = body['afterOffset'] ?? 0;
    if (key is! String ||
        sha is! String ||
        id is! String ||
        query is! String ||
        query.isEmpty ||
        anchor != null && anchor is! String ||
        left is! int ||
        left < 0 ||
        right is! int ||
        right < 0) {
      return jsonError(400, 'invalid_search', '缺少检索信息。');
    }
    Response changed() => jsonError(409, 'source_changed', '原件或索引已更新，请重新选择。');
    final preview = fts.preview(
        key: key,
        sha: sha,
        id: id,
        query: query,
        anchor: anchor,
        beforeOffset: left,
        afterOffset: right);
    if (preview == null) return changed();
    final path = preview.remove('path'),
        spineIndex = preview.remove('spineIndex'),
        href = preview.remove('href'),
        stamp = preview.remove('stamp');
    if (path != null && preview['occurrence'] != null) {
      try {
        preview['cfi'] = await locateEpubQuote(path,
            spineIndex: spineIndex,
            href: href,
            text: preview['quote'],
            occurrence: preview['occurrence'],
            totalOccurrences: preview['totalOccurrences']);
      } catch (_) {
        // Keep the text preview when this edition cannot be anchored safely.
      }
      if (fts.db.db.select(
          'SELECT 1 FROM fts_current WHERE book_key=? AND file_sha256=? AND indexed_at_ms=?',
          [key, sha, stamp]).isEmpty) return changed();
    }
    return jsonOk(preview);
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
