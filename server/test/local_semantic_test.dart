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
import sys, json, time, os, struct, base64
for line in sys.stdin:
    request = json.loads(line)
    assert request["progress"]
    term = request["encode"][0]
    for _ in range(100 if term == "large" else 1):
        print("progress", flush=True)
    if term == "die":
        sys.exit(1)
    if term == "wait":
        open(os.path.join(sys.argv[-1], "ready"), 'w').close()
        time.sleep(20)
    print(json.dumps([base64.b64encode(struct.pack("<f", 1) + bytes(2044)).decode("ascii")]))
""");
    final stop = Completer<void>();
    final waiting = encoder.encode(['wait'], abort: stop.future);
    final queued = encoder.encode(['find']);
    final ready = File('${path.path}/ready');
    for (var i = 0; i < 200 && !ready.existsSync(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    expect(ready.existsSync(), isTrue);
    stop.complete();
    await expectLater(waiting, throwsStateError);
    expect(
        (await queued.timeout(const Duration(seconds: 4))).single.length, 2048);
    expect((await encoder.encode(['large'])).single.length, 2048);
    await expectLater(encoder.encode(['die']), throwsStateError);
    expect((await encoder.encode(['find'])).single.length, 2048);
  }, skip: Platform.isWindows ? 'Requires python3' : false);
}
