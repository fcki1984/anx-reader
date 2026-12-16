import 'dart:async';

import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
      'page preview is inclusive, sorted, unique and accepts Chinese delimiters',
      () {
    final pages = parseOcrPages('80， 37 – 52, 48, 37—40', 486)!;
    expect(pages.length, 17);
    expect(formatOcrPages(pages), '37–52, 80');
    expect(parseOcrPages('1-486', 486), List.generate(486, (i) => i + 1));
    expect(parseOcrPages('37', 486), [37]);
    for (final item in [
      '',
      '1,',
      '0',
      '-1',
      '52-37',
      '1-99999999999999999999999',
      '1-487',
      '0-20',
      '1.3'
    ]) {
      expect(parseOcrPages(item, 486), isNull, reason: item);
    }
  });

  test(
      'remote pause persists the exact remaining pages, never auto-starts, retries failures only',
      () async {
    Map<String, dynamic>? stored;
    Future<void> save(Map<String, dynamic>? job) async => stored = job;
    final calls = <int>[];
    final batch = OcrBatch(486, save);
    await batch.run(
        pages: [37, 39, 40, 80],
        useRemote: true,
        process: (page, replace) async {
          calls.add(page);
          expect(replace, isFalse);
          if (page == 37) throw StateError('offline');
          if (page == 39) batch.pause();
        });
    expect(calls, [37, 39]);
    expect(batch.completed, 1);
    expect(batch.failed, [37]);
    expect(stored,
        {'pages': '37, 40, 80', 'failed': '37', 'total': 4, 'remote': true});
    batch.dispose();
    final restored = OcrBatch(486, save)..restore(stored);
    expect(restored.running, isFalse);
    expect(restored.remote, isTrue);
    expect(restored.remaining, [37, 40, 80]);
    expect(restored.failed, [37]);
    await expectLater(
        restored.run(
            pages: [1, 37, 40, 80],
            useRemote: true,
            process: (p, r) async => calls.add(p)),
        throwsStateError);
    expect(calls, [37, 39]);
    await restored.run(
        pages: restored.remaining,
        useRemote: true,
        process: (p, _) async {
          calls.add(p);
          if (p == 40) throw StateError('offline');
        });
    expect(restored.completed, 3);
    expect(restored.remaining, [40]);
    await restored.run(
        pages: restored.remaining,
        useRemote: true,
        process: (p, replace) async {
          calls.add(p);
          expect(replace, isFalse);
        });
    expect(calls, [37, 39, 37, 40, 80, 40]);
    expect(restored.completed, 4);
    expect(stored, isNull);
  });

  test('closing the book during a page leaves a resumable checkpoint',
      () async {
    Map<String, dynamic>? stored;
    final batch = OcrBatch(10, (job) async => stored = job);
    final started = Completer<void>();
    final done = Completer<void>();
    final calls = <int>[];
    final run = batch.run(
        pages: [1, 3, 5],
        useRemote: false,
        process: (p, _) async {
          calls.add(p);
          if (p == 3) {
            started.complete();
            await done.future;
          }
        });
    await started.future;
    batch.dispose();
    done.complete();
    await run;
    expect(calls, [1, 3]);
    expect(stored?['pages'], '3, 5');
    final restored = OcrBatch(10, (job) async => stored = job)..restore(stored);
    await restored.discard();
    expect(restored.pending, isFalse);
    expect(stored, isNull);
  });

  test('a failed model download preserves the scope and allows retry',
      () async {
    final batch = OcrBatch(100, (_) async {});
    await expectLater(
        batch.run(
            pages: [66],
            useRemote: false,
            prepare: () async => throw StateError('offline'),
            process: (_, unused) async => fail('unexpected page')),
        throwsStateError);
    expect(batch.running, isFalse);
    expect(batch.remaining, [66]);
    bool? replace;
    await batch.run(
        pages: batch.remaining,
        useRemote: false,
        process: (_, r) async => replace = r);
    expect(replace, isTrue);
    expect(batch.pending, isFalse);
  });
}
