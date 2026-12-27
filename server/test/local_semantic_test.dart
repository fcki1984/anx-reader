import 'dart:async';
import 'dart:io';
import 'package:anx_cloud_server/search/local_semantic.dart';
import 'package:test/test.dart';

void main() {
  test('stopped or failed encoder does not poison the next book', () async {
    final path = await Directory.systemTemp.createTemp('anx_worker_');
    final script = File('${path.path}/fixture.py');
    final encoder =
        LocalSemantic(model: 'bge', directory: path.path, script: script.path);
    addTearDown(() async {
      encoder.dispose();
      await path.delete(recursive: true);
    });
    await script.writeAsString("""
import sys, json, time, os
for line in sys.stdin:
    term = json.loads(line)["query"]
    if term == "die":
        sys.exit(1)
    if term == "wait":
        open(os.path.join(sys.argv[-1], "ready"), 'w').close()
        time.sleep(20)
    print("[0]")
""");
    final stop = Completer<void>();
    final waiting =
        encoder.query('lib', 'book1', ['A'], 'wait', abort: stop.future);
    final queued = encoder.query('lib', 'book2', ['B'], 'find');
    final ready = File('${path.path}/ready');
    for (var i = 0; i < 200 && !ready.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    expect(ready.existsSync(), isTrue);
    stop.complete();
    await expectLater(waiting, throwsStateError);
    expect(await queued.timeout(const Duration(seconds: 4)), [0]);
    await expectLater(
        encoder.query('lib', 'book2', ['B'], 'die'), throwsStateError);
    expect(await encoder.query('lib', 'book3', ['C'], 'find'), [0]);
  },
      skip: LocalSemantic.configured() == null
          ? 'Requires optional Python worker'
          : false);
}
