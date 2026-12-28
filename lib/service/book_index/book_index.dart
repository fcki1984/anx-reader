import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import 'book_passage.dart';
import 'epub_extractor.dart';
import 'passage_store.dart';

export 'book_passage.dart';

Future<T> _withStore<T>(T Function(PassageStore) task) async {
  final path = p.join((await getAnxCacheDir()).path, 'book_index.db');
  return Isolate.run(() {
    final store = PassageStore(path);
    try {
      return task(store);
    } finally {
      store.close();
    }
  });
}

class BookIndex {
  BookIndex._();
  static final instance = BookIndex._();

  static bool supports(Book book) =>
      book.isPdf || book.filePath.toLowerCase().endsWith('.epub');

  final _inFlight = <int, _IndexTask>{};
  final _writes = <int, Future<void>>{};
  final _replacedFiles = <(int, String)>{};
  final _fingerprints = <int, ({String stamp, String digest})>{};

  Future<void> warmUp(Book book) async {
    if (!supports(book)) return;
    try {
      await ensure(book);
    } catch (e) {
      AnxLog.warning(
          'Book index unavailable for ${book.id} (${e.runtimeType})');
    }
  }

  Future<String> ensure(Book book) => _start(book);

  Future<String> _start(Book book, {bool rebuild = false}) async {
    final id = book.id;
    // A queued batch may still hold the old Book, and the original file
    // can still exist if another library row shares it. A restored library
    // may legitimately change paths again, so consult SQLite on mismatch.
    final file = (id, book.fileFullPath);
    if (_replacedFiles.contains(file)) {
      final current = await bookDao.selectBookById(id);
      if (current.isDeleted || current.filePath != book.filePath) {
        throw StateError('Book changed');
      }
      _replacedFiles.remove(file);
    }
    final active = _inFlight[id];
    if (active != null &&
        active.path == book.fileFullPath &&
        active.md5 == book.md5 &&
        (!rebuild || active.rebuild)) {
      return active.result;
    }

    final task = _IndexTask(book.fileFullPath, book.md5, rebuild);
    _inFlight[id] = task;
    if (rebuild) _fingerprints.remove(id);
    task.result = _prepare(book, task).whenComplete(() {
      if (_inFlight[id] == task) _inFlight.remove(id);
    });
    return task.result;
  }

  Future<Map<int, BookIndexInfo>> inventory({int? bookId}) =>
      _withStore((store) => store.inventory(bookId: bookId));

  /// Extract first, then replace text and vectors in one transaction. A file
  /// that is missing or unreadable must not cost the reader a usable cache.
  Future<String> rebuild(Book book) => _start(book, rebuild: true);

  Future<String> fileKey(Book book) => _fileKey(book);

  Future<String> _fileKey(Book book, [_IndexTask? task]) async {
    if (!supports(book)) throw UnsupportedError('Book format');
    final file = File(book.fileFullPath);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const FileSystemException('Book not downloaded');
    }
    final stamp =
        '${file.path}:${stat.modified.microsecondsSinceEpoch}:${stat.size}:${book.md5}';
    var cached = _fingerprints[book.id];
    if (cached == null || cached.stamp != stamp) {
      cached = (
        stamp: stamp,
        digest: (await md5.bind(file.openRead()).first).toString()
      );
      if (task == null || _inFlight[book.id] == task) {
        _fingerprints[book.id] = cached;
      }
    }
    return '${book.id}:${cached.digest}';
  }

  // Only serialize SQLite writes. A slow extraction for an older edition
  // must not delay opening its replacement, even if a PDF page is stalled.
  Future<void> _write(int id, Future<void> Function() operation) {
    final previous = _writes[id] ?? Future<void>.value();
    final result = previous.then((_) => operation());
    final barrier = result.catchError((Object _) {});
    _writes[id] = barrier;
    return result.whenComplete(() {
      if (_writes[id] == barrier) _writes.remove(id);
    });
  }

  // Keep the task's Future out of the worker isolate's closure.
  static Future<bool> _hasBook(String key) =>
      _withStore((store) => store.hasBook(key));

  static Future<void> _replace(String key, List<BookPassage> passages) =>
      _withStore((store) => store.replace(key, passages));

  Future<String> _prepare(Book book, _IndexTask task) async {
    final id = book.id;
    void checkCurrent() {
      if (_inFlight[id] != task) throw StateError('Book changed');
    }

    final key = await _fileKey(book, task);
    await _writes[id];
    checkCurrent();
    if (task.rebuild || !await _hasBook(key)) {
      checkCurrent();
      final passages = book.isPdf
          ? await _extractPdf(task.path)
          : await extractEpub(task.path);
      checkCurrent();
      if (passages.isEmpty) throw const NoBookText();
      await _write(id, () {
        checkCurrent();
        return _replace(key, passages);
      });
    }
    checkCurrent();
    return key;
  }

  Future<void> remove(int id,
      {bool reportFailure = false, String? replacedPath}) async {
    if (replacedPath != null) _replacedFiles.add((id, replacedPath));
    _inFlight.remove(id);
    _fingerprints.remove(id);
    try {
      await _write(id, () => _withStore((store) => store.removeBook(id)));
    } catch (e) {
      AnxLog.warning('Could not clear index for $id (${e.runtimeType})');
      if (reportFailure) rethrow;
    }
  }

  Future<List<BookPassage>> nearby(Book book, String selected,
      {String? locator}) async {
    if (!supports(book)) return const [];
    try {
      final key = await ensure(book);
      return await _withStore(
          (store) => store.nearby(key, selected, locator: locator));
    } catch (_) {
      return const [];
    }
  }

  Future<BookPassage?> selection(Book book, String locator, String text) async {
    final key = await ensure(book);
    return _withStore((store) => store.selection(key, locator, text));
  }

  Future<BookPassage?> resolveExcerpt(
      Book book, String fingerprint, String excerpt) async {
    if (book.isDeleted || !supports(book)) return null;
    final key = '${book.id}:$fingerprint';
    try {
      if (await ensure(book) != key) return null;
      final passage =
          await _withStore((store) => store.uniqueExcerpt(key, excerpt));
      return await fileKey(book) == key ? passage : null;
    } catch (_) {
      // Missing book files and incomplete local indexes are preview-only.
      return null;
    }
  }

  Future<List<BookPassage>> chapter(String key, String locator) =>
      _withStore((store) => store.chapter(key, locator));

  Future<List<BookPassage>> recent(Book book, String locator,
      {int limit = 8}) async {
    if (!supports(book) || limit <= 0) return const [];
    try {
      final key = await ensure(book);
      return await _withStore(
          (store) => store.recent(key, locator, limit: limit));
    } catch (_) {
      return const [];
    }
  }

  Future<BookPassage?> resolve(Book book, String locator, String digest,
      {PassageScope scope = PassageScope.whole, String? boundary}) async {
    if (!supports(book)) return null;
    try {
      final key = await ensure(book);
      return await _withStore((store) => store.resolve(key, locator, digest,
          scope: scope, boundary: boundary));
    } catch (_) {
      return null;
    }
  }

  Future<({int total, int done, int bytes})> stats(String key, String model) =>
      _withStore((store) => store.stats(key, model));

  Future<Uint8List> packVectors(String key, String model, int width) =>
      _withStore((store) => store.packVectors(key, model, width));

  Future<int> unpackVectors(
          String key, String model, int width, Uint8List data) =>
      _withStore((store) => store.unpackVectors(key, model, width, data));

  Future<LiteralMatches> literal(String key, String query,
          {String? question}) =>
      _withStore((store) => store.literal(key, query, question: question));

  Future<List<BookPassage>> byIds(String key, List<int> ids,
          {Set<int> joined = const {}}) =>
      _withStore((store) => store.byIds(key, ids, joined: joined));

  Future<List<PassageContext>> adjacent(
          String key, List<BookPassage> hits, Set<int> joined) =>
      _withStore((store) => store.adjacent(key, hits, joined));

  Future<List<SimilarPassage>> related(
          String key, String model, List<double> vector, List<int> exact) =>
      _withStore((store) => store.related(key, model, vector, exact));

  Future<List<BookPassage>> searchLocal(
          String key, String query, String model, List<double> vector,
          {int limit = 8,
          bool preferSemantic = false,
          PassageScope scope = PassageScope.whole,
          String? locator}) =>
      _withStore((store) => store.search(key, query,
          limit: limit,
          model: model,
          vector: vector,
          preferSemantic: preferSemantic,
          scope: scope,
          locator: locator));

  Future<List<BookPassage>> pending(String key, String model,
          {int limit = 4}) =>
      _withStore((store) => store.missingVectors(key, model, limit: limit));

  Future<void> cacheVectors(String key, String model, List<BookPassage> batch,
          List<List<double>> vectors) =>
      _withStore((store) => store.saveVectors(key, model, batch, vectors));

  Future<List<BookPassage>> search(Book book, String query,
      {int limit = 8,
      PassageScope scope = PassageScope.whole,
      String? locator}) async {
    final key = await ensure(book);
    return _withStore((store) =>
        store.search(key, query, limit: limit, scope: scope, locator: locator));
  }

  Future<List<BookPassage>> semantic(
          String key, String model, List<double> vector, int limit) =>
      _withStore((store) => store.semantic(key, model, vector, limit));
}

class _IndexTask {
  _IndexTask(this.path, this.md5, this.rebuild);
  final String path;
  final String? md5;
  final bool rebuild;
  late final Future<String> result;
}

class NoBookText implements Exception {
  const NoBookText();
}

Future<List<BookPassage>> _extractPdf(String path) async {
  await pdfrxFlutterInitialize();
  // This document has no viewer to drive progressive loading. Waiting for
  // an unloaded page would otherwise block every lookup after the first page.
  final document = await PdfDocument.openFile(path);
  try {
    final result = <BookPassage>[];
    for (final (i, page) in document.pages.indexed) {
      final text = (await page.loadStructuredText(ensureLoaded: true)).fullText;
      result.addAll(splitPdfText(text, i + 1));
    }
    return result;
  } finally {
    await document.dispose();
  }
}

Iterable<BookPassage> splitPdfText(String text, int page) sync* {
  int start = 0;
  while (start < text.length) {
    int end = math.min(start + 600, text.length);
    if (end < text.length) {
      final boundary = text.lastIndexOf(RegExp(r'[。！？.!?\n]'), end - 1);
      if (boundary >= start + 300) end = boundary + 1;
      if (text.codeUnitAt(end - 1) >> 10 == 0x36) end--;
    }
    final chunk = text.substring(start, end);
    if (chunk.trim().isNotEmpty) {
      yield BookPassage(
          text: chunk,
          chapter: 'Page $page',
          chapterId: '/6/${page * 2}',
          locator: PdfLocator.encodeSelectionAnchor(
              startPage: page, startOffset: start, endOffset: end));
    }
    start = end;
  }
}
