import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/service/book_index/local_tokenizer.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:dart_sentencepiece_tokenizer/dart_sentencepiece_tokenizer.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

import 'compare.dart' show embed;

// Run explicitly, one model per process. No downloads or reader data.
const _root = 'test/fixtures/embedding_bench';
const _sets = [
  'adjacent',
  'adjacent_unseen',
  'adjacent_confirmation',
  'adjacent_blind',
  'adjacent_audit',
];
List<List<String>> _read(String name) => File('$_root/$name.tsv')
    .readAsLinesSync()
    .skip(1)
    .map((s) => s.split('\t'))
    .toList();

// Use the same headings and reading order as reader_search_test.dart.
// The retrieval methods only see the question, candidates and section boundaries.
List<BookPassage> _passages(List<List<String>> rows) {
  final book = <BookPassage>[];
  for (final (i, row) in rows.indexed) {
    final (a, b) = i.isEven ? (row[2], row[3]) : (row[3], row[2]);
    for (final (j, text) in ['记录\n$a', '附录\n$b', '记录\n${row[4]}'].indexed) {
      book.add(BookPassage(
          text: text,
          chapter: '记录',
          locator: '${book.length + 1}',
          chapterId: '$i-${j == 2}'));
    }
  }
  return book;
}

double _score(OrtSession session, List<int> ids) {
  final input = <String, OrtValue>{};
  final run = OrtRunOptions();
  List<OrtValue?> out = [];
  try {
    for (final key in session.inputNames) {
      final values = switch (key) {
        'input_ids' => Int64List.fromList(ids),
        'attention_mask' => Int64List(ids.length)..fillRange(0, ids.length, 1),
        'token_type_ids' => Int64List(ids.length),
        _ => throw UnsupportedError(key)
      };
      input[key] =
          OrtValueTensor.createTensorWithDataList(values, [1, ids.length]);
    }
    out = session.run(run, input, ['logits']);
    return ((out.single!.value as List).single as List).single as double;
  } finally {
    for (final v in out) {
      v?.release();
    }
    for (final v in input.values) {
      v.release();
    }
    run.release();
  }
}

void main() {
  test('compare candidate recall and cross-encoder order', () {
    final env = Platform.environment;
    final variant = env['EVIDENCE_MODEL']!;
    final dir = env['EVIDENCE_DIR']!;
    final path = File(env['EVIDENCE_OUTPUT']!);
    final check = _read('adjacent_results');
    final data = jsonDecode(File('$dir/tokenizer.json').readAsStringSync())
        as Map<String, dynamic>;
    OrtEnv.instance.init();
    addTearDown(OrtEnv.instance.release);
    final options = OrtSessionOptions()
      ..setIntraOpNumThreads(2)
      ..setInterOpNumThreads(1);
    addTearDown(options.release);
    final session = OrtSession.fromFile(File('$dir/model.onnx'), options);
    addTearDown(session.release);
    final mini = variant == 'mini';
    final width = switch (variant) {
      'base' => 768,
      'small' => 384,
      'mini' => 0,
      _ => throw ArgumentError(variant)
    };
    final tokenizer = mini ? null : LocalTokenizer.fromJson(data, isE5: true);
    final pieces = mini
        ? HuggingFaceTokenizerLoader.fromMap({
            ...data,
            'truncation': null,
            'padding': null,
            'pre_tokenizer': {
              ...data['pre_tokenizer'] as Map<String, dynamic>,
              'split': false
            }
          })
        : null;
    List<int> pair(String q, String doc) => [
          ...pieces!.encode(q, addSpecialTokens: true).ids,
          2,
          ...pieces.encode(doc, addSpecialTokens: true).ids.skip(1)
        ];
    if (mini) {
      expect(pair('哪里？', '附录\n张队长'),
          [0, 6, 79942, 32, 2, 2, 6, 27840, 49028, 6, 7489, 155097, 2]);
      _score(session, pair('Why?', 'The driver'));
    } else {
      embed(session, tokenizer!, width, 'test', query: true);
    }
    final output = <Map<String, dynamic>>[];
    final indexTime = Stopwatch();
    for (final group in _sets) {
      final rows = _read(group);
      final passages = _passages(rows);
      final db = PassageStore(':memory:');
      const key = '1:book';
      db.replace(key, passages);
      if (!mini) {
        final batch = db.missingVectors(key, variant, limit: passages.length);
        indexTime.start();
        db.saveVectors(key, variant, batch, [
          for (final p in batch)
            embed(session, tokenizer!, width, p.text, query: false)
        ]);
        indexTime.stop();
      }
      for (final (i, row) in rows.indexed) {
        final q = row[1];
        final targets =
            check.where((r) => r[0] == group && int.parse(r[1]) == i + 1);
        expect(targets, hasLength(2));
        if (!mini) {
          final timer = Stopwatch()..start();
          final v = embed(session, tokenizer!, width, q, query: true);
          final ranked = db
              .search(key, q,
                  model: variant, vector: v, preferSemantic: true, limit: 8)
              .map((p) => p.id!)
              .toList();
          timer.stop();
          final semantic =
              db.semantic(key, variant, v, 24).map((p) => p.id!).toList();
          if (variant == 'small') {
            final baseline = targets.singleWhere((r) => r[2] == 'e5');
            expect(ranked, baseline[10].split(',').take(8).map(int.parse));
            expect(semantic.take(5).join(','), baseline[6]);
          }
          output.add({
            'set': group,
            'i': i + 1,
            'us': timer.elapsedMicroseconds,
            'auto': ranked,
            'semantic': semantic
          });
        } else {
          for (final source in targets) {
            for (final scope in ['passage', 'section']) {
              final ids = source[10].split(',').take(8).map(int.parse).toList();
              expect(ids.take(5).join(','), source[7]);
              final timer = Stopwatch()..start();
              final scores = <int, double>{};
              final seen = <String, double>{};
              for (final id in ids) {
                final p = passages[id - 1];
                final text = scope == 'passage'
                    ? p.text
                    : passages
                        .where((x) => x.chapterId == p.chapterId)
                        .map((x) => x.text)
                        .join('\n');
                scores[id] = seen.putIfAbsent(
                    text, () => _score(session, pair(q, text)));
              }
              final sorted = [...ids]..sort((a, b) {
                  final order = scores[b]!.compareTo(scores[a]!);
                  return order != 0
                      ? order
                      : ids.indexOf(a).compareTo(ids.indexOf(b));
                });
              output.add({
                'set': group,
                'i': i + 1,
                'us': timer.elapsedMicroseconds,
                'encoder': source[2],
                'scope': scope,
                'ids': sorted
              });
            }
          }
        }
      }
      db.close();
    }
    final us = output.map((r) => r['us'] as int).toList()..sort();
    final summary = {
      'model': variant,
      'peak_rss': ProcessInfo.maxRss,
      'index_ms': indexTime.elapsedMilliseconds,
      'p50_us': us[us.length ~/ 2],
      'p95_us': us[(us.length * .95).ceil() - 1]
    };
    stdout.writeln(summary);
    path.writeAsStringSync(jsonEncode({...summary, 'rows': output}));
  }, timeout: const Timeout(Duration(minutes: 8)));
}
