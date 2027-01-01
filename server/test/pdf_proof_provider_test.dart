import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/pdf_ocr_engines.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer fakeModel;
  late HttpServer api;
  late String response;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader_pdf_proof_');
    app = AnxCloudApp(dataDir: dir.path);
    api = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    fakeModel = await HttpServer.bind('127.0.0.1', 0);
    fakeModel.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': response}
          }
        ]
      }));
      await request.response.close();
    });
    final device = await app.auth
        .issueDeviceToken(deviceName: 'proof-test', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    final configured = await http.put(
        Uri.parse('http://127.0.0.1:${api.port}/api/services/config'),
        headers: headers,
        body: jsonEncode({
          'ai': {
            'providers': [
              {
                'id': 'synthetic',
                'model': 'local-fixture',
                'baseUrl': 'http://127.0.0.1:${fakeModel.port}/v1',
                'apiKey': 'synthetic-token'
              }
            ],
            'routes': {
              'ocr': {'id': 'synthetic', 'model': 'local-fixture'}
            }
          }
        }));
    expect(configured.statusCode, 200, reason: configured.body);
  });

  tearDown(() async {
    await fakeModel.close(force: true);
    await api.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });

  test('preserves long lines and every detected line of a dense page',
      () async {
    final engine = PdfOcrEngine.read(app.servicesConfig, 'vision')!;
    final png = Uint8List.fromList([1]);
    final longLine = 'x' * 8193;
    response = jsonEncode({'text': longLine});
    expect((await engine.recognize(png, proofread: longLine)).single.text,
        longLine);
    response = jsonEncode([
      for (var i = 0; i < 2003; i++)
        {
          'text': '$i' + 'x' * 250,
          'box': [0, 0, 999, 999]
        }
    ]);
    final rows = await engine.recognize(png);
    expect(rows.length, 2003);
    expect(rows.last.text, startsWith('2002'));
  });

  test('returns only exact, ordered, confidently located line changes',
      () async {
    final engine = PdfOcrEngine.read(app.servicesConfig, 'vision')!;
    response = jsonEncode({
      'lineCount': 3,
      'suspectedOmissionOrMisalignment': false,
      'changes': [
        {'line': 2, 'before': '第二行', 'after': '第2行'},
        {'line': 3, 'before': '末行。', 'after': '末行！'}
      ]
    });
    expect(
        await engine
            .proofPage(Uint8List.fromList([1, 2, 3]), ['第一行', '第二行', '末行。']),
        [
          {'line': 1, 'before': '第二行', 'after': '第2行'},
          {'line': 2, 'before': '末行。', 'after': '末行！'}
        ]);
  });

  test('empty differences are distinct from uncertain page layout', () async {
    final engine = PdfOcrEngine.read(app.servicesConfig, 'vision')!;
    response = jsonEncode({
      'lineCount': 2,
      'suspectedOmissionOrMisalignment': false,
      'changes': []
    });
    expect(
        await engine.proofPage(Uint8List.fromList([1]), ['甲', '乙']), isEmpty);
    response = jsonEncode({
      'lineCount': 2,
      'suspectedOmissionOrMisalignment': true,
      'changes': []
    });
    await expectLater(engine.proofPage(Uint8List.fromList([1]), ['甲', '乙']),
        throwsFormatException);
  });

  test('rejects count mismatch, wrong originals, duplicate and unordered rows',
      () async {
    final engine = PdfOcrEngine.read(app.servicesConfig, 'vision')!;
    final lines = ['甲', '乙', '丙'];
    final valid = {
      'lineCount': 3,
      'suspectedOmissionOrMisalignment': false,
      'changes': <Object>[]
    };
    for (final bad in [
      {...valid, 'lineCount': 2},
      {...valid, 'lineCount': 3.0},
      {
        ...valid,
        'changes': [
          {'line': 2, 'before': '不匹配', 'after': '乙'}
        ]
      },
      {
        ...valid,
        'changes': [
          {'line': 2, 'before': '乙', 'after': '改乙'},
          {'line': 2, 'before': '乙', 'after': '再改乙'}
        ]
      },
      {
        ...valid,
        'changes': [
          {'line': 3, 'before': '丙', 'after': '改丙'},
          {'line': 1, 'before': '甲', 'after': '改甲'}
        ]
      },
    ]) {
      response = jsonEncode(bad);
      await expectLater(engine.proofPage(Uint8List.fromList([1]), lines),
          throwsFormatException);
    }
  });
}
