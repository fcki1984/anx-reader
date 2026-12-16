import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui';

import 'package:anx_reader/service/pdf_ocr/mineru.dart';
import 'package:anx_reader/service/pdf_ocr/mineru_result.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;

final _png = Uint8List.fromList([0x89, 80, 78, 71, 0, 0]);
const _layout = {
  'pdf_info': [
    {
      'page_size': [600, 800],
      'para_blocks': [
        {
          'type': 'text',
          'lines': [
            {
              'bbox': [60, 200, 540, 240],
              'spans': [
                {'type': 'text', 'content': '地球'},
                {'type': 'text', 'content': '自转'},
              ]
            },
            {
              'bbox': [-5, 720, 721, 820],
              'spans': [
                {'type': 'text', 'content': 'Next'},
              ]
            }
          ]
        },
        {
          'type': 'image',
          'blocks': [
            {
              'type': 'image_caption',
              'lines': [
                {
                  'bbox': [0, 400, 60, 480],
                  'spans': [
                    {'type': 'text', 'content': '图一'}
                  ]
                }
              ]
            }
          ]
        }
      ]
    }
  ]
};

Uint8List _zip(Map<String, Object> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(
        ArchiveFile.bytes(entry.key, utf8.encode(jsonEncode(entry.value))));
  }
  return ZipEncoder().encodeBytes(archive);
}

http.Response _json(Object body, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), status);

void main() {
  test(
      'connection test recognizes the same generated PNG for any key and rejects unrelated text',
      () async {
    final images = <Uint8List>[];
    for (final sample in ['OCR 12345', 'unrelated']) {
      final ocr = MineruOcr(
        url: 'https://test.invalid/file_parse',
        token: 'access-${images.length}',
        clientFactory: () => MockClient((req) async {
          final data = latin1.decode(req.bodyBytes);
          expect(data, isNot(contains('access-')));
          final start = data.indexOf('\x89PNG');
          final end = data.indexOf('IEND', start) + 8;
          final image = req.bodyBytes.sublist(start, end);
          expect(img.decodePng(image)?.width, 420);
          images.add(image);
          return _json([
            {'text': sample}
          ]);
        }),
      );
      addTearDown(ocr.dispose);
      expect(await ocr.testConnection(), sample.startsWith('OCR'));
    }
    expect(images.first, images.last);
  });

  test('V4 authenticates only control requests and uploads one anonymous PNG',
      () async {
    final requests = <http.Request>[];
    final ocr = MineruOcr(
      token: 'private-key',
      pollInterval: Duration.zero,
      clientFactory: () => MockClient((req) async {
        requests.add(req);
        switch (requests.length) {
          case 1:
            return _json({
              'code': 0,
              'data': {
                'batch_id': 'job-55',
                'file_urls': ['https://objects.example/p?signature=s']
              }
            });
          case 2:
            return http.Response('', 204);
          case 3:
          case 4:
            return _json({
              'code': 0,
              'data': {
                'extract_result': [
                  if (requests.length == 3)
                    {'state': 'running'}
                  else
                    {
                      'state': 'done',
                      'full_zip_url': 'https://cdn.example/r.zip'
                    }
                ]
              }
            });
          default:
            return http.Response.bytes(
                _zip({
                  'page_content_list.json': [],
                  'sub/layout.json': _layout,
                  'images/junk.bin': 'no need to extract',
                }),
                200);
        }
      }),
    );
    addTearDown(ocr.dispose);
    final lines = await ocr.recognize(_png);
    expect(lines.map((line) => line.text), ['地球自转', 'Next', '图一']);
    expect(lines.first.box, const Rect.fromLTRB(.1, .25, .9, .3));
    expect(lines[1].box, const Rect.fromLTRB(0, .9, 1, 1));
    expect(requests.map((r) => '${r.method} ${r.url}'), [
      'POST https://mineru.net/api/v4/file-urls/batch',
      'PUT https://objects.example/p?signature=s',
      'GET https://mineru.net/api/v4/extract-results/batch/job-55',
      'GET https://mineru.net/api/v4/extract-results/batch/job-55',
      'GET https://cdn.example/r.zip',
    ]);
    expect(jsonDecode(requests.first.body)['files'], [
      {'name': 'page.png', 'is_ocr': true},
    ]);
    expect(requests[1].bodyBytes, _png);
    expect(requests[1].headers['content-type'], isNull);
    for (final request in requests) {
      expect(request.followRedirects, isFalse);
      expect(request.headers['authorization'],
          request.url.host == 'mineru.net' ? 'Bearer private-key' : null);
    }
  });

  test('legacy file_parse posts OCR multipart and reads nested middle_json',
      () async {
    late http.Request sent;
    final ocr = MineruOcr(
        url: 'http://127.0.0.1:8000/file_parse/',
        token: '',
        clientFactory: () => MockClient((req) async {
              sent = req;
              return _json({
                'results': {
                  'page': {'middle_json': jsonEncode(_layout)}
                }
              });
            }));
    addTearDown(ocr.dispose);
    final lines = await ocr.recognize(_png);
    expect(lines.length, 3);
    expect(sent.headers['authorization'], isNull);
    expect(sent.headers['content-type'], startsWith('multipart/form-data'));
    expect(latin1.decode(sent.bodyBytes),
        contains('name="files"; filename="page.png"'));
    expect(latin1.decode(sent.bodyBytes),
        contains('name="return_middle_json"\r\n\r\ntrue'));
  });

  for (final tasks in [true, false]) {
    test(
        'V1 ${tasks ? "tasks" : "file_parse"} polls and decodes normalized DocVortex blocks',
        () async {
      final requests = <http.Request>[];
      final path = tasks ? 'tasks' : 'file_parse';
      final ocr = MineruOcr(
          url: 'https://ocr.example/proxy/v1/$path',
          token: 'key',
          pollInterval: Duration.zero,
          clientFactory: () => MockClient((req) async {
                requests.add(req);
                if (req.method == 'POST') {
                  return _json(
                      tasks
                          ? {
                              'task_id': 't1',
                              'files': [
                                {
                                  'file_id': 'p1',
                                  'status': 'waiting-file',
                                  'upload': {'url': 'https://storage.example/u'}
                                }
                              ]
                            }
                          : {'request_id': 't1', 'status': 'running'},
                      202);
                }
                if (req.method == 'PUT') return http.Response('', 200);
                if (req.url.path.endsWith('/t1')) {
                  return _json(tasks
                      ? {
                          'files': [
                            {
                              'file_id': 'p1',
                              'status': 'completed',
                              'result_url': 'https://ocr.example/result'
                            }
                          ]
                        }
                      : {'status': 'completed'});
                }
                return http.Response.bytes(
                    _zip({
                      'structured_content.json': {
                        'pages': [
                          {
                            'page_idx': 0,
                            'blocks': [
                              {
                                'type': 'text',
                                'content': 'Hello',
                                'bbox': [0.1, 0.2, 0.3, 0.4]
                              }
                            ]
                          }
                        ]
                      }
                    }),
                    200);
              }));
      addTearDown(ocr.dispose);
      final lines = await ocr.recognize(_png);
      expect(lines.single.text, 'Hello');
      expect(lines.single.box, const Rect.fromLTRB(.1, .2, .3, .4));
      expect(requests.last.headers['authorization'], 'Bearer key');
      if (tasks) {
        expect(requests[1].headers['authorization'], isNull);
        expect(requests[1].bodyBytes, _png);
      }
    });
  }

  test(
      'endpoint validation excludes credentials, plaintext and header injection',
      () {
    for (final url in [
      'http://example.org',
      'https://user:pass@example.org',
      'https://example.org?token=s',
      'file:///path',
      'https://example.org/#x'
    ]) {
      expect(MineruOcr.validConfig(url: url, token: 'token'), isFalse);
    }
    expect(
        MineruOcr.validConfig(url: 'https://mineru.net', token: ''), isFalse);
    expect(MineruOcr.validConfig(url: 'https://other.example', token: 'a\r\nb'),
        isFalse);
    expect(MineruOcr.validConfig(url: 'http://[::1]:8000', token: ''), isTrue);
  });

  for (final code in [200, 302, 401]) {
    test(
        'rejects unsafe upload links or HTTP errors without echoing secrets ($code)',
        () async {
      var calls = 0;
      final ocr = MineruOcr(
          token: 'key',
          clientFactory: () => MockClient((req) async {
                calls++;
                return _json({
                  'code': 0,
                  'msg': 'secret',
                  'data': {
                    'batch_id': 'job',
                    'file_urls': ['http://objects.example/p?signature=secret']
                  }
                }, code);
              }));
      addTearDown(ocr.dispose);
      await expectLater(
          ocr.recognize(_png),
          throwsA(isA<FormatException>().having(
              (e) => e.toString(), 'message', isNot(contains('secret')))));
      expect(calls, 1);
    });
  }

  test('limits decompressed size and rejects unexpected page counts', () {
    final oversized = _zip({'layout.json': 'x' * (4 * 1024 * 1024)});
    expect(() => decodeMineruResult(oversized), throwsFormatException);
    final duplicate = _zip({
      'layout.json': {
        'pdf_info': [{}, {}]
      }
    });
    expect(() => decodeMineruResult(duplicate), throwsFormatException);
  });

  test('content_list boxes use a thousand-unit grid and retain unlocated text',
      () {
    final lines = decodeMineruResult(_zip({
      'page_content_list.json': [
        {
          'page_idx': 0,
          'text': 'Hi!',
          'bbox': [100, 200, 300, 400]
        },
        {'page_idx': 0, 'text': 'Unlocated'},
      ]
    }));
    expect(lines.first.box, const Rect.fromLTRB(.1, .2, .3, .4));
    expect(lines.last.box, Rect.zero);
  });

  test('legacy OCR table markup becomes editable rows of plain text', () {
    final lines = decodeMineruResult(_zip({
      'page_content_list.json': [
        {
          'type': 'table',
          'page_idx': 0,
          'table_body':
              '<table><tr><th>Title</th><th>Count</th></tr><tr><td>A &amp; B</td><td>12</td></tr></table>',
          'bbox': [0, 0, 1000, 1000]
        },
      ]
    }));
    expect(lines.single.text, 'Title\tCount\nA & B\t12');
  });

  test('closing before upload cancels subsequent network operations', () async {
    var calls = 0;
    late MineruOcr ocr;
    ocr = MineruOcr(
        token: 'key',
        clientFactory: () => MockClient((req) async {
              calls++;
              ocr.dispose();
              return _json({
                'code': 0,
                'data': {
                  'batch_id': 'job',
                  'file_urls': ['https://objects.example/p']
                }
              });
            }));
    await expectLater(ocr.recognize(_png), throwsFormatException);
    await expectLater(ocr.recognize(_png), throwsStateError);
    expect(calls, 1);
  });

  test('an oversized streamed batch is rejected before upload', () async {
    var calls = 0;
    final start = utf8.encode(jsonEncode({
      'code': 0,
      'data': {
        'batch_id': 'job',
        'file_urls': ['https://objects.example/p']
      }
    }));
    final spaces = Uint8List(130 * 1024)..fillRange(0, 130 * 1024, 32);
    final ocr = MineruOcr(
        token: 'key',
        clientFactory: () => MockClient.streaming((request, body) async {
              calls++;
              await body.drain<void>();
              if (calls > 1) {
                return http.StreamedResponse(const Stream.empty(), 400);
              }
              return http.StreamedResponse(
                  Stream.fromIterable([start, spaces, spaces]), 200);
            }));
    addTearDown(ocr.dispose);
    await expectLater(ocr.recognize(_png), throwsFormatException);
    expect(calls, 1);
  });

  testWidgets('a stalled request times out with a sanitized error',
      (tester) async {
    final ocr = MineruOcr(
        token: 'key',
        clientFactory: () => MockClient((req) async {
              await Future<void>.delayed(const Duration(seconds: 60));
              return http.Response('secret', 400);
            }));
    addTearDown(ocr.dispose);
    final failed = expectLater(ocr.recognize(_png), throwsFormatException);
    await tester.pump(const Duration(seconds: 46));
    await failed;
    await tester.pump(const Duration(seconds: 16));
  });
}
