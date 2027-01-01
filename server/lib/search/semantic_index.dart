import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_sync_core/book_passage.dart';
import 'package:anx_sync_core/epub_extractor.dart';
import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';
import '../storage/book_text_extractor.dart';
import 'index_task.dart';
import 'local_semantic.dart';
import 'semantic_model.dart';
import 'search_read.dart';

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
  String revision,
  String? issue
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
  String? entityKey,
  int sectionIndex,
  int sectionTotal,
  int start,
  int length,
  double score
});

typedef SemanticPage = ({
  List<SemanticHit> hits,
  int total,
  Map<String, int> byBook
});
typedef _Match = ({String id, int n, double score});
typedef _Chunk = ({
  BookPassage passage,
  String? entityKey,
  int sectionIndex,
  int sectionTotal,
  int start,
});

// Keep native EPUB ranges, but do not hand an entire book from one isolate
// to the other. Stage the verified sections in a private temporary file before
// publishing any vector. Reuse unchanged headings across adjacent passages.
Future<int> _stageEpub(String path, File file) => Isolate.run(() {
      final sink = file.openSync(mode: FileMode.writeOnly);
      var count = 0;
      String? chapter;
      try {
        visitEpubSections(path, (passages) {
          final buffer = StringBuffer();
          for (final p in passages) {
            buffer.writeln(jsonEncode(
                [p.chapter == chapter ? null : p.chapter, p.locator, p.text]));
            chapter = p.chapter;
            if (++count % 48 == 0) {
              sink.writeStringSync(buffer.toString());
              buffer.clear();
            }
          }
          if (buffer.isNotEmpty) sink.writeStringSync(buffer.toString());
        });
        return count;
      } finally {
        sink.closeSync();
      }
    });

Stream<_Chunk> _epubChunks(File file) async* {
  String? chapter;
  await for (final line in file
      .openRead()
      .transform(utf8.decoder)
      .transform(const LineSplitter())) {
    final row = jsonDecode(line) as List;
    chapter = row.first ?? chapter;
    yield (
      passage: BookPassage(chapter: chapter!, locator: row[1], text: row[2]),
      entityKey: null,
      sectionIndex: 0,
      sectionTotal: 1,
      start: 0,
    );
  }
}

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
  static const _pausedModel = 'search_semantic_paused';
  late bool _pause = db.getMeta(_pausedModel) == selected?.key;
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
  bool get buildInterrupted => _error != null;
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
      CREATE TABLE IF NOT EXISTS chapter_starts (
        id TEXT NOT NULL REFERENCES editions(id) ON DELETE CASCADE,
        section_index INTEGER NOT NULL, n INTEGER NOT NULL,
        PRIMARY KEY(id,section_index)
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS segment_sources (
        id TEXT NOT NULL, n INTEGER NOT NULL, entity_key TEXT,
        section_index INTEGER NOT NULL, section_total INTEGER NOT NULL,
        start INTEGER NOT NULL, length INTEGER NOT NULL, PRIMARY KEY(id,n),
        FOREIGN KEY(id,n) REFERENCES segments(id,n) ON DELETE CASCADE
      ) WITHOUT ROWID;
    ''');
    c.execute('DELETE FROM editions WHERE scope<>?', [_scope]);
    c.execute('DELETE FROM extraction_issues WHERE scope<>?', [_scope]);
    // Earlier EPUB extractors reported book-wide size limits as permanent
    // gaps. Retry on the next reader-initiated or scheduled build only.
    if (c.userVersion == 0) {
      c.execute("DELETE FROM extraction_issues WHERE state='limited'");
      c.userVersion = 1;
    }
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

  // Keep the catalogue denominator identical to keyword search, even if a
  // supported book has no original. Native EPUB ranges are independent of
  // the keyword rows. For other formats the rows are the source of truth.
  List<_Source> _sources(String? book) => [
        for (final r in db.db.select('''
      SELECT b.book_key,b.title,b.file_sha256,lower(b.format) AS format,
             bl.rel_path,
             CASE WHEN lower(b.format)='epub' THEN ''
                  WHEN z.book_key IS NULL AND (s.passage_count=0 OR s.limited!=0 OR lower(b.format)!='pdf') THEN NULL
                  WHEN lower(b.format)='pdf' THEN s.revision
                  ELSE CAST(s.indexed_at_ms AS TEXT) END AS revision,
             CASE WHEN bl.sha256 IS NULL OR e.reason='unavailable' THEN 'unavailable'
                  WHEN lower(b.format)='epub' OR z.book_key IS NULL THEN NULL
                  WHEN s.limited!=0 THEN 'limited'
                  WHEN e.reason IS NOT NULL THEN 'failed'
                  WHEN s.passage_count=0 THEN 'empty' END AS issue
      FROM books b LEFT JOIN blobs bl ON bl.sha256=b.file_sha256
      LEFT JOIN fts_current s ON s.book_key=b.book_key
      LEFT JOIN fts_boundaries z ON z.book_key=s.book_key
      LEFT JOIN fts_extraction_errors e ON e.book_key=s.book_key
      WHERE b.is_deleted=0 AND ${BookTextExtractor.formatsSql}
      ${book == null ? '' : 'AND b.book_key=?'}
      ORDER BY b.book_key
    ''', [if (book != null) book]))
          (
            book: r['book_key'] as String,
            title: r['title'] as String,
            sha: r['file_sha256'] as String? ?? '',
            path:
                r['rel_path'] == null ? '' : blobs.absolutePath(r['rel_path']),
            format: r['format'] as String,
            revision: r['revision'] as String? ?? '',
            issue: r['issue'] as String?
          )
      ];

  bool _valid(_Source s) =>
      s.issue == null && (s.format == 'epub' || s.revision.isNotEmpty);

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
    for (final source in sources) {
      if (source.issue case final issue?) {
        books[source.book] = (state: issue, done: 0, total: 0);
      }
    }
    return (books: books, stored: stored);
  }

  Map<String, SemanticBookState> bookStates(SemanticModel model,
          [String? book]) =>
      _stats(model, _sources(book), book).books;

  // Do not repeatedly schedule a book whose current source is empty,
  // incomplete or unreadable. A new edition is eligible automatically.
  Map<String, String> pending(SemanticModel model) {
    final sources = _sources(null);
    final states = _stats(model, sources, null).books;
    return {
      for (final s in sources)
        if (const {'missing', 'stale', 'partial'}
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
        'emptyBooks': count('empty'),
        'limitedBooks': count('limited'),
        'failedBooks': count('failed'),
        'unavailableBooks': count('unavailable'),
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
      {String? book,
      int? batch,
      Map<String, String>? selection,
      bool Function()? active}) async {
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
      db.setMeta(_pausedModel, modelKey);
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
      _error = null;
      _lastTask = null;
      return;
    }
    final epoch = _epoch;
    if (m == null ? modelKey != 'off' : !await files.available(m))
      throw const SemanticUnavailable('模型未安装或文件校验失败。');
    if (_closed || _epoch != epoch || running || active?.call() == false)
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
    final sources = _sources(book)
      ..removeWhere((s) => s.issue == 'unavailable');
    if (selection != null) {
      sources.removeWhere((s) => selection[s.book] != s.sha);
      if (sources.length != selection.length)
        throw const SemanticUnavailable('所选书籍或版本已变化，请刷新后重新选择。');
    }
    if (sources.isEmpty) throw const SemanticUnavailable('未找到可建立语义索引的原件。');
    _epoch++;
    _reset();
    _lastTask = IndexTask(db, m.key)..start();
    _task = _build(m, sources, action == 'rebuild', active)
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
    if (db.getMeta(_pausedModel).isNotEmpty) db.setMeta(_pausedModel, '');
    _pause = false;
  }

  Future<void> _build(SemanticModel model, List<_Source> sources, bool force,
      bool Function()? active) async {
    final batchLimit = batchSize;
    for (final original in sources) {
      if (_closed || _pause || active?.call() == false) return;
      _current = original.title;
      Directory? staging;
      StreamIterator<_Chunk>? reader;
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
        if (original.format != 'epub' && !_valid(original)) {
          await prepareBook(original.book);
        }
        if (_closed || _pause || active?.call() == false) return;
        final source = _sources(original.book).firstOrNull;
        if (source == null ||
            source.sha != original.sha ||
            source.format != original.format) {
          fail('原件已变化，请刷新后重试。');
          continue;
        }
        if (!_valid(source)) {
          fail('缺少完整的可用正文，请检查原件、关键词索引和页文字。');
          continue;
        }
        final id = _id(source, model);
        final old = _cache.select(
            'SELECT done,total FROM editions WHERE id=?', [id]).firstOrNull;
        if (!force && old != null && old['done'] == old['total']) continue;
        final int total;
        File? sections;
        Iterable<_Chunk> rows = const [];
        if (source.format == 'epub') {
          // Use conversion scratch so startup also removes interrupted runs.
          staging = await Directory(blobs.tmpRoot).createTemp('anx-convert-');
          sections = File('${staging.path}/sections');
          total = await _stageEpub(source.path, sections);
        } else {
          rows = _indexedPassages(source.book);
          total = await _countChunks(rows, active);
        }
        if (_closed || _pause || active?.call() == false) return;
        if (!_same(source)) {
          fail('提取期间原件或页文字已变化，请刷新后重试。');
          continue;
        }
        if (total == 0) {
          fail('没有提取到可用正文。', state: 'empty');
          continue;
        }
        _cache.execute('DELETE FROM extraction_issues WHERE book=? AND model=?',
            [source.book, model.key]);
        encoding = true;
        var offset = !force && old != null && old['total'] == total
            ? old['done'] as int
            : 0;
        if (offset == 0) {
          _cache.execute(
              'INSERT OR REPLACE INTO editions(id,scope,book,model,total,done) VALUES(?,?,?,?,?,0)',
              [id, _scope, source.book, model.key, total]);
        }
        final iterator = rows.skip(offset).iterator;
        if (sections != null) {
          reader = StreamIterator(_epubChunks(sections).skip(offset));
        }
        while (offset < total) {
          if (_closed || _pause || active?.call() == false) return;
          final batch = <_Chunk>[];
          while (batch.length < batchLimit) {
            if (reader == null) {
              if (!iterator.moveNext()) break;
              batch.add(iterator.current);
            } else {
              if (!await reader.moveNext()) break;
              batch.add(reader.current);
            }
          }
          if (batch.isEmpty) {
            fail('原文分段已变化，请重新建立索引。');
            break;
          }
          final vectors = await (_encoder ??= files.worker(model))
              .encode([for (final p in batch) p.passage.text]);
          if (_closed) return;
          if (!_same(source)) {
            fail('编码期间原件或页文字已变化，请刷新后重试。');
            break;
          }
          _cache.execute('BEGIN IMMEDIATE');
          try {
            for (final (i, chunk) in batch.indexed) {
              final p = chunk.passage;
              var chapter = p.chapter;
              // Native EPUB chapters can split inside a spine item. Only
              // shared keyword sections have one heading per section index.
              if (chunk.entityKey != null && chapter.length > 256) {
                _cache.execute(
                    'INSERT OR IGNORE INTO chapter_starts VALUES(?,?,?)',
                    [id, chunk.sectionIndex, offset]);
                if (_cache.updatedRows == 0) chapter = chapterPreview(chapter);
              }
              _cache.execute('INSERT INTO segments VALUES(?,?,?,?,?,?)',
                  [id, offset, chapter, p.locator, p.text, vectors[i]]);
              _cache.execute(
                  'INSERT OR REPLACE INTO segment_sources VALUES(?,?,?,?,?,?,?)',
                  [
                    id,
                    offset,
                    chunk.entityKey,
                    chunk.sectionIndex,
                    chunk.sectionTotal,
                    chunk.start,
                    p.text.length
                  ]);
              offset++;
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
        } else if (error.message == 'Incomplete EPUB section') {
          fail('EPUB 正文有章节缺失，请核对原件。', state: 'limited');
        } else if (error.message.contains('too large')) {
          fail('超出本地语义提取上限。', state: 'limited');
        } else {
          fail('无法解析原件，请检查文件是否完整。', state: 'failed');
        }
      } on FileSystemException catch (error) {
        if ((error.path ?? '').startsWith(blobs.tmpRoot) &&
            original.format == 'epub') {
          fail('无法读写 EPUB 临时文件，请检查权限和剩余空间。');
        } else {
          fail('无法读取原件或模型文件，请检查文件和权限。', state: encoding ? null : 'failed');
        }
      } catch (_) {
        fail(encoding ? '编码中断，请检查模型和剩余空间后继续。' : '提取失败，请核对原件。');
        rethrow;
      } finally {
        await reader?.cancel();
        if (staging != null) await staging.delete(recursive: true);
      }
    }
  }

  bool _same(_Source source) {
    final current = _sources(source.book).firstOrNull;
    return current != null &&
        current.sha == source.sha &&
        current.format == source.format &&
        current.revision == source.revision &&
        current.issue == source.issue;
  }

  // Count with the same splitter used for encoding. Paginate SQLite reads
  // so large originals do not need a second in-memory copy, and never hold
  // a cursor on the shared library connection while waiting for the model.
  Future<int> _countChunks(
      Iterable<_Chunk> chunks, bool Function()? active) async {
    if (chunks is List<_Chunk>) return chunks.length;
    var total = 0;
    for (final _ in chunks) {
      if (++total % 48 == 0) {
        await Future<void>.delayed(Duration.zero);
        if (_closed || _pause || active?.call() == false) break;
      }
    }
    return total;
  }

  Iterable<_Chunk> _indexedPassages(String book) sync* {
    var last = 0;
    while (true) {
      final rows = db.db.select("""
        SELECT p.rowid,p.entity_key,p.section_index,p.section_total,p.chapter_raw,p.locator,p.body_raw FROM fts_current s
        JOIN fts_passages p ON p.rowid BETWEEN s.first_row AND s.last_row
        WHERE s.book_key=? AND p.book_key=s.book_key AND p.entity_type='passage'
        AND p.rowid>? ORDER BY p.rowid LIMIT 48
      """, [book, last]);
      if (rows.isEmpty) return;
      for (final row in rows) {
        last = row['rowid'] as int;
        final text = row['body_raw'] as String;
        for (var start = 0; start < text.length;) {
          var end = math.min(start + 600, text.length);
          if (end < text.length) {
            final boundary = text.lastIndexOf(RegExp(r'[。！？.!?\n]'), end - 1);
            if (boundary >= start + 300) end = boundary + 1;
            if (text.codeUnitAt(end - 1) >> 10 == 0x36) end--;
          }
          // Search normalizes whitespace at the ends of a quotation. Keep
          // its exact row offset so even a split after a newline can reopen.
          final raw = text.substring(start, end);
          final chunk = raw.trim();
          if (chunk.isNotEmpty)
            yield (
              entityKey: row['entity_key'] as String,
              sectionIndex: row['section_index'] as int,
              sectionTotal: row['section_total'] as int,
              start: start + raw.indexOf(chunk),
              passage: BookPassage(
                  text: chunk,
                  chapter: row['chapter_raw'],
                  locator: row['locator'])
            );
          start = end;
        }
      }
    }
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
    return _hit(_cache, edition.value, edition.key, n);
  }

  /// Resolve only a real anchor in the selected model's current edition. A
  /// caller may read neighbouring chunks but cannot change the source book.
  SemanticHit? passage(String book, String entityKey, {int offset = 0}) {
    final m = selected;
    if (_closed || m == null) return null;
    final key = entityKey.split(':');
    if (key.length != 3 || key.first != 'semantic') return null;
    final n = int.tryParse(key.last);
    if (n == null || n < 0 || '$n' != key.last) return null;
    final source = _ready(m, book)[key[1]];
    if (source == null) return null;
    if (offset != 0 &&
        _cache.select(
            'SELECT 1 FROM segments WHERE id=? AND n=?', [key[1], n]).isEmpty) {
      return null;
    }
    return _hit(_cache, source, key[1], n + offset);
  }

  // A hybrid search ranks keyword rows after the vector pass. Keep the
  // same edition check alive until both result sets have been merged.
  bool Function() watchEditions(String? book) {
    final m = selected;
    final epoch = _epoch;
    final ready = m == null ? null : _ready(m, book);
    return () =>
        !_closed &&
        epoch == _epoch &&
        selected == m &&
        (m == null ||
            const MapEquality<String, _Source>()
                .equals(ready, _ready(m, book)));
  }

  List<SemanticHit> hydrate(List<SemanticHit> hits) {
    if (hits.isEmpty) return [];
    final m = selected;
    if (_closed || m == null) throw const SemanticUnavailable('索引已变化，请重试。');
    final ready = _ready(m, null);
    return [
      for (final h in hits)
        if (ready[h.id] case final source?
            when source.book == h.book && source.sha == h.sha)
          _hit(_cache, source, h.id, h.n, score: h.score) ??
              (throw const SemanticUnavailable('索引已变化，请重试。'))
        else
          throw const SemanticUnavailable('索引已变化，请重试。')
    ];
  }

  static const _hitSql = '''
      SELECT s.chapter,s.locator,CASE WHEN ? OR a.length IS NULL THEN s.body END AS body,
             a.entity_key,a.section_index,a.section_total,a.start,a.length
      FROM segments s LEFT JOIN segment_sources a ON a.id=s.id AND a.n=s.n
      WHERE s.id=? AND s.n=?
    ''';

  static SemanticHit? _hit(Database db, _Source source, String id, int n,
      {double score = 0,
      bool metadataOnly = false,
      PreparedStatement? statement}) {
    final params = [metadataOnly ? 0 : 1, id, n];
    final row =
        (statement?.select(params) ?? db.select(_hitSql, params)).firstOrNull;
    if (row == null) return null;
    var chapter = row['chapter'] as String;
    if (row['entity_key'] != null &&
        chapter.length >= 256 &&
        chapter.endsWith('…')) {
      final full = db.select('''
        SELECT s.chapter FROM chapter_starts c
        JOIN segments s ON s.id=c.id AND s.n=c.n
        WHERE c.id=? AND c.section_index=?
      ''', [id, row['section_index']]).firstOrNull?['chapter'] as String?;
      if (full != null && chapterPreview(full) == chapter) chapter = full;
    }
    return (
      id: id,
      n: n,
      book: source.book,
      sha: source.sha,
      title: source.title,
      format: source.format,
      chapter: chapter,
      locator: row['locator'] as String,
      text: metadataOnly ? '' : row['body'] as String,
      length: row['length'] as int? ?? (row['body'] as String).length,
      entityKey: row['entity_key'] as String?,
      start: row['start'] as int? ?? 0,
      sectionIndex: row['section_index'] as int? ?? 0,
      sectionTotal: row['section_total'] as int? ?? 1,
      score: score
    );
  }

  Future<List<SemanticHit>> search(String query, String key,
          {String? book, int limit = 20, Future<void>? abort}) async =>
      (await searchPage(query, key, book: book, limit: limit, abort: abort))
          .hits;

  Future<SemanticPage> searchPage(String query, String key,
      {String? book,
      int offset = 0,
      int? limit,
      bool metadataOnly = false,
      Future<void>? abort}) async {
    if (offset < 0 || limit != null && limit < 1) {
      throw ArgumentError('Invalid semantic page');
    }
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
    final result =
        await _rank(_path, eligible, probe, offset, limit, metadataOnly, abort);
    if (_closed ||
        epoch != _epoch ||
        selected != m ||
        !const MapEquality<String, _Source>()
            .equals(eligible, _ready(m, book))) {
      throw const SemanticUnavailable('索引已变化，请重试。');
    }
    return result;
  }

  static Future<SemanticPage> _rank(
          String path,
          Map<String, _Source> eligible,
          Uint8List vector,
          int offset,
          int? limit,
          bool metadataOnly,
          Future<void>? abort) =>
      searchRead(path, abort, (db) {
        final q = Float32List.sublistView(vector);
        // Keep the weakest retained candidate at the top. Ties use a stable
        // book key and chunk ordinal so page boundaries never lose ties.
        int compare(_Match a, _Match b) {
          final score = a.score.compareTo(b.score);
          if (score != 0) return score;
          final book = eligible[b.id]!.book.compareTo(eligible[a.id]!.book);
          return book != 0 ? book : b.n.compareTo(a.n);
        }

        final scores = HeapPriorityQueue<_Match>(compare);
        final byBook = <String, int>{};
        var total = 0;
        final stmt =
            db.prepare('SELECT n,vector FROM segments WHERE id=? ORDER BY n');
        try {
          for (final entry in eligible.entries) {
            final book = entry.value.book;
            final rows = stmt.selectCursor([entry.key]);
            while (rows.moveNext()) {
              final row = rows.current;
              final v = Float32List.sublistView(row['vector'] as Uint8List);
              if (v.length != q.length)
                throw const FormatException('Invalid vector width');
              var score = 0.0;
              for (var i = 0; i < q.length; i++) {
                score += v[i] * q[i];
              }
              if (!score.isFinite)
                throw const FormatException('Invalid vector');
              if (score <= 0) continue;
              total++;
              byBook[book] = (byBook[book] ?? 0) + 1;
              final match = (id: entry.key, n: row['n'] as int, score: score);
              if (limit != null && scores.length - offset >= limit) {
                if (compare(match, scores.first) <= 0) continue;
                scores.removeFirst();
              }
              scores.add(match);
            }
          }
        } finally {
          stmt.dispose();
        }
        final hits = <SemanticHit>[];
        final read = db.prepare(_hitSql);
        try {
          for (final match in scores.toList().reversed.skip(offset)) {
            final hit = _hit(db, eligible[match.id]!, match.id, match.n,
                score: match.score,
                metadataOnly: metadataOnly,
                statement: read);
            if (hit == null) throw const SemanticUnavailable('索引已变化，请重试。');
            hits.add(hit);
          }
        } finally {
          read.dispose();
        }
        return (hits: hits, total: total, byBook: byBook);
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
