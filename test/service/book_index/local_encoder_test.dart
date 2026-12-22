import 'dart:async';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter_test/flutter_test.dart';

double dot(List<double> a, List<double> b) =>
    List.generate(a.length, (i) => a[i] * b[i]).reduce((a, b) => a + b);

void main() {
  final root = Platform.environment['ANX_TEST_MODELS'];
  test('expired and invalid requests drain without leaving a worker', () async {
    final dir = Directory.systemTemp.createTempSync('anx-invalid-encoder-');
    addTearDown(() => dir.delete(recursive: true));
    final worker = LocalEncoder(LocalModel.bge, dir);
    await expectLater(
        worker.encode(['expired'],
            query: true, deadline: DateTime.fromMillisecondsSinceEpoch(0)),
        throwsA(isA<TimeoutException>()));
    expect(LocalEncoder.liveWorkers, 0);
    final first = expectLater(worker.encode(['invalid']), throwsStateError);
    final next = expectLater(worker.encode(['queued']), throwsStateError);
    worker.close();
    worker.close();
    await Future.wait([first, next, worker.stopped]);
    expect(LocalEncoder.liveWorkers, 0);
    await expectLater(worker.encode(['closed']), throwsStateError);
  });
  test('EPUB hybrid indexing resumes and reuses local vectors', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final dir = Directory.systemTemp.createTempSync('anx-offline-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() {
      documentPath = old;
      testCacheDirOverride = null;
      dir.deleteSync(recursive: true);
    });
    final model = LocalModel.bge;
    final installer = ModelInstall(supportDirectory: () async => dir);
    await installer.importFiles(model,
        [File('$root/bge/model.onnx'), File('$root/bge/tokenizer.json')]);
    final book = Book.mock()..filePath = 'sample.epub';
    final archive = Archive();
    for (final entry in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><head><title>测试章节</title></head><body><p>${"植物通过光合作用吸收二氧化碳。" * 480}</p><p>${"气温下降时，液态水会凝固成冰。" * 24}</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(entry.key, entry.value));
    }
    File(book.fileFullPath).writeAsBytesSync(ZipEncoder().encode(archive));
    final job = LocalIndex(installer: installer);
    final index = BookIndex.instance;
    final key = await index.ensure(book);
    void pauseAfterBatch() {
      if (job.done > 0 && !job.paused) job.pause();
    }

    job.addListener(pauseAfterBatch);
    expect(await job.start(book, model), isFalse);
    job.removeListener(pauseAfterBatch);
    final initial = await index.stats(key, model.key);
    expect(initial.done, 4);
    await prefs.setInt(localBatchKey, 8);
    void pauseAfterEight() {
      if (job.done > initial.done && !job.paused) job.pause();
    }

    job.addListener(pauseAfterEight);
    expect(await job.start(book, model), isFalse);
    job.removeListener(pauseAfterEight);
    expect(job.done, 12);
    expect((await index.stats(key, model.key)).done, job.done);
    expect(initial.total, greaterThan(job.done));
    expect(await job.start(book, model), isTrue);
    expect((await index.stats(key, model.key)).done, initial.total);
    expect((await job.search(book, model, '为什么冬天河面会冻住？')).first.text,
        contains('凝固'));
    expect(await job.start(book, model), isTrue);
    expect(
        (await index.stats(key, model.key)).bytes, greaterThan(initial.bytes));
  }, skip: root == null ? 'Set ANX_TEST_MODELS' : false);
  for (final m in LocalModel.values) {
    test('${m.name} offline semantic ranking with real weights', () async {
      final worker = LocalEncoder(m, Directory('$root/${m.name}'));
      try {
        final texts = await worker
            .encode(['气温下降时，液态水会凝固成冰。', '植物通过光合作用吸收二氧化碳。', '运动有助于保持身体健康。']);
        final queries = await Future.wait([
          worker.encode(['为什么冬天河面会冻住？'], query: true),
          worker.encode(['运动有助于保持身体健康。']),
        ]);
        final q = queries.first.single;
        expect(dot(queries.last.single, texts.last), closeTo(1, 1e-5));
        expect(dot(q, q), closeTo(1, 1e-5));
        expect(dot(q, texts.first), greaterThan(dot(q, texts[1])));
        expect(dot(q, texts.first), greaterThan(dot(q, texts[2])));
        if (m == LocalModel.e5) {
          final en =
              (await worker.encode(['How does ice form?'], query: true)).single;
          expect(dot(en, texts.first), greaterThan(dot(en, texts[1])));
        }
        final long = (await worker.encode(['长段落测试。' * 130])).single;
        expect(dot(long, long), closeTo(1, 1e-5));
      } finally {
        worker.close();
        await worker.stopped;
      }
    },
        skip: root == null
            ? 'Set ANX_TEST_MODELS to local model directory'
            : false);
  }
}
