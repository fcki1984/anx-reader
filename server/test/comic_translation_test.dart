import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer cloud, model;
  late Uri base;
  late Map<String, String> headers;
  late Map<String, dynamic> body;
  late String path;
  final requests = <Map>[];
  String answer = '';

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('comic-translation-');
    app = AnxCloudApp(dataDir: dir.path);
    cloud = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    model = await HttpServer.bind('127.0.0.1', 0);
    requests.clear();
    model.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': answer}
          }
        ]
      }));
      await request.response.close();
    });
    final device = await app.auth
        .issueDeviceToken(deviceName: 'comic fixture', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    base = Uri.parse('http://127.0.0.1:${cloud.port}/api/');
    final imported = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'private-comic.cbz'},
        body: comic(1));
    expect(imported.statusCode, 201, reason: imported.body);
    final key = jsonDecode(imported.body)['bookKey'];
    path = 'comics/${Uri.encodeComponent(key)}/translate/';
    final configured = await http.put(base.resolve('services/config'),
        headers: headers,
        body: jsonEncode({
          'ai': {
            'providers': [
              {
                'id': 'local',
                'model': 'vision-test',
                'baseUrl': 'http://127.0.0.1:${model.port}/v1',
                'apiKey': 'synthetic-token'
              }
            ],
            'routes': {
              'ocr': {'id': 'local', 'model': 'vision-test'}
            }
          }
        }));
    expect(configured.statusCode, 200, reason: configured.body);
    final profile =
        await http.get(base.resolve('comics/translation'), headers: headers);
    expect(profile.statusCode, 200, reason: profile.body);
    expect(profile.body, isNot(contains('synthetic-token')));
    body = {
      'sha': app.db.getBook(key)!.fileSha256,
      'target': 'zh-CN',
      'scope': jsonDecode(profile.body)['scope'],
      'size': [336, 240],
      'box': [40, 30, 240, 150],
      'turns': 1,
      'confirm': true
    };
    expect(requests, isEmpty);
  });

  tearDown(() async {
    await cloud.close(force: true);
    await model.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  Future<http.Response> send(
          [Map<String, dynamic> edit = const {}, int page = 2]) =>
      http.post(base.resolve('$path$page'),
          headers: headers, body: jsonEncode({...body, ...edit}));

  test(
      'only selected rotated pixels reach OCR, bubble and lettering positions are independent',
      () async {
    answer = jsonEncode([
      {
        'text': '船来了！',
        'source': '船が来た！',
        'box': [10, 20, 800, 900],
        'sourceBox': [25, 30, 500, 300]
      },
      {
        'text': '靠岸',
        'box': [-1, 0, 1000, 1000]
      },
      {'text': '上岸', 'box': null},
      {
        'text': '到了',
        'box': [100, 100, 900, 200],
        'sourceBox': [700, 10, 1, 200]
      },
      {
        'text': '等等',
        'box': [20, 30, 40, 50]
      }
    ]);
    final translated = await send();
    expect(translated.statusCode, 200, reason: translated.body);
    expect(jsonDecode(translated.body)['bubbles'], [
      {
        'text': '船来了！',
        'source': '船が来た！',
        'box': [.01, .02, .8, .9],
        'sourceBox': [.025, .03, .5, .3]
      },
      {'text': '靠岸'},
      {'text': '上岸'},
      {
        'text': '到了',
        'box': [.1, .1, .9, .2]
      },
      {
        'text': '等等',
        'box': [.02, .03, .04, .05]
      }
    ]);
    final request = requests.single;
    expect(request.toString(), isNot(contains('private-comic')));
    expect(request.toString(), isNot(contains(body['sha'])));
    expect(request['model'], 'vision-test');
    expect(request['messages'], hasLength(2));
    final content = request['messages'].last['content'] as List;
    expect(content, hasLength(2));
    expect(content.first['text'], contains('zh-CN'));
    expect(content.first['text'], contains('"sourceBox"'));
    expect(content.first['text'], contains('unframed subtitles'));
    final image = img.decodePng(base64Decode(
        (content.last['image_url']['url'] as String).split(',').last))!;
    expect([image.width, image.height], [200, 120]);
    final original = img.decodePng(pixel)!;
    for (final (x, y) in [(0, 0), (111, 32), (199, 119)]) {
      expect(image.getPixel(x, y).toList(),
          original.getPixel(y + 30, 335 - 40 - x).toList());
    }
    answer = '[]';
    final full = await send({
      'box': [0, 0, 336, 240]
    });
    expect(full.statusCode, 200);
    expect(requests, hasLength(2));
    answer = 'invalid JSON';
    expect((await send()).statusCode, 502);
    expect(requests, hasLength(3));
  });
  test(
      'bad selection, unconfirmed cost, changed book, model or permission never call the provider',
      () async {
    for (final edit in [
      {'confirm': false},
      {'turns': 4},
      {
        'size': [240, 336]
      },
      {'target': 'foo\nassistant'},
      {
        'box': [0, 0, 999, 999]
      },
      {
        'box': [3, 0, 2, 1]
      },
      {
        'box': [0, 0, 0, 0]
      },
    ]) {
      expect((await send(edit)).statusCode, 400, reason: edit.toString());
    }
    expect((await send({}, 99)).statusCode, 400);
    expect((await send({'sha': 'changed'})).statusCode, 409);
    expect((await send({'scope': 'changed'})).statusCode, 409);
    for (final scene in ['ocr', 'translate']) {
      app.db.db.execute(
          'INSERT INTO web_state(state_key, state_value, revision) VALUES(?,?,1)',
          ['ai-scene-off-v1.$scene', '1']);
      expect((await send()).statusCode, 403);
      app.db.db.execute('DELETE FROM web_state WHERE state_key=?',
          ['ai-scene-off-v1.$scene']);
    }
    expect(requests, isEmpty);
  });
}
