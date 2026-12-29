import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';

import 'book_index.dart';
import 'local_index.dart';
import 'model_install.dart';

enum LibrarySkip { format, missing, empty, failed }

class LibraryExcerpt {
  LibraryExcerpt(this.book, this.key, this.query, this.passage);

  final Book book;
  final String key;
  final String query;
  final BookPassage passage;

  /// A related passage need not contain the query. Preview the actual
  /// indexed text and only highlight a literal occurrence when it exists.
  BookCitation get citation {
    final match =
        RegExp(RegExp.escape(query), caseSensitive: false, unicode: true)
            .firstMatch(passage.text);
    return BookCitation(
      number: 1,
      source: (fingerprint: key.split(':').last, title: book.title),
      locator: passage.locator,
      digest: BookCitation.hash(passage),
      chapter: passage.chapter,
      start: match?.start ?? 0,
      end: match?.end ?? passage.text.length,
    );
  }

  Future<Book?> currentBook() async {
    try {
      final current = await bookDao.selectBookById(book.id);
      if (current.isDeleted ||
          await BookIndex.instance.ensure(current) != key) {
        return null;
      }
      final original = await BookIndex.instance
          .resolve(current, passage.locator, BookCitation.hash(passage));
      if (original?.locator == passage.locator &&
          original?.text == passage.text) {
        return current;
      }
    } catch (_) {
      // The book may have been removed or replaced since the search.
    }
    return null;
  }
}

class LibraryBookHits {
  LibraryBookHits(this.book, this.key, this.query, LiteralMatches matches)
      : _ids = matches.ids,
        _joined = matches.joined,
        shown = [LibraryExcerpt(book, key, query, matches.first!)];

  final Book book;
  final String key;
  final String query;
  final List<int> _ids;
  final Set<int> _joined;
  final List<LibraryExcerpt> shown;
  int get count => _ids.length;
  int get nextCount => (count - shown.length).clamp(0, 5);
  bool loading = false;

  Future<void> more() async {
    if (loading || nextCount == 0) return;
    loading = true;
    try {
      if (await shown.first.currentBook() == null) {
        throw StateError('Book changed');
      }
      final ids = _ids.skip(shown.length).take(nextCount).toList();
      final page = await BookIndex.instance.byIds(key, ids, joined: _joined);
      shown.addAll(page.map((p) => LibraryExcerpt(book, key, query, p)));
    } finally {
      loading = false;
    }
  }
}

/// One explicit submission. Keep just the first matching passage per book
/// in memory until the reader asks for more. Never download a file or model.
class LibrarySearch {
  LibrarySearch(String input, {this.semantic = false}) : query = input.trim();

  final String query;
  final bool semantic;
  final results = <LibraryBookHits>[];
  final skipped = <Book, LibrarySkip>{};
  final related = <({LibraryExcerpt excerpt, double score})>[];
  int total = 0;
  int done = 0;
  int count = 0;
  int semanticBooks = 0;
  int semanticAvailableBooks = 0;
  bool running = false;
  bool stopped = false;
  bool failed = false;
  Book? active;

  void stop() {
    if (!running) return;
    running = false;
    stopped = true;
    active = null;
  }

  Future<void> run(void Function() changed) async {
    if (query.isEmpty || running || stopped) return;
    running = true;
    try {
      final books = (await bookDao.selectNotDeleteBooks())
          .where((book) => !book.isComic)
          .toList(growable: false);
      if (stopped) return;
      total = books.length;
      final index = BookIndex.instance;
      LocalModel? model;
      List<double>? vector;
      if (semantic) {
        try {
          model = await selectedLocalModel();
        } catch (_) {
          // Local models are optional, even when the preference is enabled.
        }
      }
      for (final book in books) {
        if (stopped) return;
        active = book;
        changed();
        if (stopped) return;
        try {
          if (!BookIndex.supports(book)) {
            skipped[book] = LibrarySkip.format;
          } else if (!await File(book.fileFullPath).exists()) {
            skipped[book] = LibrarySkip.missing;
          } else {
            if (stopped) return;
            final key = await index.ensure(book);
            if (stopped) return;
            final matches = await index.literal(key, query);
            if (stopped) return;
            if (model != null) {
              try {
                final stats = await index.stats(key, model.key);
                if (stopped) return;
                // Only complete model vectors contribute to semantic coverage.
                // A passage text index alone still supports keyword search, but
                // does not mean this book can participate in semantic search.
                if (stats.total > 0 && stats.done == stats.total) {
                  semanticAvailableBooks++;
                  vector ??=
                      await LocalIndex.instance.encodeQuery(model, query);
                  if (stopped) return;
                  final hits =
                      await index.related(key, model.key, vector, matches.ids);
                  if (stopped) return;
                  semanticBooks++;
                  related.addAll(hits.map((hit) => (
                        excerpt: LibraryExcerpt(book, key, query, hit.passage),
                        score: hit.score,
                      )));
                  related.sort((a, b) => b.score.compareTo(a.score));
                  if (related.length > 8) related.length = 8;
                }
              } catch (_) {
                // Don't retry a broken encoder for every book in the library.
                if (vector == null) model = null;
              }
            }
            if (stopped) return;
            if (matches.first != null) {
              results.add(LibraryBookHits(book, key, query, matches));
              count += matches.ids.length;
            }
          }
        } on NoBookText {
          if (!stopped) skipped[book] = LibrarySkip.empty;
        } catch (_) {
          if (!stopped) skipped[book] = LibrarySkip.failed;
        }
        if (stopped) return;
        done++;
      }
    } catch (_) {
      if (!stopped) failed = true;
    } finally {
      running = false;
      active = null;
      if (!stopped) changed();
    }
  }
}
