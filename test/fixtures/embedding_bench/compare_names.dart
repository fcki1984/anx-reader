import 'dart:io';

import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:flutter_test/flutter_test.dart';

// Experimental rerankers for the 2.0.3 comparison only. The first result
// is enough to compare the changes that hurt the title and pronoun cases.
final _question = RegExp(r'^([一-鿿]{2,4}?)(?:为什么|为何|如何|怎么|是什么|有什么|什么时候)');
final _quoted = RegExp(r'“([^”]{2,20})”');

List<BookPassage> _firstHits(String query, List<BookPassage> hits) {
  final first = hits.first;
  final hint = (_quoted.firstMatch(query) ?? _question.firstMatch(query))?[1];
  if (hint == null) return List.filled(4, first);
  bool mentions(BookPassage p) => p.text.contains(hint);
  final sameInitial = RegExp('(?:^|[^一-鿿])${hint[0]}[一-鿿]');
  final rest = query
      .replaceAll(hint, ' ')
      .replaceAll(RegExp('为什么|如何|怎么|为何|什么时候|是什么|有什么|哪里|哪些|什么'), ' ');
  final words =
      RegExp(r'(?=([一-鿿]{2}))').allMatches(rest).map((m) => m[1]!).toSet();
  return [
    first,
    hits.firstWhere(mentions, orElse: () => first),
    if (!mentions(first) &&
        sameInitial.hasMatch(first.text) &&
        mentions(hits[1]))
      hits[1]
    else
      first,
    hits.take(3).firstWhere((p) => mentions(p) && words.any(p.text.contains),
        orElse: () => first),
  ];
}

void main() {
  test('compare Chinese name, title and pronoun retrieval offline', () async {
    final root = Platform.environment['ANX_TEST_MODELS']!;
    final cases = File('test/fixtures/embedding_bench/names.tsv')
        .readAsLinesSync()
        .skip(1)
        .map((s) => s.split('\t'))
        .toList();
    expect(cases, hasLength(36));
    for (final model in LocalModel.values) {
      final encoder = LocalEncoder(model, Directory('$root/${model.name}'));
      addTearDown(encoder.close);
      final counts = <String, List<int>>{};
      for (final book in cases.map((r) => r[0]).toSet()) {
        final rows = cases.where((r) => r[0] == book).toList();
        final db = PassageStore(':memory:');
        addTearDown(db.close);
        const key = '1:fixture';
        final texts = [for (final row in rows) ...row.skip(3)];
        db.replace(key, [
          for (int i = 0; i < texts.length; i++)
            BookPassage(
                text: 'Scene ${i + 1}\n${texts[i]}',
                chapter: '',
                locator: '${i + 1}'),
        ]);
        final batch = db.missingVectors(key, model.key, limit: texts.length);
        db.saveVectors(key, model.key, batch,
            await encoder.encode([for (final p in batch) p.text]));
        for (final (i, row) in rows.indexed) {
          final query = row[2];
          expect(db.literal(key, query).ids, isEmpty);
          final vector = (await encoder.encode([query], query: true)).single;
          final hits = db.search(key, query,
              model: model.key, vector: vector, preferSemantic: true, limit: 8);
          expect(hits, hasLength(8));
          final countsForGroup =
              counts.putIfAbsent(row[1], () => List.filled(4, 0));
          for (final (method, hit) in _firstHits(query, hits).indexed) {
            if (hit.locator == '${2 * i + 1}') countsForGroup[method]++;
          }
        }
      }
      stdout.writeln(
          '${model.name} first hits [baseline, phrase, initial, context] $counts');
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
