import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/topic_record.dart';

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
  String get fingerprint => key.split(':').last;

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
        shown = [LibraryExcerpt(book, key, query, matches.first!)];

  final Book book;
  final String key;
  final String query;
  final List<int> _ids;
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
      final page = await BookIndex.instance.byIds(key, ids);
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
      final books = await bookDao.selectNotDeleteBooks();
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
                if (stats.total > 0 && stats.done == stats.total) {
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

/// Kept only for the lifetime of the search page. A duplicate import of the
/// same file is one source, even if its database ID or title differs.
class LibrarySelection {
  final _books = <String, List<LibraryExcerpt>>{};
  int get bookCount => _books.length;
  Iterable<LibraryExcerpt> get items => _books.values.expand((e) => e);

  bool contains(LibraryExcerpt hit) =>
      _books[hit.fingerprint]
          ?.any((e) => e.passage.locator == hit.passage.locator) ??
      false;

  bool toggle(LibraryExcerpt hit) {
    final book = _books[hit.fingerprint];
    if (book == null) {
      if (_books.length == 2) return false;
      _books[hit.fingerprint] = [hit];
    } else if (contains(hit)) {
      book.removeWhere((e) => e.passage.locator == hit.passage.locator);
      if (book.isEmpty) _books.remove(hit.fingerprint);
    } else {
      if (book.length == 4) return false;
      book.add(hit);
    }
    return true;
  }

  TopicRecord draft() {
    if (bookCount != 2) throw StateError('Select two books');
    TopicSelection source(List<LibraryExcerpt> hits) => TopicSelection.capture((
          book: (
            title: hits.first.book.title,
            fingerprint: hits.first.fingerprint
          ),
          passages: hits.map((h) => h.passage).toList(),
        ), hits.first.query);
    return TopicRecord(
        question: items.first.query,
        a: source(_books.values.first),
        b: source(_books.values.last));
  }
}
