import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<List<String>> _rows(String name) =>
    File('test/fixtures/embedding_bench/$name.tsv')
        .readAsLinesSync()
        .skip(1)
        .map((s) => s.split('\t'))
        .toList();

/// Offline only. Originals live outside the repository. Each book gets its own
/// scratch index, so the passage IDs correspond to the one-based reading order.
/// An optional previously built *test* index is copied, never opened in place.
void main() {
  test('compare known quotations and open-ended questions on long EPUBs',
      () async {
    SharedPreferences.setMockInitialValues({});
    final env = Platform.environment;
    final books = env['ANX_LONG_BOOKS']!;
    final models = env['ANX_TEST_MODELS']!;
    final scratch = Directory.systemTemp.createTempSync('anx-long-books-');
    final previous = (documentPath, testCacheDirOverride);
    addTearDown(() async {
      documentPath = previous.$1;
      testCacheDirOverride = previous.$2;
      await scratch.delete(recursive: true);
    });
    final runs = [
      for (final name in [
        'long_books',
        'long_books_check',
        'long_books_followup'
      ])
        for (final row in _rows(name)) (name, row)
    ];
    final variants = {
      for (final row in _rows('long_books_rephrased')) row.first: row.last
    };
    const m = LocalModel.e5;
    final install = ModelInstall(supportDirectory: () async => scratch);
    await install.importFiles(
        m, [File('$models/e5/model.onnx'), File('$models/e5/tokenizer.json')]);
    final job = LocalIndex(installer: install);
    final encoder = LocalEncoder(m, await install.directory(m));
    addTearDown(job.dispose);
    addTearDown(encoder.close);
    final index = BookIndex.instance;
    for (final tag in runs.map((r) => r.$2.first).toSet()) {
      final work = scratch.createTempSync('book-');
      documentPath = work.path;
      testCacheDirOverride = work;
      final book = Book.mock()..filePath = 'sample.epub';
      await File('$books/$tag/sample.epub').copy(book.fileFullPath);
      if (env['ANX_COPY_TEST_INDEX'] == '1') {
        await File('$books/$tag/book_index.db')
            .copy('${work.path}/book_index.db');
      }
      final original = await extractEpub(book.fileFullPath);
      expect(await job.start(book, m), isTrue);
      expect(job.done, original.length);
      for (final (name, row) in runs.where((r) => r.$2.first == tag)) {
        final gold = <int>{};
        for (final anchor in row.last.split('+')) {
          final hit = original.indexed
              .where(
                  (e) => e.$2.text.toLowerCase().contains(anchor.toLowerCase()))
              .single;
          gold.add(hit.$1 + 1);
          // Separate verbatim task. Never pass the anchors to a question.
          final literal = await ReaderMatches.find(
              book, anchor, ReaderSearchMode.keyword,
              limit: 1);
          while (literal.hasMore) {
            await literal.more();
          }
          final match =
              literal.passages.singleWhere((p) => p.locator == hit.$2.locator);
          final saved = await index.resolve(
              book, match.locator, BookCitation.hash(match));
          expect(saved?.text, hit.$2.text);
        }
        final question = row[1];
        for (final q in [
          question,
          if (variants[question] case final translated?) translated
        ]) {
          final vec = (await encoder.encode([q], query: true)).single;
          final semantic =
              await index.semantic(await index.ensure(book), m.key, vec, 5);
          final words = await ReaderMatches.forChat(book, q,
              limit: 5, model: () async => null);
          final auto = await ReaderMatches.forChat(book, q,
              limit: 5, model: () async => m, encode: (m, q) async => vec);
          expect(auto.mode, 'hybrid');
          final context = await auto.matches.context();
          List<int> ids(List<BookPassage> items) =>
              items.map((p) => p.id!).toList();
          for (final p in auto.matches.passages) {
            final saved =
                await index.resolve(book, p.locator, BookCitation.hash(p));
            expect(saved?.text, p.text);
          }
          stdout.writeln(jsonEncode({
            'set': name,
            'book': tag,
            'question': q,
            'gold': gold.toList(),
            'lex': ids(words.matches.passages),
            'sem': ids(semantic),
            'auto': ids(auto.matches.passages),
            'context': [for (final n in context) n.passage.id]
          }));
        }
      }
    }
  }, timeout: const Timeout(Duration(minutes: 30)));
}
