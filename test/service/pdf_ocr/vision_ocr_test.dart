import 'dart:io';
import 'dart:ui';

import 'package:anx_reader/service/pdf_ocr/ocr_batch.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/pdf_ocr/vision_ocr.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('vision OCR requires nonempty lines with valid page coordinates', () {
    final lines = VisionOcr.parseLines([
      {
        'text': '阅读',
        'box': [250, 350, 750, 400]
      },
    ]);
    expect(lines.single.box, const Rect.fromLTRB(.25, .35, .75, .4));
    for (final data in [
      'unstructured',
      [],
      [
        {'text': 'missing'}
      ],
      [
        {
          'text': '',
          'box': [0, 0, 1, 1]
        }
      ],
      [
        {
          'text': 'negative',
          'box': [-1, 0, 100, 100]
        }
      ],
      [
        {
          'text': 'outside',
          'box': [0, 0, 1001, 500]
        }
      ],
      [
        {
          'text': 'reversed',
          'box': [800, 0, 500, 500]
        }
      ],
    ]) {
      expect(() => VisionOcr.parseLines(data), throwsFormatException);
    }
  });

  test('a failed vision crop cannot resume as whole page or another engine',
      () async {
    Map<String, dynamic>? job;
    Future<void> save(Map<String, dynamic>? value) async => job = value;
    const rect = Rect.fromLTRB(.2, .3, .9, .7);
    final first = OcrBatch(4, save);
    await first.run(
        pages: [3],
        useRemote: false,
        useVision: true,
        region: rect,
        process: (p, r) async => throw StateError('unavailable'));
    first.dispose();
    final restored = OcrBatch(4, save)..restore(job);
    expect(restored.running, isFalse);
    expect(restored.vision, isTrue);
    expect(restored.area, rect);
    final calls = <int>[];
    for (final (ai, area) in [(false, rect), (true, null)]) {
      await expectLater(
          restored.run(
              pages: [3],
              useRemote: false,
              useVision: ai,
              region: area,
              process: (p, r) async => calls.add(p)),
          throwsStateError);
    }
    expect(calls, isEmpty);
    await restored.run(
        pages: [3],
        useRemote: false,
        useVision: true,
        region: rect,
        process: (p, r) async => calls.add(p));
    expect(calls, [3]);
    expect(job, isNull);
    restored.dispose();
  });

  test('crop keeps page and character coordinates, other lines and corrections',
      () async {
    final temp = await Directory.systemTemp.createTemp('reader-area');
    addTearDown(() => temp.delete(recursive: true));
    final store = OcrStore('sample', supportDirectory: () async => temp);
    const rect = Rect.fromLTRB(.5, .5, 1, 1);
    const line = OcrLine(
        text: 'AB',
        box: Rect.fromLTRB(.25, 0, .75, .5),
        charBoxes: [
          Rect.fromLTRB(.25, 0, .5, .5),
          Rect.fromLTRB(.5, 0, .75, .5)
        ]);
    await store.saveArea(1, rect, [line]);
    final partial = (await store.read(1))!;
    expect(partial.partial, isTrue);
    expect(partial.lines.single.box, const Rect.fromLTRB(.625, .5, .875, .75));
    expect(partial.lines.single.charBoxes.last,
        const Rect.fromLTRB(.75, .5, .875, .75));
    await store.save(1, [line, ...partial.lines]);
    await store.saveArea(
        1, rect, [const OcrLine(text: 'new', box: Rect.fromLTRB(0, 0, 1, 1))]);
    final merged = (await store.read(1))!;
    expect(merged.partial, isFalse);
    expect(merged.lines.map((l) => l.text), ['AB', 'new']);
    await store.save(1, merged.lines, corrected: true);
    await store.saveArea(1, rect, [line]);
    expect((await store.read(1))!.lines.last.text, 'new');
  });
}
