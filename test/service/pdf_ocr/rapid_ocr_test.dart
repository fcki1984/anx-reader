import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

void main() {
  late Directory root;
  setUp(() async =>
      root = await Directory.systemTemp.createTemp('rapidocr-test'));
  tearDown(() async => root.delete(recursive: true));

  test('only explicit installation downloads, failed installs leave no model',
      () async {
    var requests = 0;
    final engine = RapidOcr(
        supportDirectory: () async => root,
        client: () => MockClient((req) async {
              expect(req.method, 'GET');
              expect(req.url.host, 'files.pythonhosted.org');
              expect(req.bodyBytes, isEmpty);
              requests++;
              return http.Response.bytes([1, 2, 3], 200);
            }));
    addTearDown(engine.dispose);
    expect(await engine.isInstalled(), isFalse);
    await expectLater(engine.recognize(Uint8List(0)), throwsStateError);
    expect(requests, 0);
    await expectLater(engine.install(), throwsFormatException);
    expect(requests, 1);
    expect(await engine.isInstalled(), isFalse);
    expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('a complete package with the wrong SHA-256 is never extracted',
      () async {
    final engine = RapidOcr(
        supportDirectory: () async => root,
        client: () => MockClient(
            (req) async => http.Response.bytes(Uint8List(14915192), 200)));
    addTearDown(engine.dispose);
    await expectLater(engine.install(), throwsFormatException);
    expect(await engine.isInstalled(), isFalse);
    expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('model update checks are offline and deletion is scoped to RapidOCR',
      () async {
    final engine = RapidOcr(
      supportDirectory: () async => root,
      client: () => fail('unexpected network request'),
    );
    addTearDown(engine.dispose);
    expect(await engine.checkForUpdate(), RapidModelStatus.missing);
    final dir = Directory('${root.path}/local_models');
    final old =
        await Directory('${dir.path}/rapidocr-1.0.0').create(recursive: true);
    final unrelated = await Directory('${dir.path}/embedding').create();
    expect(await engine.checkForUpdate(), RapidModelStatus.updateAvailable);
    await engine.deleteModels();
    expect(await old.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
    expect(await engine.checkForUpdate(), RapidModelStatus.missing);
  });

  // ANX_TEST_RAPIDOCR points at the rapidocr_onnxruntime 1.4.4 wheel.
  // On Linux add the onnxruntime_v2 linux folder to LD_LIBRARY_PATH.
  final wheel = Platform.environment['ANX_TEST_RAPIDOCR'];
  test('pinned real models detect and locate bilingual text offline', () async {
    var requests = 0;
    final engine = RapidOcr(
        supportDirectory: () async => root,
        client: () => MockClient((req) async {
              requests++;
              return http.Response.bytes(await File(wheel!).readAsBytes(), 200);
            }));
    addTearDown(engine.dispose);
    final progress = <double>[];
    await Future.wait(
        [engine.install(onProgress: progress.add), engine.install()]);
    expect(progress.last, 1);
    expect(requests, 1);
    expect(await engine.isInstalled(), isTrue);
    expect(await engine.checkForUpdate(), RapidModelStatus.current);
    await engine.install();
    final page =
        await File('test/service/pdf_ocr/rapid_page.png').readAsBytes();
    final blank =
        img.encodePng(img.Image(width: 320, height: 320, numChannels: 4));
    final result =
        await Future.wait([engine.recognize(page), engine.recognize(blank)]);
    final lines = result.first;
    expect(result.last, isEmpty);
    expect(lines.map((line) => line.text), ['本地识别测试', 'Hello Reader 2026']);
    for (final line in lines) {
      expect(line.charBoxes, hasLength(line.text.runes.length));
      var left = 0.0;
      for (final box in line.charBoxes) {
        expect(box.left, greaterThanOrEqualTo(left));
        expect(box.width, greaterThan(0));
        expect(box.right, lessThanOrEqualTo(1));
        expect(box.top, greaterThanOrEqualTo(0));
        expect(box.bottom, lessThanOrEqualTo(1));
        left = box.right;
      }
    }
    for (int i = 0; i < 6; i++) {
      final center = lines.first.charBoxes[i].center;
      expect(center.dx * 960, closeTo(99 + 54 * i, 10));
      expect(center.dy * 640, closeTo(120, 12));
    }
    expect(lines.last.box.center.dy * 640, closeTo(305, 12));
    // A book-sized grayscale scan exercises downsampling and original-page
    // coordinates, including the lowest line.
    final scan = img.Image(width: 1344, height: 1920, numChannels: 1)
      ..clear(img.ColorUint8.rgb(255, 255, 255));
    final chinese = img.copyResize(
        img.copyCrop(img.decodePng(page)!, x: 0, y: 75, width: 440, height: 82),
        width: 288,
        interpolation: img.Interpolation.linear);
    for (int i = 0; i < 30; i++) {
      img.compositeImage(scan, chinese, dstX: 100, dstY: 72 + 60 * i);
    }
    final dense = await engine.recognize(img.encodePng(scan));
    expect(dense, hasLength(30));
    expect(dense.map((line) => line.text), everyElement('本地识别测试'));
    expect(dense.last.box.center.dy * 1920, closeTo(1840, 10));
    await expectLater(engine.recognize(Uint8List(0)), throwsStateError);
    expect(await engine.recognize(blank), isEmpty);
    // A changed file with the same length must fail verification.
    final model = root.listSync(recursive: true).whereType<File>().first;
    final bytes = await model.readAsBytes();
    bytes[100] ^= 1;
    await model.writeAsBytes(bytes);
    expect(await engine.isInstalled(), isFalse);
    expect(await engine.checkForUpdate(), RapidModelStatus.updateAvailable);
    expect(requests, 1);
    await engine.install();
    expect(await engine.isInstalled(), isTrue);
    await engine.dispose();
    await expectLater(engine.recognize(page), throwsStateError);
    expect(requests, 2);
  }, skip: wheel == null);
}
