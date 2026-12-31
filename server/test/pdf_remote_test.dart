import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/rapid_ocr.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  late String key, id;
  Uri url(String subpath) =>
      Uri.parse('http://127.0.0.1:${server.port}/api/$subpath');
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader_pdf_remote_');
    app = AnxCloudApp(dataDir: dir.path);
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-pdf', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
    final raw = pdfFixture();
    final digest = md5.convert(raw).toString();
    id = sha256.convert(utf8.encode(digest)).toString();
    key = Uri.encodeComponent('md5:$digest');
    expect(
        (await http.post(url('books/import'),
                headers: {...headers, 'x-filename': 'reader.pdf'}, body: raw))
            .statusCode,
        201);
  });
  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  test('concurrent OCR edits, deletion, stale resolution and final merge',
      () async {
    String data(String text) => jsonEncode({
          'lines': [
            {
              'text': text,
              'box': [0.0, 0.0, 1.0, 1.0]
            }
          ]
        });
    Future<void> put(String node, String? text) async {
      await app.db.writeTxn(() {
        final version = ThoughtVersions.initial(
            app.db.nextServerHlc(nodeId: node),
            text == null ? null : data(text));
        return app.db.putReadingDataRecordsInTxn(
            kind: 'corrections',
            incomingRecords: {'$id/1': version.toJson()},
            sourceDevice: node);
      });
    }

    Future<Map> list() async => jsonDecode(
            (await http.get(url('pdf/$key/corrections'), headers: headers))
                .body)['items']
        .single;
    Future<http.Response> resolve(String version, {String? sha}) =>
        http.post(url('pdf/$key/resolve/1'),
            headers: headers,
            body: jsonEncode({
              'revision': version,
              'data': jsonDecode(data('整合')),
              if (sha != null) 'sha': sha
            }));
    await put('A', '第一条');
    await put('B', '第二条');
    final initial = await list();
    expect(initial['hasConflict'], isTrue);
    expect(initial['versions'], hasLength(2));
    await put('C', null);
    expect((await resolve(initial['revision'])).statusCode, 409);
    final latest = await list();
    expect(latest['versions'], contains(null));
    expect((await resolve(latest['revision'], sha: 'other')).statusCode, 409);
    expect((await resolve(latest['revision'])).statusCode, 200);
    final result = await list();
    expect(result['hasConflict'], isFalse);
    expect(result['data']['lines'].single['text'], '整合');
    expect((await resolve(latest['revision'])).statusCode, 409);
  });
  bool render = false;
  try {
    render = Process.runSync('pdftoppm', ['-v']).exitCode == 0;
  } on ProcessException {/* tested in the Poppler environment */}
  test(
      'stale edition, unconfirmed model operations and invalid extraction stay local',
      () async {
    final status = await http.get(url('pdf/rapid'), headers: headers);
    expect(jsonDecode(status.body)['installed'], isFalse);
    for (final body in [
      {'engine': 'rapid', 'sha': 'stale'},
      {'engine': 'rapid', 'scope': RapidOcr.description['scope']},
    ]) {
      expect(
          (await http.post(url('pdf/$key/ocr/3'),
                  headers: headers, body: jsonEncode(body)))
              .statusCode,
          409);
    }
    expect(
        (await http.post(url('pdf/$key/ocr/3'),
                headers: headers,
                body: jsonEncode({
                  'extract': 'text',
                  'area': [0, 0, 1, 1]
                })))
            .statusCode,
        400);
    expect(
        (await http.post(url('pdf/rapid'), headers: headers, body: '{}'))
            .statusCode,
        400);
    expect(
        (await http.delete(url('pdf/rapid'), headers: headers, body: '{}'))
            .statusCode,
        400);
  });
  final wheel = Platform.environment['ANX_TEST_RAPIDOCR'];
  test(
      'pinned RapidOCR installation, real local inference, crop, damage and removal',
      () async {
    final rapid = RapidOcr(dir.path);
    final bytes = await File(wheel!).readAsBytes();
    final client = MockClient((req) async {
      expect(req.method, 'GET');
      expect(req.url.host, 'files.pythonhosted.org');
      expect(req.bodyBytes, isEmpty);
      expect(req.headers['authorization'], isNull);
      return http.Response.bytes(bytes, 200);
    });
    addTearDown(client.close);
    bytes[0] ^= 1;
    await expectLater(rapid.install(client: client), throwsFormatException);
    expect((await rapid.status())['installed'], isFalse);
    bytes[0] ^= 1;
    await rapid.install(client: client);
    final status =
        jsonDecode((await http.get(url('pdf/rapid'), headers: headers)).body);
    expect(status['valid'], isTrue);
    expect(status['available'], isTrue);
    final engine =
        jsonDecode((await http.get(url('pdf/engines'), headers: headers)).body)[
                'engines']
            .single;
    expect(engine['name'], 'rapid');
    Future<http.Response> recognize([List<num>? area]) =>
        http.post(url('pdf/$key/ocr/3'),
            headers: headers,
            body: jsonEncode({
              'engine': 'rapid',
              'scope': engine['scope'],
              'sha': sha256.convert(pdfFixture()).toString(),
              if (area != null) 'area': area,
            }));
    final result = await recognize();
    expect(result.statusCode, 200, reason: result.body);
    final lines = jsonDecode(result.body)['lines'] as List;
    expect(lines.first['text'], contains('READ'));
    expect(lines.first['charBoxes'].length, lines.first['text'].length);
    expect(lines.last['text'], contains('LOCAL'));
    final crop = await recognize([0, 0, 1, .28]);
    expect(jsonDecode(crop.body)['lines'].single['text'], contains('READ'));
    expect(crop.body, isNot(contains('LOCAL')));
    // A three-page job with a new correction arriving between requests.
    // The skipped page must neither reach the model nor break the sequence.
    await app.servicesConfig.updateConfig(incoming: {
      'rapidOcr': {'threads': 2}
    }, sourceDevice: 'settings');
    final sha = sha256.convert(pdfFixture()).toString();
    final planned = await http.put(url('pdf/$key/recognition?sha=$sha'),
        headers: headers,
        body: jsonEncode({
          'revision': '',
          'job': {
            'engine': 'rapid',
            'scope': engine['scope'],
            'total': 3,
            'pages': [1, 2, 3],
            'batch': true,
          },
        }));
    expect(planned.statusCode, 200, reason: planned.body);
    var work = jsonDecode(planned.body) as Map;
    Future<Map> step(int page) async {
      final result = await http.post(url('pdf/$key/ocr/$page'),
          headers: headers,
          body: jsonEncode({
            'engine': 'rapid',
            'scope': engine['scope'],
            'sha': sha,
            'revision': work['revision'],
          }));
      expect(result.statusCode, 200, reason: result.body);
      final receipt = jsonDecode(result.body) as Map;
      work = receipt['work'];
      return receipt;
    }

    expect((await step(1))['lines'], isEmpty);
    await app.db.writeTxn(() {
      final version = ThoughtVersions.initial(
          app.db.nextServerHlc(nodeId: 'editor'),
          jsonEncode({
            'lines': [
              {
                'text': '校正',
                'box': [0.0, 0.0, 1.0, 1.0]
              }
            ]
          }));
      app.db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {'$id/2': version.toJson()},
          sourceDevice: 'editor');
    });
    expect((await step(2))['skipped'], isTrue);
    expect((await step(3))['lines'], lines);
    expect(work['job'], isNull);
    final manifest = jsonDecode(
        (await http.get(url('pdf/$key/corrections?sha=$sha'), headers: headers))
            .body);
    expect((manifest['recognition']['pages'] as List).map((p) => p['page']),
        [1, 3]);
    expect(manifest['recognition']['protectedPages'], [2]);

    final file =
        Directory('${dir.path}/models').listSync().whereType<File>().single;
    await file.writeAsBytes([1, 2, 3]);
    expect(await rapid.verified(), isFalse);
    expect(
        jsonDecode((await http.get(url('pdf/engines'), headers: headers)).body)[
            'engines'],
        isEmpty);
    expect((await recognize()).statusCode, 409);
    final deleted = await http.delete(url('pdf/rapid'),
        headers: headers, body: jsonEncode({'confirm': true}));
    expect(deleted.statusCode, 200);
    expect(await file.exists(), isFalse);
    expect((await recognize()).statusCode, 409);
  },
      skip: render && wheel != null
          ? false
          : 'Requires pdftoppm, local ONNX runtime and ANX_TEST_RAPIDOCR');
  test(
      'only the confirmed image crop reaches mock OCR, without hidden text or other pages',
      () async {
    final remote = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final endpoint = 'http://127.0.0.1:${remote.port}';
    addTearDown(() => remote.close(force: true));
    final observed = <String>[];
    remote.listen((req) async {
      final bytes =
          await req.fold<List<int>>([], (all, chunk) => all..addAll(chunk));
      observed.add(req.uri.path);
      final reply = req.response;
      reply.headers.contentType = ContentType.json;
      if (req.uri.path == '/file_parse') {
        expect(req.headers.value('authorization'), 'Bearer miner-token');
        final data = latin1.decode(bytes);
        final start = data.indexOf('\x89PNG');
        final end = data.indexOf('IEND', start) + 8;
        final png = img.decodePng(latin1.encode(data.substring(start, end)))!;
        expect(png.width, 720);
        expect(png.height, 480);
        reply.write(jsonEncode([
          {
            'text': '区域',
            'bbox': [0, 0, 1000, 1000]
          }
        ]));
      } else {
        expect(req.headers.value('authorization'), 'Bearer ai-token');
        final body = jsonDecode(utf8.decode(bytes));
        expect(body['model'], 'pdf-reader');
        final content = body['messages'].last['content'] as List;
        expect(content, hasLength(2));
        final encoded = content.last['image_url']['url'] as String;
        final image = img.decodePng(base64Decode(encoded.split(',').last))!;
        expect(image.width, 720);
        expect(image.height, 480);
        expect(utf8.decode(bytes), isNot(contains('LOCAL READER')));
        final prompt = content.first['text'] as String;
        reply.write(jsonEncode({
          'choices': [
            {
              'message': {
                'content': prompt.contains('only the formula')
                    ? 'a^2+b^2=c^2'
                    : prompt.contains('only the visible text')
                        ? '第一行\n第二行'
                        : prompt.contains('错字')
                            ? jsonEncode({'text': '改字'})
                            : jsonEncode([
                                {
                                  'text': '框选',
                                  'box': [0, 0, 1000, 1000]
                                }
                              ])
              }
            }
          ]
        }));
      }
      await reply.close();
    });
    final config = await http.put(url('services/config'),
        headers: headers,
        body: jsonEncode({
          'ai': {
            'activeProviderId': 'unused',
            'providers': [
              {
                'id': 'one',
                'model': 'pdf-reader',
                'baseUrl': '$endpoint/v1',
                'apiKey': 'ai-token'
              }
            ],
            'routes': {
              'ocr': {'id': 'one', 'model': 'pdf-reader'}
            }
          },
          'mineru': {'baseUrl': '$endpoint/file_parse', 'apiKey': 'miner-token'}
        }));
    expect(config.statusCode, 200, reason: config.body);
    expect(config.body, isNot(contains('miner-token')));
    final profile = (await http.get(url('pdf/engines'), headers: headers)).body;
    expect(profile, isNot(contains('ai-token')));
    final engines = jsonDecode(profile)['engines'] as List;
    expect(engines.map((engine) => engine['name']), ['vision', 'mineru']);
    // Neither a removed engine, missing local model nor a missing name may
    // cause a request to the configured external services.
    for (final name in [null, 'local', 'unknown', 'rapid']) {
      final rejected = await http.post(url('pdf/$key/ocr/3'),
          headers: headers,
          body: jsonEncode({
            if (name != null) 'engine': name,
            'scope': name == 'rapid'
                ? RapidOcr.description['scope']
                : engines.first['scope'],
          }));
      expect(rejected.statusCode, name == 'rapid' ? 409 : 400);
    }
    expect(observed, isEmpty);
    for (final engine in engines) {
      Future<http.Response> call(String scope) =>
          http.post(url('pdf/$key/ocr/3'),
              headers: headers,
              body: jsonEncode({
                'engine': engine['name'],
                'scope': scope,
                'area': [0.25, 0, 0.75, 0.25]
              }));
      expect((await call('changed')).statusCode, 409);
      final result = await call(engine['scope']);
      expect(result.statusCode, 200, reason: result.body);
      final body = jsonDecode(result.body);
      expect(body['partial'], isTrue);
      expect(body['lines'].single['box'], [0.25, 0, 0.75, 0.25]);
    }
    final proof = {
      'engine': 'vision',
      'scope': engines.first['scope'],
      'proofread': '错字'
    };
    expect(
        (await http.post(url('pdf/$key/ocr/3'),
                headers: headers, body: jsonEncode(proof)))
            .statusCode,
        400);
    final fixed = await http.post(url('pdf/$key/ocr/3'),
        headers: headers,
        body: jsonEncode({
          ...proof,
          'area': [0.25, 0, 0.75, 0.25]
        }));
    expect(fixed.statusCode, 200, reason: fixed.body);
    expect(jsonDecode(fixed.body)['lines'].single['text'], '改字');
    expect(observed,
        ['/v1/chat/completions', '/file_parse', '/v1/chat/completions']);
    Future<http.Response> quick(Map args) => http.post(url('pdf/$key/ocr/3'),
        headers: headers,
        body: jsonEncode({
          'engine': 'vision',
          'scope': engines.first['scope'],
          'area': [0.25, 0, .75, .25],
          ...args,
        }));
    for (final bad in [
      {'extract': 'formula', 'area': null},
      {
        'area': [0, 0, 2, 2]
      },
      {'extract': 'formula', 'proofread': '错字'},
      {'extract': 'other'},
    ]) {
      expect((await quick(bad)).statusCode, 400);
    }
    expect(
        (await quick({'extract': 'text', 'sha': 'changed'})).statusCode, 409);
    expect(observed, hasLength(3));
    expect(jsonDecode((await quick({'extract': 'formula'})).body),
        {'text': 'a^2+b^2=c^2'});
    expect(jsonDecode((await quick({'extract': 'text'})).body),
        {'text': '第一行\n第二行'});
    expect(observed, hasLength(5));
    expect(
        jsonDecode(
            (await http.get(url('pdf/$key/corrections'), headers: headers))
                .body)['items'],
        isEmpty);
  }, skip: render ? false : 'Requires pdftoppm');
}
