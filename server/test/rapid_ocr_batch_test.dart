import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/storage/rapid_ocr.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late RapidOcr rapid;
  late File log;
  Uint8List page(String command) => utf8.encode('$command\n');
  Future<String> read(String revision, {int threads = 1}) async => (await rapid
          .recognize(page('ok'), threads: threads, batchRevision: revision))
      .single
      .text;
  List<String> starts() => log.readAsLinesSync();

  bool alive(String line) =>
      Process.runSync('kill', ['-0', line.split(' ').last]).exitCode == 0;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rapid-batch-');
    log = File('${dir.path}/starts');
    final script = File('${dir.path}/worker.py');
    await script.writeAsString(r'''
import sys, json, os, time
with open(os.path.join(os.path.dirname(__file__), 'starts'), 'a') as log:
    print(sys.argv[-2], sys.argv[-1], os.getpid(), file=log)
for i, command in enumerate(sys.stdin, 1):
    command = command.strip()
    if command == 'exit': sys.exit(1)
    if command == 'timeout': time.sleep(20)
    if command == 'oversized': print('x' * (4 << 20), end='', flush=True)
    if command == 'malformed': print('{', flush=True)
    if command == 'duplicate': i -= 1
    lines = [{'text': str(i), 'box': [0., 0., 1., 1.], 'charBoxes': []}]
    if command == 'dense': lines = [dict(lines[0], text=str(n)) for n in range(1201)]
    if command in ('frames', 'truncated', 'offset', 'count'):
        n = 0
        for j in range(8):
            rows = [dict(lines[0], text=str(n+k) + 'x'*9000) for k in range(64)]
            print(json.dumps(dict(page=i, offset=n, lines=rows)))
            n += len(rows)
        if command == 'truncated': sys.exit(0)
        print(json.dumps(dict(page=i, offset=n + (command == 'offset'),
                              lines=[], total=n + (command == 'count'))), flush=True)
        continue
    if command == 'bad-box': lines[0]['box'][0] = -1.
    print(json.dumps([i, lines] if sys.argv[-1] == 'batch' else lines), flush=True)
''');
    rapid = RapidOcr(dir.path,
        script: script.path, pageTimeout: const Duration(seconds: 1));
  });
  tearDown(() async {
    await rapid.close();
    for (final line in starts()) {
      expect(alive(line), isFalse);
    }
    await dir.delete(recursive: true);
  });
  group('serialized local OCR', () {
    test('only a whole verified page can exceed the old 4 MiB pipe limit',
        () async {
      for (final revision in [null, 'large']) {
        final rows =
            await rapid.recognize(page('frames'), batchRevision: revision);
        expect(rows.length, 512);
        expect(rows.last.text, startsWith('511x'));
      }
      await rapid.pageDone('large', 'small');
      expect(await read('small'), '2');
    });

    test('all regions survive a dense single page and batch page', () async {
      for (final revision in [null, 'dense']) {
        final rows =
            await rapid.recognize(page('dense'), batchRevision: revision);
        expect(rows.length, 1201);
        expect(rows.last.text, '1200');
      }
    });

    test('same job reuses the process across pages and skips, then releases',
        () async {
      expect(await read('a'), '1');
      await rapid.pageDone('a', 'b');
      await rapid.pageDone('b', 'c'); // protected page
      expect(await read('c'), '2');
      await rapid.pageDone('c', null);
      expect(await read('c'), '1');
      await rapid.pageDone('c', 'd');
      await rapid.release(revision: 'unrelated');
      expect(await read('d'), '2');
      await rapid.pageDone('d', 'e');
      await rapid.release(revision: 'e'); // discard
      expect(await read('e'), '1');
      expect(starts(), hasLength(3));
    });

    test('changed threads, changed jobs and one-shot reads restart', () async {
      expect(await read('a'), '1');
      await rapid.pageDone('a', 'b');
      expect(await read('b', threads: 2), '1');
      await rapid.pageDone('b', 'c');
      expect(await read('c', threads: 4), '1');
      await rapid.pageDone('c', 'd');
      expect(await read('other', threads: 4), '1');
      await rapid.pageDone('other', 'next');
      await rapid.recognize(page('ok'));
      expect(starts().map((line) => line.split(' ').take(2).join(' ')),
          ['1 batch', '2 batch', '4 batch', '4 batch', '1 read']);
    });

    test('pausing or leaving releases the worker and resuming starts cleanly',
        () async {
      await read('a');
      await rapid.pageDone('a', 'b');
      await Future<void>.delayed(const Duration(milliseconds: 3300));
      expect(alive(starts().single), isFalse);
      expect(await read('b'), '1');
    });

    test(
        'a stalled reader cannot block timeout and cleanup during a large write',
        () async {
      final image = Uint8List(4 << 20)..setAll(0, page('timeout'));
      await expectLater(rapid.recognize(image, batchRevision: 'a'),
          throwsA(isA<TimeoutException>()));
      expect(alive(starts().single), isFalse);
      expect(await read('a'), '1');
    });

    for (final command in [
      'exit',
      'timeout',
      'oversized',
      'truncated',
      'offset',
      'count',
      'malformed',
      'duplicate',
      'bad-box'
    ]) {
      test('$command fails only the current page and reaps the worker',
          () async {
        expect(await read('a'), '1');
        await rapid.pageDone('a', 'b');
        await expectLater(
            rapid.recognize(page(command), batchRevision: 'b'),
            command == 'timeout'
                ? throwsA(isA<TimeoutException>())
                : throwsFormatException);
        expect(await read('b'), '1');
        expect(starts(), hasLength(2));
      });
    }
  },
      skip: Platform.isWindows
          ? 'Requires python3 and POSIX process signals'
          : false);
}
