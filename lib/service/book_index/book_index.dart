import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';

import 'book_passage.dart';
import 'embedding_client.dart';
import 'epub_extractor.dart';
import 'passage_store.dart';
import 'recall.dart';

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

  final _inFlight = <int, Future<String>>{};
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

  Future<String> ensure(Book book) {
    final id = book.id;
    return _inFlight.putIfAbsent(
        id,
        () => _prepare(book).whenComplete(() {
              _inFlight.remove(id);
            }));
  }

  Future<Map<int, BookIndexInfo>> inventory({int? bookId}) =>
      _withStore((store) => store.inventory(bookId: bookId));

  /// Extract first, then replace text and vectors in one transaction. A file
  /// that is missing or unreadable must not cost the reader a usable cache.
  Future<String> rebuild(Book book) async {
    final id = book.id;
    await _inFlight[id];
    _fingerprints.remove(id);
    return _inFlight.putIfAbsent(
        id,
        () => _prepare(book, rebuild: true).whenComplete(() {
              _inFlight.remove(id);
            }));
  }

  Future<String> fileKey(Book book) async {
    if (!supports(book)) throw UnsupportedError('Book format');
    final file = File(book.fileFullPath);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file)
      throw const FileSystemException('Book not downloaded');
    final stamp =
        '${file.path}:${stat.modified.microsecondsSinceEpoch}:${stat.size}:${book.md5}';
    var cached = _fingerprints[book.id];
    if (cached == null || cached.stamp != stamp) {
      cached = (
        stamp: stamp,
        digest: (await md5.bind(file.openRead()).first).toString()
      );
      _fingerprints[book.id] = cached;
    }
    return '${book.id}:${cached.digest}';
  }

  Future<String> _prepare(Book book, {bool rebuild = false}) async {
    final key = await fileKey(book);
    final file = File(book.fileFullPath);
    if (rebuild || !await _withStore((store) => store.hasBook(key))) {
      final passages = book.isPdf
          ? await _extractPdf(file.path)
          : await extractEpub(file.path);
      if (passages.isEmpty) throw const NoBookText();
      await _withStore((store) => store.replace(key, passages));
    }
    return key;
  }

  Future<void> remove(int id, {bool reportFailure = false}) async {
    _fingerprints.remove(id);
    try {
      await _inFlight[id];
    } catch (_) {
      // A file can be deleted while extraction is in progress.
    }
    try {
      await _withStore((store) => store.removeBook(id));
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

  Future<List<BookPassage>> comparison(
      Book book,
      ({String locator, String text}) earlier,
      ({String locator, String text}) current) async {
    final key = await ensure(book);
    return _withStore((store) {
      final first = store.selection(key, earlier.locator, earlier.text);
      final second = store.selection(key, current.locator, current.text);
      if (first == null || second == null) return <BookPassage>[];
      return [first, second];
    });
  }

  Future<List<BookPassage>> chapter(String key, String locator) =>
      _withStore((store) => store.chapter(key, locator));

  Future<RecallResult?> recall(
      Book book, String locator, RecallQuery query) async {
    if (locator.isEmpty) return null;
    final key = await ensure(book);
    return _withStore((store) => store.recall(key, locator, query));
  }

  Future<GuideContext> guideContext(
      Book book, String locator, PassageScope scope,
      {List<GuideAnchor> anchors = const []}) async {
    final key = await ensure(book);
    return _withStore(
        (store) => store.guideContext(key, locator, scope, anchors));
  }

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

  Future<LiteralMatches> literal(String key, String query) =>
      _withStore((store) => store.literal(key, query));

  Future<List<BookPassage>> byIds(String key, List<int> ids) =>
      _withStore((store) => store.byIds(key, ids));

  Future<List<SimilarPassage>> related(
          String key, String model, List<double> vector, List<int> exact) =>
      _withStore((store) => store.related(key, model, vector, exact));

  Future<List<BookPassage>> searchLocal(
          String key, String query, String model, List<double> vector,
          {PassageScope scope = PassageScope.whole, String? locator}) =>
      _withStore((store) => store.search(key, query,
          model: model, vector: vector, scope: scope, locator: locator));

  Future<List<BookPassage>> pending(String key, String model) =>
      _withStore((store) => store.missingVectors(key, model, limit: 4));

  Future<void> cacheVectors(String key, String model, List<BookPassage> batch,
          List<List<double>> vectors) =>
      _withStore((store) => store.saveVectors(key, model, batch, vectors));

  Future<List<BookPassage>> search(Book book, String query,
      {int limit = 8,
      PassageScope scope = PassageScope.whole,
      String? locator,
      EmbeddingClient? semantic,
      void Function(int)? onProgress}) async {
    final key = await ensure(book);
    final model = semantic?.key;
    List<double>? probe;
    if (scope == PassageScope.whole && semantic != null && model != null) {
      probe = (await semantic.embed([query])).single;
      var count = 0;
      while (true) {
        final batch = await _withStore(
            (store) => store.missingVectors(key, model, limit: 16));
        if (batch.isEmpty) break;
        final vectors = await semantic.embed(batch.map((p) => p.text).toList());
        if (vectors.any((v) => v.length != probe!.length))
          throw const FormatException('Embedding dimensions');
        await _withStore(
            (store) => store.saveVectors(key, model, batch, vectors));
        count += batch.length;
        onProgress?.call(count);
      }
    }
    return _withStore((store) => store.search(key, query,
        limit: limit,
        vector: probe,
        model: model,
        scope: scope,
        locator: locator));
  }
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
