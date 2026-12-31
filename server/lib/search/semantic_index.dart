import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/book_passage.dart';
import 'package:anx_sync_core/epub_extractor.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import 'index_task.dart';
import 'local_semantic.dart';
import 'semantic_model.dart';

class SemanticUnavailable implements Exception {
  const SemanticUnavailable(this.message);
  final String message;
}

typedef _Source = ({
  String book,
  String sha,
  String title,
  String format,
  String path,
  String revision
});
typedef SemanticBookState = ({String state, int done, int total});

typedef SemanticHit = ({
  String id,
  int n,
  String book,
  String sha,
  String title,
  String format,
  String chapter,
  String locator,
  String text,
  double score
});

/// Disposable cache only. Not a sync table, backup payload or a client vector archive.
/// Read eligibility comes from the live library, never the contents of this file.
class SemanticIndex {
  SemanticIndex(this.db, this.blobs, this.prepareBook, this.keywordBusy);
  final bool Function() keywordBusy;
  final CloudDatabase db;
  final BlobStore blobs;
  final Future<int> Function(String) prepareBook;
  late final files = ModelFiles(blobs.dataDir);
  late final _scope = jsonEncode([db.libraryId, db.generation]);
  late final _path = '${db.dbPath}.semantic';
  late final Database _cache = _open();
  bool _opened = false;
  bool _closed = false;
  int _epoch = 0;
  bool _pause = false;
  IndexTask? _lastTask;
  IndexTask taskFor(SemanticModel model) =>
      _lastTask?.kind == model.key ? _lastTask! : IndexTask(db, model.key);
  String? _error, _current;
  LocalSemantic? _encoder;
  Future<void>? _task;
  static const batchSizes = {2, 4, 8, 16};
  int get batchSize {
    final size = int.tryParse(db.getMeta('search_semantic_batch'));
    return size != null && batchSizes.contains(size) ? size : 4;
  }

  bool get paused => _pause;
  bool get hasErrors => _error != null || (_lastTask?.failed ?? 0) > 0;
  bool get running => _task != null;
  Future<void> get idle => _task ?? Future.value();

  Database _open() {
    final c = sqlite3.open(_path);
    c.execute('''
      PRAGMA auto_vacuum=FULL;
      PRAGMA journal_mode=WAL;
      PRAGMA secure_delete=ON;
      PRAGMA foreign_keys=ON;
      PRAGMA busy_timeout=5000;
      CREATE TABLE IF NOT EXISTS editions (
        id TEXT PRIMARY KEY, scope TEXT NOT NULL, book TEXT NOT NULL,
        model TEXT NOT NULL, total INTEGER NOT NULL, done INTEGER NOT NULL,
        UNIQUE(book,model)
      );
      CREATE TABLE IF NOT EXISTS extraction_issues (
        id TEXT PRIMARY KEY, scope TEXT NOT NULL, book TEXT NOT NULL,
        model TEXT NOT NULL, state TEXT NOT NULL, UNIQUE(book,model)
      );
      CREATE TABLE IF NOT EXISTS segments (
        id TEXT NOT NULL REFERENCES editions(id) ON DELETE CASCADE,
        n INTEGER NOT NULL, chapter TEXT NOT NULL, locator TEXT NOT NULL,
        body TEXT NOT NULL, vector BLOB NOT NULL,
        PRIMARY KEY(id,n)
      ) WITHOUT ROWID;
    ''');
    c.execute('DELETE FROM editions WHERE scope<>?', [_scope]);
    c.execute('DELETE FROM extraction_issues WHERE scope<>?', [_scope]);
    _opened = true;
    return c;
  }

  SemanticModel? get selected {
    final stored = db.getMeta('search_semantic_model');
    return SemanticModel.values
        .where((m) => stored.isEmpty
            ? m.name == Platform.environment['ANX_LOCAL_ENCODER']
            : m.key == stored)
        .firstOrNull;
  }

  // A new file, format, PDF correction (including removal), chunker, model
  // revision, library or recovery generation cannot see the previous vectors.
  String _id(_Source s, SemanticModel model) => sha256
      .convert(utf8.encode(jsonEncode([
        'passages-v1',
        _scope,
        s.book,
        s.format,
        s.sha,
        s.revision,
        model.key
      ])))
      .toString();

  List<_Source> _sources(String? book) => [
        for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.file_sha256,lower(b.format) AS format,
             bl.rel_path,CASE WHEN lower(b.format)='pdf' AND s.limited=0 AND s.passage_count>0
               THEN s.revision END AS revision FROM books b
      JOIN blobs bl ON bl.sha256=b.file_sha256
      LEFT JOIN fts_current s ON s.book_key=b.book_key
      WHERE b.is_deleted=0 AND lower(b.format) IN ('epub','pdf')
      ${book == null ? '' : 'AND b.book_key=?'}
      ORDER BY b.book_key
    ''', [if (book != null) book]))
          (
            book: r['book_key'] as String,
            title: r['title'] as String,
            sha: r['file_sha256'] as String,
            path: blobs.absolutePath(r['rel_path']),
            format: r['format'] as String,
            revision: r['revision'] as String? ?? ''
          )
      ];

  bool _valid(_Source s) => s.format != 'pdf' || s.revision.isNotEmpty;

  Map<String, _Source> _ready(SemanticModel model, String? book) {
    if (!_opened && !File(_path).existsSync()) return {};
    final complete = _cache
        .select(
            'SELECT id FROM editions WHERE model=? AND total=done AND done>0 ${book == null ? '' : 'AND book=?'}',
            [model.key, if (book != null) book])
        .map((r) => r['id'])
        .toSet();
    if (complete.isEmpty) return {};
    return {
      for (final s in _sources(book))
        if (_valid(s) && complete.contains(_id(s, model))) _id(s, model): s
    };
  }

  // The settings catalogue, model statistics and scheduler all compare the
  // same edition key. A partial batch is reusable only for that edition.
  ({Map<String, SemanticBookState> books, int stored}) _stats(
      SemanticModel model, List<_Source> sources, String? book) {
    final books = {
      for (final s in sources) s.book: (state: 'missing', done: 0, total: 0)
    };
    var stored = 0;
    if (_opened || File(_path).existsSync()) {
      final valid = {
        for (final s in sources)
          if (_valid(s)) s.book: _id(s, model)
      };
      final where = "WHERE model=? ${book == null ? '' : 'AND book=?'}";
      final args = [model.key, if (book != null) book];
      for (final r in _cache.select(
          'SELECT id,book,done,total FROM editions $where', args)) {
        final key = r['book'] as String;
        final done = r['done'] as int, total = r['total'] as int;
        stored += done;
        if (!books.containsKey(key)) continue;
        books[key] = valid[key] != r['id']
            ? (state: 'stale', done: 0, total: 0)
            : (
                state: done == total && total > 0 ? 'current' : 'partial',
                done: done,
                total: total
              );
      }
      for (final r in _cache.select(
          'SELECT id,book,state FROM extraction_issues $where', args)) {
        final key = r['book'] as String;
        if (valid[key] != r['id'] || books[key]?.state == 'current') continue;
        books[key] = (state: r['state'] as String, done: 0, total: 0);
      }
    }
    return (books: books, stored: stored);
  }

  Map<String, SemanticBookState> bookStates(SemanticModel model,
          [String? book]) =>
      _stats(model, _sources(book), book).books;

  // Empty or truncated PDFs need a change of text. Re-reading them on each
  // scheduled run would not make their vectors usable.
  Map<String, String> pending(SemanticModel model) {
    final sources = _sources(null);
    final states = _stats(model, sources, null).books;
    final empty = db.db.select('''
      SELECT b.book_key FROM books b JOIN fts_current s ON s.book_key=b.book_key
      WHERE lower(b.format)='pdf' AND (s.passage_count=0 OR s.limited!=0)
    ''').map((r) => r['book_key']).toSet();
    return {
      for (final s in sources)
        if (!empty.contains(s.book) &&
            const {'missing', 'stale', 'partial'}
                .contains(states[s.book]?.state))
          s.book: s.sha
    };
  }

  // A removed source or a PDF with no usable text is not a successful build.
  int countReady(SemanticModel model, Map<String, String> selection) =>
      _ready(model, null)
          .values
          .where((s) => selection[s.book] == s.sha)
          .length;

  // Drop only the derived copies. Deletion in the main database takes
  // effect immediately even before the ordinary metadata sweep reaches it.
  void discardDeletedBook(String book) {
    if (_closed || !_opened && !File(_path).existsSync()) return;
    try {
      _cache.execute('DELETE FROM editions WHERE book=?', [book]);
      _cache.execute('DELETE FROM extraction_issues WHERE book=?', [book]);
    } on SqliteException {
      // The auxiliary cache must never block library or keyword updates.
    }
  }

  Future<bool> ready(String? book, String model) async {
    final m = selected;
    return m != null &&
        model == m.key &&
        await files.available(m) &&
        !_closed &&
        m == selected &&
        _ready(m, book).isNotEmpty;
  }

  Future<Map<String, dynamic>> status(String? book) async {
    final installed = {
      for (final m in SemanticModel.values) m: await files.available(m)
    };
    if (_closed) throw const SemanticUnavailable('书库已关闭。');
    final sources = _sources(book);
    final model = selected;
    final items = <Map<String, Object>>[];
    for (final m in SemanticModel.values) {
      final stats = _stats(m, sources, book);
      final states = stats.books.values;
      int count(String state) => states.where((s) => s.state == state).length;
      items.add({
        'key': m.key,
        'id': m.name,
        'title': m.title,
        'dimensions': m.width,
        'modelBytes': m.modelBytes,
        'tokenizerBytes': m.tokenizerBytes,
        'source': files.source(m) ?? 'missing',
        'imported': files.imported(m).existsSync(),
        'available': installed[m]!,
        'downloading': files.downloading == m,
        'downloaded': files.downloaded(m),
        if (files.errors[m] case final message?) 'downloadError': message,
        'readyBooks': count('current'),
        'staleBooks': count('stale'),
        'unindexedBooks': count('missing'),
        'partialBooks': count('partial'),
        'done': states.fold<int>(0, (n, s) => n + s.done),
        'total': states.fold<int>(0, (n, s) => n + s.total),
        'stored': stats.stored
      });
    }
    return {
      'models': items,
      'runtime': files.runtime,
      'selected': model?.key ?? 'off',
      'books': sources.length,
      'batchSize': batchSize,
      'running': running,
      'paused': _pause,
      'failed': book == null ? _lastTask?.failed ?? 0 : 0,
      'current': book == null ? _current : null,
      'error': book == null ? _error : null
    };
  }

  Future<void> change(String action, String modelKey,
      {String? book, int? batch, Map<String, String>? selection}) async {
    final m = SemanticModel.values.where((m) => m.key == modelKey).firstOrNull;
    if (_closed) throw const SemanticUnavailable('书库已关闭。');
    if (m != null &&
        {'download', 'pauseDownload', 'clearDownload'}.contains(action)) {
      if (!files.runtime || running && action == 'download')
        throw const SemanticUnavailable('请检查编码环境或先暂停建索引。');
      try {
        if (action == 'download') {
          files.start(m);
        } else if (action == 'pauseDownload') {
          if (files.downloading != m)
            throw const SemanticUnavailable('下载任务已变化，请刷新。');
          files.pause();
        } else {
          files.clearPartial(m);
        }
      } on StateError {
        throw const SemanticUnavailable('模型已安装或正在处理。');
      } on FileSystemException {
        throw const SemanticUnavailable('请检查目录权限。');
      }
      return;
    }
    if (action == 'batch') {
      if (running ||
          m == null ||
          selected != m ||
          batch == null ||
          !batchSizes.contains(batch))
        throw const SemanticUnavailable('请先暂停任务并选择支持的批次。');
      db.setMeta('search_semantic_batch', batch.toString());
      return;
    }
    if (action == 'pause') {
      if (!running || selected != m)
        throw const SemanticUnavailable('任务已变化，请刷新。');
      _pause = true;
      return;
    }
    if (action == 'remove' && m != null) {
      if (running) throw const SemanticUnavailable('请先暂停建索引。');
      if (!files.imported(m).existsSync()) {
        throw const SemanticUnavailable('仅可移除当前云库导入的文件。');
      }
      _epoch++;
      try {
        files.remove(m);
      } on FileSystemException {
        throw const SemanticUnavailable('文件暂时无法移除，请检查目录权限。');
      } on StateError {
        throw const SemanticUnavailable('模型正在处理，请稍后再试。');
      }
      if (selected == m) {
        _encoder?.dispose();
        _encoder = null;
        db.setMeta('search_semantic_model', 'off');
        _reset();
      }
      return;
    }
    if (action == 'clear' && m != null) {
      if (running) throw const SemanticUnavailable('请先暂停建索引。');
      _epoch++;
      if (_opened || File(_path).existsSync()) {
        for (final table in const ['editions', 'extraction_issues']) {
          _cache.execute(
              "DELETE FROM $table WHERE model=? ${book == null ? '' : 'AND book=?'}",
              [m.key, if (book != null) book]);
        }
      }
      _reset();
      return;
    }
    final epoch = _epoch;
    if (m == null ? modelKey != 'off' : !await files.available(m))
      throw const SemanticUnavailable('模型未安装或文件校验失败。');
    if (_closed || _epoch != epoch || running)
      throw const SemanticUnavailable('已有任务或模型已变化，请刷新。');
    if (action == 'select') {
      _epoch++;
      _encoder?.dispose();
      _encoder = null;
      db.setMeta('search_semantic_model', modelKey);
      _reset();
      return;
    }
    if (m == null || m != selected || !{'build', 'rebuild'}.contains(action))
      throw const SemanticUnavailable('请选择可用的模型。');
    // The local model check above yields. A keyword job can start while
    // the model files are being checked.
    if (keywordBusy()) throw const SemanticUnavailable('请等待当前关键词索引完成。');
    final sources = _sources(book);
    if (selection != null) {
      sources.removeWhere((s) => selection[s.book] != s.sha);
      if (sources.length != selection.length)
        throw const SemanticUnavailable('所选书籍或版本已变化，请刷新后重新选择。');
    }
    if (sources.isEmpty)
      throw const SemanticUnavailable('未找到可建索引的 EPUB 或 PDF 原件。');
    _epoch++;
    _reset();
    _lastTask = IndexTask(db, m.key)..start();
    _task = _build(m, sources, action == 'rebuild')
        .whenComplete(_lastTask!.finish)
        .catchError((Object error) {
      _error = '建索引中断，请检查模型和剩余空间后继续。';
    }).whenComplete(() {
      _current = null;
      _task = null;
    });
  }

  void _reset() {
    _error = null;
    _lastTask = null;
    _pause = false;
  }

  Future<void> _build(
      SemanticModel model, List<_Source> sources, bool force) async {
    final batchLimit = batchSize;
    for (final original in sources) {
      if (_closed || _pause) return;
      _current = original.title;
      var encoding = false;
      void fail(String reason, {String? state}) {
        _lastTask!.fail(original.book, original.sha, reason);
        // Keep the reason for an unreadable EPUB across restarts without
        // throwing away any completed edition or interrupted vector batch.
        if (state != null && original.format == 'epub' && _same(original)) {
          _cache.execute(
              'INSERT OR REPLACE INTO extraction_issues(id,scope,book,model,state) VALUES(?,?,?,?,?)',
              [_id(original, model), _scope, original.book, model.key, state]);
        }
      }

      try {
        if (!_same(original)) {
          fail('原件或页文字已变化，请刷新后重试。');
          continue;
        }
        if (original.format == 'pdf' && !_valid(original)) {
          await prepareBook(original.book);
        }
        if (_closed || _pause) return;
        final source = _sources(original.book).firstOrNull;
        if (source == null ||
            source.sha != original.sha ||
            source.format != original.format) {
          fail('原件已变化，请刷新后重试。');
          continue;
        }
        if (!_valid(source)) {
          fail('PDF 缺少完整的可用正文，请检查关键词索引和页文字。');
          continue;
        }
        final id = _id(source, model);
        final old = _cache.select(
            'SELECT done,total FROM editions WHERE id=?', [id]).firstOrNull;
        if (!force && old != null && old['done'] == old['total']) continue;
        final chunks = source.format == 'epub'
            ? await extractEpub(source.path, bounded: true)
            : _pdf(source.book);
        if (_closed || _pause) return;
        if (!_same(source)) {
          fail('提取期间原件或页文字已变化，请刷新后重试。');
          continue;
        }
        if (chunks.isEmpty) {
          fail('没有提取到可用正文。', state: 'empty');
          continue;
        }
        _cache.execute('DELETE FROM extraction_issues WHERE book=? AND model=?',
            [source.book, model.key]);
        encoding = true;
        var offset = !force && old != null && old['total'] == chunks.length
            ? old['done'] as int
            : 0;
        if (offset == 0) {
          _cache.execute(
              'INSERT OR REPLACE INTO editions(id,scope,book,model,total,done) VALUES(?,?,?,?,?,0)',
              [id, _scope, source.book, model.key, chunks.length]);
        }
        while (offset < chunks.length) {
          if (_closed || _pause) return;
          final batch = chunks.sublist(
              offset, math.min(offset + batchLimit, chunks.length));
          final vectors = await (_encoder ??= files.worker(model))
              .encode([for (final p in batch) p.text]);
          if (_closed) return;
          if (!_same(source)) {
            fail('编码期间原件或页文字已变化，请刷新后重试。');
            break;
          }
          _cache.execute('BEGIN IMMEDIATE');
          try {
            for (final (i, p) in batch.indexed) {
              _cache.execute('INSERT INTO segments VALUES(?,?,?,?,?,?)',
                  [id, offset++, p.chapter, p.locator, p.text, vectors[i]]);
            }
            _cache
                .execute('UPDATE editions SET done=? WHERE id=?', [offset, id]);
            _cache.execute('COMMIT');
          } catch (_) {
            _cache.execute('ROLLBACK');
            rethrow;
          }
        }
      } on FormatException catch (error) {
        if (encoding) {
          fail('模型返回的向量无效，请检查模型后继续。');
        } else if (error.message.contains('too large')) {
          fail('超出本地语义提取上限。', state: 'limited');
        } else {
          fail('无法解析原件，请检查文件是否完整。', state: 'failed');
        }
      } on FileSystemException {
        fail('无法读取原件或模型文件，请检查文件和权限。', state: encoding ? null : 'failed');
      } catch (_) {
        fail(encoding ? '编码中断，请检查模型和剩余空间后继续。' : '提取失败，请核对原件。');
        rethrow;
      }
    }
  }

  bool _same(_Source source) {
    final current = _sources(source.book).firstOrNull;
    return current != null &&
        current.sha == source.sha &&
        current.format == source.format &&
        current.revision == source.revision;
  }

  List<BookPassage> _pdf(String book) {
    final rows = db.db.select("""
      SELECT p.chapter_raw,p.locator,p.body_raw FROM fts_current s
      JOIN fts_passages p ON p.rowid BETWEEN s.first_row AND s.last_row
      WHERE s.book_key=? AND p.book_key=s.book_key AND p.entity_type='passage' ORDER BY p.rowid
    """, [book]);
    final chunks = <BookPassage>[];
    for (final row in rows) {
      final text = row['body_raw'] as String;
      for (var start = 0; start < text.length;) {
        var end = math.min(start + 600, text.length);
        if (end < text.length) {
          final boundary = text.lastIndexOf(RegExp(r'[。！？.!?\n]'), end - 1);
          if (boundary >= start + 300) end = boundary + 1;
          if (text.codeUnitAt(end - 1) >> 10 == 0x36) end--;
        }
        final chunk = text.substring(start, end);
        if (chunk.trim().isNotEmpty)
          chunks.add(BookPassage(
              text: chunk,
              chapter: row['chapter_raw'],
              locator: row['locator']));
        start = end;
      }
    }
    return chunks;
  }

  /// Follow the unique range CFI from this book's completed EPUB edition.
  /// Read existing text only. No encoder or extraction is needed.
  SemanticHit? adjacentEpub(
      String book, String model, String locator, int direction) {
    final m = selected;
    if (_closed || m == null || m.key != model || direction.abs() != 1) {
      return null;
    }
    final edition = _ready(m, book).entries.firstOrNull;
    if (edition == null || edition.value.format != 'epub') return null;
    final anchors = _cache.select(
        'SELECT n FROM segments WHERE id=? AND locator=? LIMIT 2',
        [edition.key, locator]);
    if (anchors.length != 1) return null;
    final n = (anchors.single['n'] as int) + direction;
    final row = _cache.select(
        'SELECT chapter,locator,body FROM segments WHERE id=? AND n=?',
        [edition.key, n]).firstOrNull;
    if (row == null) return null;
    final source = edition.value;
    return (
      id: edition.key,
      n: n,
      book: book,
      sha: source.sha,
      title: source.title,
      format: source.format,
      chapter: row['chapter'] as String,
      locator: row['locator'] as String,
      text: row['body'] as String,
      score: 0.0
    );
  }

  Future<List<SemanticHit>> search(String query, String key,
      {String? book, int limit = 20, Future<void>? abort}) async {
    final epoch = _epoch;
    final m = selected;
    if (m == null ||
        key != m.key ||
        !await files.available(m) ||
        _closed ||
        epoch != _epoch)
      throw const SemanticUnavailable('模型已变化或不可用，请检查设置或改用关键词。');
    final eligible = _ready(m, book);
    if (eligible.isEmpty) {
      throw const SemanticUnavailable('当前范围没有可用的语义索引。可在索引管理中更新，或打开原书直接查找。');
    }
    final probe = (await (_encoder ??= files.worker(m))
            .encode([query], query: true, abort: abort))
        .single;
    final result = await _rank(_path, eligible, probe, limit);
    if (_closed || epoch != _epoch || selected != m)
      throw const SemanticUnavailable('索引已变化，请重试。');
    final current = _ready(m, book);
    return [
      for (final h in result)
        if (current[h.id]?.book == h.book) h
    ];
  }

  static Future<List<SemanticHit>> _rank(String path,
          Map<String, _Source> eligible, Uint8List vector, int limit) =>
      Isolate.run(() {
        final db = sqlite3.open(path, mode: OpenMode.readOnly);
        try {
          final q = Float32List.sublistView(vector);
          final scores = <({String id, int n, double score})>[];
          final stmt =
              db.prepare('SELECT n,vector FROM segments WHERE id=? ORDER BY n');
          try {
            for (final id in eligible.keys) {
              final rows = stmt.selectCursor([id]);
              while (rows.moveNext()) {
                final row = rows.current;
                final v = Float32List.sublistView(row['vector'] as Uint8List);
                if (v.length != q.length) continue;
                var score = 0.0;
                for (var i = 0; i < q.length; i++) {
                  score += v[i] * q[i];
                }
                if (!score.isFinite ||
                    score <= 0 ||
                    scores.length == limit && score <= scores.last.score)
                  continue;
                final at = scores.indexWhere((s) => s.score < score);
                scores.insert(at < 0 ? scores.length : at,
                    (id: id, n: row['n'] as int, score: score));
                if (scores.length > limit) scores.removeLast();
              }
            }
          } finally {
            stmt.dispose();
          }
          final hits = <SemanticHit>[];
          for (final match in scores) {
            final s = eligible[match.id]!;
            final r = db.select(
                'SELECT chapter,locator,body FROM segments WHERE id=? AND n=?',
                [match.id, match.n]).firstOrNull;
            if (r != null)
              hits.add((
                id: match.id,
                n: match.n,
                book: s.book,
                sha: s.sha,
                title: s.title,
                format: s.format,
                chapter: r['chapter'] as String,
                locator: r['locator'] as String,
                text: r['body'] as String,
                score: match.score
              ));
          }
          return hits;
        } finally {
          db.dispose();
        }
      });

  Future<void> close() async {
    _closed = true;
    _encoder?.dispose();
    files.pause();
    await files.idle;
    await idle;
    if (_opened) _cache.dispose();
  }
}
