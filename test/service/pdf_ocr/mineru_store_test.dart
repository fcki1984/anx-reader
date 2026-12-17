import 'dart:io';
import 'dart:ui';

import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  Future<Directory> support() async => root;
  OcrStore store([String id = 'book1']) =>
      OcrStore(id, supportDirectory: support);

  setUp(() async => root = await Directory.systemTemp.createTemp('anx-ocr-'));
  tearDown(() => root.delete(recursive: true));

  const machine = [
    OcrLine(text: '识别', box: Rect.fromLTRB(0.1, 0.1, 0.8, 0.2), charBoxes: [
      Rect.fromLTRB(0.1, 0.1, 0.5, 0.2),
      Rect.fromLTRB(0.5, 0.1, 0.8, 0.2),
    ])
  ];
  const corrected = [OcrLine(text: '校对结果', box: Rect.zero)];

  test('cache survives reopen and isolates books, pages and blank pages',
      () async {
    expect(await store().read(1), isNull);
    await store().save(1, machine);
    await store().save(2, []);
    final first = (await store().read(1))!;
    expect(first.corrected, isFalse);
    expect(first.lines.single.text, '识别');
    expect(first.lines.single.box, machine.single.box);
    expect(first.lines.single.charBoxes, machine.single.charBoxes);
    expect((await store().read(2))!.lines, isEmpty);
    expect(await store('book2').read(1), isNull);
    expect(await store().read(3), isNull);
  });

  test('late results and cache clearing cannot replace corrections', () async {
    await store().save(1, machine);
    await store().save(1, corrected, corrected: true);
    await store().save(1, machine);
    await store().save(2, machine);
    await store('book2').save(1, machine);
    expect((await store().read(1))!.lines.single.text, '校对结果');
    await store().clearMachineCache();
    final first = (await store().read(1))!;
    expect(first.corrected, isTrue);
    expect(first.lines.single.text, '校对结果');
    expect(await store().read(2), isNull);
    expect((await store('book2').read(1))!.lines.single.text, '识别');
    await store().save(1, [], corrected: true);
    expect((await store().read(1))!.lines, isEmpty);
  });

  test(
      'machine corruption can be regenerated, invalid edits never silently disappear',
      () async {
    await store().save(1, machine);
    await store().save(2, corrected, corrected: true);
    await for (final entity in root.list(recursive: true)) {
      if (entity is File) await entity.writeAsString('{');
    }
    expect(await store().read(1), isNull);
    await expectLater(store().read(2), throwsFormatException);
  });

  test('checkpoints survive reopening and clear independently by book',
      () async {
    const job = {'pages': '2–4', 'remote': true, 'failed': '2', 'total': 4};
    await store().saveJob(job);
    await store().clearMachineCache();
    expect(await store().readJob(), job);
    expect(await store('other').readJob(), isNull);
    await store().saveJob(null);
    expect(await store().readJob(), isNull);
  });

  test('a broken checkpoint does not hide edits or restart an upload',
      () async {
    await store().save(1, corrected, corrected: true);
    await store().saveJob({'pages': '1', 'remote': true});
    final file = await root
        .list(recursive: true)
        .firstWhere((e) => e.path.endsWith('job.json'));
    await (file as File).writeAsString('{');
    expect(await store().readJob(), isNull);
    expect((await store().read(1))!.corrected, isTrue);
  });

  test('concurrent readers create a private shared OCR directory', () async {
    await Future.wait(
        [store('left').save(1, machine), store('right').save(1, machine)]);
    expect(await store('left').read(1), isNotNull);
    expect(await store('right').read(1), isNotNull);
    final directory = await root.list().single;
    if (Platform.isLinux || Platform.isMacOS) {
      expect((await directory.stat()).mode & 0x3f, 0);
    }
  });

  test(
      'configuration has a separate local file and never falls back to public OCR on corruption',
      () async {
    expect(await OcrStore.readConfig(supportDirectory: support),
        (url: 'https://mineru.net', token: '', engine: OcrEngine.local));
    await OcrStore.saveConfig(
        url: 'https://ocr.example',
        token: 'private-key',
        engine: OcrEngine.mineru,
        supportDirectory: support);
    await store().saveJob({'pages': '1'});
    await store().save(1, machine);
    expect(await OcrStore.readConfig(supportDirectory: support), (
      url: 'https://ocr.example',
      token: 'private-key',
      engine: OcrEngine.mineru
    ));
    await for (final entity in root.list(recursive: true)) {
      if (entity is! File) continue;
      if (entity.path.endsWith('settings.json')) {
        await entity.writeAsString('{');
      } else {
        expect(await entity.readAsString(), isNot(contains('private-key')));
      }
    }
    expect(await OcrStore.readConfig(supportDirectory: support),
        (url: '', token: '', engine: OcrEngine.local));
  });
  test(
      'book summaries count only cache entries and delete only the selected book',
      () async {
    final old = store('old');
    await old.save(1, machine);
    await old.save(2, machine);
    await old.save(1, corrected, corrected: true);
    await old.saveJob({'pages': '2'});
    final newer =
        OcrStore('new', bookTitle: 'Another book', supportDirectory: support);
    await newer.save(3, machine);
    await store('corrected-only').save(1, corrected, corrected: true);
    Future<List<OcrCacheEntry>> list() => OcrStore.caches(
        supportDirectory: support, titlesByHash: {'old': 'First book'});
    final entries = await list();
    expect(entries.map((e) => e.title), ['First book', 'Another book']);
    expect(entries.map((e) => e.pages), [2, 1]);
    expect(entries.first.bytes, entries.last.bytes * 2);
    await entries.first.clear();
    expect((await list()).single.title, 'Another book');
    expect((await old.read(1))!.lines.single.text, '校对结果');
    expect(await old.read(2), isNull);
    expect(await old.readJob(), {'pages': '2'});
    expect((await newer.read(3))!.lines.single.text, '识别');
  });

  test('legacy credentials are preserved without enabling remote OCR',
      () async {
    await OcrStore.readConfig(supportDirectory: support);
    final file = File('${root.path}/pdf_ocr/settings.json');
    await file.writeAsString('{"url":"https://custom.test","token":"key"}');
    expect(await OcrStore.readConfig(supportDirectory: support),
        (url: 'https://custom.test', token: 'key', engine: OcrEngine.local));
  });
}
