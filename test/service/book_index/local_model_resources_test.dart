import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../fixtures/embedding_bench/sample_book.dart';

void main() {
  final root = Platform.environment['ANX_TEST_MODELS'];
  for (final model in LocalModel.values) {
    test('${model.name} real local queries, indexing and worker exit',
        () async {
      SharedPreferences.setMockInitialValues({});
      final dir = Directory.systemTemp.createTempSync('anx-model-rss-');
      final old = documentPath;
      documentPath = dir.path;
      testCacheDirOverride = dir;
      addTearDown(() async {
        documentPath = old;
        testCacheDirOverride = null;
        await dir.delete(recursive: true);
      });
      final installer = ModelInstall(supportDirectory: () async => dir);
      final job = LocalIndex(installer: installer);
      addTearDown(job.dispose);
      final modelDir = await installer.directory(model);
      await modelDir.create(recursive: true);
      for (final name in ['model.onnx', 'tokenizer.json']) {
        await File('$root/${model.name}/$name').copy('${modelDir.path}/$name');
      }
      final book = Book.mock().copyWith(id: 9701, filePath: 'work.epub');
      final rows =
          writeAdjacentBook(book.fileFullPath, fixture: 'adjacent_followup');
      int peak = 0, workers = 0;
      void sample() {
        peak = max(peak, ProcessInfo.currentRss);
        workers = max(workers, LocalEncoder.liveWorkers);
      }

      final timer =
          Timer.periodic(const Duration(milliseconds: 10), (_) => sample());
      addTearDown(timer.cancel);
      String mib(int n) => (n / 1048576).toStringAsFixed(1);
      void report(String step) {
        sample();
        stdout.writeln(
            '${model.name} $step RSS=${mib(ProcessInfo.currentRss)} MiB peak=${mib(peak)} workers=${LocalEncoder.liveWorkers}/$workers');
      }

      Future<void> waitExit() async {
        for (int i = 0; i < 2000 && LocalEncoder.liveWorkers > 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(LocalEncoder.liveWorkers, 0);
      }

      report('baseline');
      Future<int> query(String text) async {
        final sw = Stopwatch()..start();
        final v = await job.encodeQuery(model, text);
        expect(v.length, model.dimensions);
        return sw.elapsedMilliseconds;
      }

      report('cold=${await query(rows.first[1])}ms');
      await waitExit();
      final repeated = [for (final row in rows.take(5)) await query(row[1])];
      await waitExit();
      report('repeated=$repeated');
      final building = job.start(book, model);
      while (job.busy && LocalEncoder.liveWorkers == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(job.busy, isTrue);
      final simultaneous =
          await Future.wait([for (final row in rows.take(3)) query(row[1])]);
      expect(await building, isTrue);
      await waitExit();
      report('building=${job.total}, concurrent=$simultaneous');
      final path = Stopwatch()..start();
      final stalled = job.encodeQuery(model, '首问为什么' * 300,
          timeout: const Duration(milliseconds: 100));
      await expectLater(stalled, throwsA(isA<TimeoutException>()));
      report('timeout=${path.elapsedMilliseconds}ms');
      await waitExit();
      report('stopped=${path.elapsedMilliseconds}ms');
      await Future<void>.delayed(const Duration(seconds: 1));
      report('after1s');

      // Query an already indexed book while building another one. Neither
      // expiring one request nor the batch can redirect a search to that book.
      final other = Book.mock().copyWith(id: 9702, filePath: 'another.epub');
      writeEpub(other.fileFullPath, '<p>${"这是与问题无关的另一本书。" * 600}</p>');
      final indexing = job.start(other, model);
      while (job.busy && LocalEncoder.liveWorkers == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(job.busy, isTrue);
      final sw = Stopwatch()..start();
      final expired = expectLater(
          job.encodeQuery(model, '过期问题',
              timeout: const Duration(milliseconds: 1)),
          throwsA(isA<TimeoutException>()));
      final results = await Future.wait([
        for (final row in rows.take(3))
          ReaderMatches.forChat(book, row[0],
              limit: 5, model: () async => model, encode: job.encodeQuery)
      ]);
      for (final (i, result) in results.indexed) {
        expect(result.mode, 'hybrid');
        expect(result.matches.passages.first.text, contains(rows[i][0]));
        expect(result.matches.key, startsWith('${book.id}:'));
      }
      await expired;
      report('3 hybrid searches while indexing=${sw.elapsedMilliseconds}ms');
      expect(await indexing, isTrue);
      await waitExit();
      report('released');
      expect(workers, 1);
      expect(LocalEncoder.liveWorkers, 0);
    },
        timeout: const Timeout(Duration(minutes: 3)),
        skip: root == null ? 'Set ANX_TEST_MODELS' : false);
  }
}
