import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/service/book_index/local_tokenizer.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:onnxruntime_v2/onnxruntime_v2.dart';

// LocalEncoder fixes E5's width at 384. Keep the model experiment separate
// while using the app's tokenizer, ONNX settings, pooling and passage store.
List<double> _embed(
    OrtSession session, LocalTokenizer tokenizer, int width, String text,
    {required bool query}) {
  final ids = tokenizer.encode(text, query: query).single;
  final inputs = <String, OrtValue>{};
  final run = OrtRunOptions();
  List<OrtValue?> outputs = [];
  try {
    for (final name in session.inputNames) {
      final data = switch (name) {
        'input_ids' => Int64List.fromList(ids),
        'attention_mask' => Int64List(ids.length)..fillRange(0, ids.length, 1),
        'token_type_ids' => Int64List(ids.length),
        _ => throw UnsupportedError(name),
      };
      inputs[name] =
          OrtValueTensor.createTensorWithDataList(data, [1, ids.length]);
    }
    outputs = session.run(run, inputs, ['last_hidden_state']);
    final tokens = (outputs.single!.value as List).single as List;
    final mean = Float64List(width);
    for (final row in tokens.cast<List>()) {
      if (row.length != width) throw StateError('Wrong model dimensions');
      for (var i = 0; i < width; i++) {
        mean[i] += (row[i] as double) / tokens.length;
      }
    }
    final norm = sqrt(mean.fold<double>(0, (n, v) => n + v * v));
    if (!norm.isFinite || norm == 0) throw StateError('Invalid embedding');
    return [for (final v in mean) v / norm];
  } finally {
    for (final tensor in outputs) {
      tensor?.release();
    }
    for (final tensor in inputs.values) {
      tensor.release();
    }
    run.release();
  }
}

void main() {
  test('offline multilingual E5 benchmark', () {
    final env = Platform.environment;
    final dir = env['E5_DIR']!;
    final model = env['E5_SIZE']!;
    final width = switch (model) {
      'small' => 384,
      'base' => 768,
      _ => throw ArgumentError(model),
    };
    final lines =
        File('test/fixtures/embedding_bench/cases.tsv').readAsLinesSync();
    final cases = lines.skip(1).map((line) => line.split('\t')).toList();
    expect(cases.map((row) => row.first).toSet().length, cases.length);
    expect(cases.every((row) => row.length == 5 && !row.contains('')), isTrue);
    final db = PassageStore(':memory:');
    addTearDown(db.close);
    final results = <String, Object>{
      'model': model,
      'width': width,
      'cases': cases.length,
      'model_bytes': File('$dir/model.onnx').lengthSync(),
      'tokenizer_bytes': File('$dir/tokenizer.json').lengthSync(),
      'initial_rss_bytes': ProcessInfo.currentRss,
    };
    final clock = Stopwatch()..start();
    final tokenizer = LocalTokenizer.fromJson(
        jsonDecode(File('$dir/tokenizer.json').readAsStringSync()),
        isE5: true);
    OrtEnv.instance.init();
    addTearDown(OrtEnv.instance.release);
    final options = OrtSessionOptions()
      ..setIntraOpNumThreads(2)
      ..setInterOpNumThreads(1);
    addTearDown(options.release);
    final session = OrtSession.fromFile(File('$dir/model.onnx'), options);
    addTearDown(session.release);
    _embed(session, tokenizer, width, '图书馆几点开门？', query: true);
    results['first_query_us'] = clock.elapsedMicroseconds;
    results['ort'] = OrtEnv.version;
    clock.reset();
    for (final lang in [1, 2]) {
      final key = '$lang:synthetic';
      db.replace(key, [
        for (final row in cases)
          BookPassage(text: row[lang], chapter: '', locator: row.first),
      ]);
      while (true) {
        final batch = db.missingVectors(key, model, limit: 4);
        if (batch.isEmpty) break;
        db.saveVectors(key, model, batch, [
          for (final p in batch)
            _embed(session, tokenizer, width, p.text, query: false),
        ]);
      }
    }
    results['index_us'] = clock.elapsedMicroseconds;
    final archive = db.packVectors('1:synthetic', model, width);
    expect(archive.length, VectorArchive.size(cases.length, width));
    results['archive_bytes'] = archive.length;
    results['archive_10000_bytes'] = VectorArchive.size(10000, width);
    results['max_passages'] = (VectorArchive.maxBytes - 64) ~/ (32 + 4 * width);
    final timings = <int>[];
    for (final (label, query, lang) in [
      ('zh_zh', 3, 1),
      ('zh_en', 3, 2),
      ('en_zh', 4, 1)
    ]) {
      final ranks = <String, int>{};
      for (final row in cases) {
        clock.reset();
        final probe =
            _embed(session, tokenizer, width, row[query], query: true);
        final hits = db.semantic('$lang:synthetic', model, probe, 3);
        timings.add(clock.elapsedMicroseconds);
        final rank = hits.indexWhere((p) => p.locator == row.first) + 1;
        ranks[row.first] = rank;
      }
      results[label] = {
        'hit1': ranks.values.where((r) => r == 1).length,
        'hit3': ranks.values.where((r) => r != 0).length,
        'misses_at_1': {...ranks}..removeWhere((_, rank) => rank == 1),
      };
    }
    results['peak_rss_bytes'] = ProcessInfo.maxRss;
    timings.sort();
    results['query_p50_us'] = timings[(timings.length * .50).ceil() - 1];
    results['query_p95_us'] = timings[(timings.length * .95).ceil() - 1];
    File(env['E5_OUTPUT']!).writeAsStringSync(jsonEncode(results));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
