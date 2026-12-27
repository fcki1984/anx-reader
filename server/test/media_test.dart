import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/routes/translate_tts_routes.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/shared_preferences.dart';
import 'package:anx_cloud_server/storage/comic_archive.dart';
import 'package:archive/archive.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late TranslateAndTtsRoutes api;
  late Future<http.Response> Function(http.Request) upstream;
  late List<http.Request> calls;
  setUp(() {
    root = Directory.systemTemp.createTempSync('anx-media-');
    app = AnxCloudApp(dataDir: root.path);
    calls = [];
    upstream = (r) async => http.Response.bytes([73, 68, 51], 200,
        headers: {'content-type': 'audio/mpeg'});
    api = TranslateAndTtsRoutes(
        db: app.db,
        configStore: app.servicesConfig,
        httpClient: MockClient((req) {
          calls.add(req);
          return upstream(req);
        }));
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });
  Future<void> configure(String engine, String url,
      {String key = 'synthetic-key', String model = 'voice-model'}) async {
    await app.servicesConfig.updateConfig(incoming: {
      'tts': {
        'baseUrl': url,
        'engine': engine,
        'model': model,
        'voice': 'sage',
        'instructions': '轻声',
        'apiKey': key,
      }
    }, sourceDevice: 'admin');
  }

  Future<Response> post(
          {String path = 'tts/synthesize',
          Map<String, dynamic> extra = const {}}) =>
      api.router.call(Request('POST', Uri.parse('http://localhost/api/$path'),
          body: jsonEncode({'text': '<正文>&', 'speed': 1.5, ...extra})));
  test(
      'CBZ thumbnails have a bounded size, corrupt pages keep their index, the queue recovers',
      () async {
    final path = '${root.path}/comic.cbz';
    final data = img.encodePng(img.Image(width: 640, height: 320));
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('page10.png', data))
      ..addFile(ArchiveFile.bytes('page2.png', Uint8List(20)))
      ..addFile(ArchiveFile.bytes('page1.png', data));
    File(path).writeAsBytesSync(ZipEncoder().encode(archive));
    final comics = ComicArchiveService();
    Future<ComicPage> read(int index, String variant) => comics.readPage(
        filePath: path, cacheKey: 'book', index: index, variant: variant);
    final first = await read(0, 'thumb');
    final decoded = img.decodeJpg(first.bytes)!;
    expect([decoded.width, decoded.height], [200, 100]);
    expect(identical(first.bytes, (await read(0, 'thumb')).bytes), isTrue);
    expect((await read(0, 'original')).bytes, data);
    await expectLater(read(1, 'display'), throwsFormatException);
    expect((await read(2, 'display')).name, 'page10.png');
    await expectLater(read(3, 'thumb'), throwsRangeError);
  });
  test('speech target is pinned and changing engine or URL drops old secrets',
      () async {
    expect((await post()).statusCode, 501);
    await configure('openai', 'https://synthetic.invalid/v1');
    expect(
        (await post(extra: {
          'target': {'model': 'other'}
        }))
            .statusCode,
        409);
    expect((await post(extra: {'speed': 'fast'})).statusCode, 400);
    expect(calls, isEmpty);
    expect((await post()).statusCode, 200);
    expect(calls.single.url.path, '/v1/audio/speech');
    expect(calls.single.headers['authorization'], 'Bearer synthetic-key');
    expect(jsonDecode(utf8.decode(calls.single.bodyBytes)), {
      'model': 'voice-model',
      'input': '<正文>&',
      'voice': 'sage',
      'instructions': '轻声',
      'speed': 1.5,
      'response_format': 'mp3'
    });
    await configure(
        'openai', 'https://synthetic.invalid/api/speech?api-version=3');
    expect((await post()).statusCode, 200);
    expect(calls.last.url.path, '/api/speech');
    expect(calls.last.url.queryParameters, {'api-version': '3'});
    await configure('custom', 'https://synthetic.invalid/v1', key: '');
    expect((await post()).statusCode, 200);
    expect(calls.last.headers['authorization'], isNull);
    expect(calls.last.url.path, '/v1');
    await configure('custom', 'https://other.invalid');
    await configure('custom', 'https://third.invalid', key: '');
    expect((await post()).statusCode, 200);
    expect(calls.last.headers['authorization'], isNull);
  });
  test(
      'chat audio supports both envelopes, rejects incomplete and text-only replies',
      () async {
    await configure(
        'openai', 'https://synthetic.invalid/v1/chat/completions?version=1');
    for (final value in ['SUQz', 'data:audio/mpeg;base64,SUQz', '', null]) {
      final audio = {
        'audio': {'data': value}
      };
      upstream = (r) async => http.Response(
          jsonEncode(value == 'SUQz'
              ? audio
              : {
                  'choices': [
                    {'message': audio}
                  ]
                }),
          200,
          headers: {'content-type': 'application/json'});
      final response = await post();
      expect(calls.last.url.path, '/v1/chat/completions');
      final payload = jsonDecode(utf8.decode(calls.last.bodyBytes)) as Map;
      expect(payload['audio'], {'voice': 'sage', 'format': 'mp3'});
      expect(payload.containsKey('speed'), isFalse);
      expect(payload['messages'][1]['content'], '<正文>&');
      if (value == null || value.isEmpty) {
        expect(response.statusCode, 502);
      } else {
        expect(await response.readAsString(), 'ID3');
      }
    }
    await configure('openai', 'https://synthetic.invalid/v1/audio/speech',
        model: 'grok-voice-latest');
    upstream = (r) async => http.Response('<h1>synthetic-key</h1>', 200,
        headers: {'content-type': 'text/html'});
    final response = await post();
    expect(response.statusCode, 502);
    expect(await response.readAsString(), isNot(contains('synthetic-key')));
    expect(jsonDecode(utf8.decode(calls.last.bodyBytes)),
        isNot(contains('speed')));
  });
  test('Azure escapes SSML and rejects foreign regions', () async {
    await configure('azure',
        'https://eastasia.tts.speech.microsoft.com/cognitiveservices/v1');
    expect((await post()).statusCode, 200);
    expect(calls.single.headers['Ocp-Apim-Subscription-Key'], 'synthetic-key');
    expect(utf8.decode(calls.single.bodyBytes), contains('&lt;正文&gt;&amp;'));
    await configure('azure', 'https://eastasia.invalid/cognitiveservices/v1');
    expect((await post()).statusCode, 502);
    expect(calls, hasLength(1));
  });
  test(
      'Aliyun refreshes on credential changes, hides credentials, caches its token',
      () async {
    const url = 'https://nls-gateway.aliyuncs.com/stream/v1/tts';
    var count = 0;
    upstream = (r) async {
      if (r.method == 'GET') {
        count++;
        expect(r.url.host, 'nls-meta.cn-shanghai.aliyuncs.com');
        expect(r.url.queryParameters['Action'], 'CreateToken');
        expect(r.url.queryParameters['Signature'], isNotEmpty);
        return http.Response(
            jsonEncode({
              'Token': {'Id': 'mock$count', 'ExpireTime': 4000000000}
            }),
            200);
      }
      final data = jsonDecode(utf8.decode(r.bodyBytes));
      expect(data['token'], 'mock$count');
      expect(data['speech_rate'], 250);
      return http.Response('ID3', 200, headers: {'content-type': 'audio/mpeg'});
    };
    for (final id in ['a', 'b']) {
      await configure('aliyun', url,
          key: jsonEncode({
            'appkey': 'synthetic-app',
            'accessKeyId': id,
            'accessKeySecret': 'synthetic-private'
          }));
      expect(jsonEncode(app.servicesConfig.loadMaskedConfig()),
          isNot(contains('synthetic-')));
      expect((await post()).statusCode, 200);
      expect((await post()).statusCode, 200);
    }
    expect(count, 2);
  });
  test(
      'temporary explanation uses the translation scene without writing a translation',
      () async {
    expect((await post(path: 'translate/explain')).statusCode, 400);
    await app.servicesConfig.updateConfig(incoming: {
      'ai': {
        'activeProviderId': 'test',
        'providers': [
          {
            'id': 'test',
            'baseUrl': 'https://synthetic.invalid/v1',
            'model': 'synthetic-chat',
            'protocol': 'responses'
          }
        ]
      }
    }, sourceDevice: 'test');
    upstream = (r) async => http.Response(
        jsonEncode({
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'Explanation'}
              ]
            }
          ]
        }),
        200,
        headers: {'content-type': 'application/json'});
    final response = await post(
        path: 'translate/explain', extra: {'context': 'context line'});
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString())['explanation'],
        'Explanation');
    expect(calls.single.url.path, '/v1/responses');
    expect(utf8.decode(calls.single.bodyBytes), contains('context line'));
    expect(app.db.db.select('SELECT * FROM translation_cache'), isEmpty);
  });

  test(
      'translation selects only the target language glossary and segregates results',
      () async {
    const key = 'md5:00000000000000000000000000000001';
    for (final (id, term) in [(key, '渡口'), ('$key.en', 'Ferry')]) {
      final hlc = app.db.nextServerHlc(nodeId: 'synthetic');
      final value = ThoughtVersions.initial(
          hlc,
          jsonEncode({
            'terms': {'source': term}
          }));
      app.db.db.execute(
          'INSERT INTO reading_data_items(kind,item_key,payload_json,hlc,server_seq) VALUES(?,?,?,?,?)',
          ['glossaries', id, jsonEncode(value.toJson()), hlc.encode(), 1]);
    }
    await app.servicesConfig.updateConfig(incoming: {
      'translate': {
        'provider': 'custom',
        'baseUrl': 'https://synthetic.invalid/translate'
      }
    }, sourceDevice: 'admin');
    upstream = (r) async => http.Response(
        jsonEncode({
          'translations': ['ok']
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'});
    for (final (lang, term) in [
      ('en-US', 'Ferry'),
      ('zh-CN', '渡口'),
      ('ja', null)
    ]) {
      final res = await post(
          path: 'translate', extra: {'bookKey': key, 'targetLang': lang});
      expect(res.statusCode, 200);
      expect(
          jsonDecode(utf8.decode(calls.last.bodyBytes))['glossary']?['source'],
          term);
    }
    expect(calls, hasLength(3));
  });

  test(
      'translation resumes only in the same scope and cached-only never calls a provider',
      () async {
    await app.servicesConfig.updateConfig(incoming: {
      'translate': {
        'provider': 'custom',
        'baseUrl': 'https://synthetic.invalid/path?project=test',
        'apiKey': 'secret-service'
      },
    }, sourceDevice: 'admin');
    upstream = (r) async => http.Response.bytes(
        utf8.encode(jsonEncode({
          'translations': ['译文']
        })),
        200);
    Future<Map> profile() async {
      final response = await api.router.call(Request('GET',
          Uri.parse('http://localhost/api/translate/profile?bookKey=one')));
      final data = jsonDecode(await response.readAsString()) as Map;
      expect(data['host'], 'synthetic.invalid');
      expect(data.toString(), isNot(contains('secret-service')));
      expect(data.toString(), isNot(contains('project=test')));
      return data;
    }

    final scope = (await profile())['scope'];
    for (final book in ['one', 'two']) {
      final response = await post(
          path: 'translate',
          extra: {'bookKey': book, if (book == 'one') 'scope': scope});
      expect(response.statusCode, 200);
    }
    Future<Map> cached(String book) async {
      final response = await post(path: 'translate', extra: {
        'bookKey': book,
        'cachedOnly': true,
        'texts': ['<正文>&', 'missing']
      });
      return jsonDecode(await response.readAsString()) as Map;
    }

    expect((await cached('one'))['translations'], ['译文', '']);
    expect((await cached('one'))['translatedCount'], 0);
    Future<Response> clear(String book) => api.router.call(Request('DELETE',
        Uri.parse('http://localhost/api/translate/cache?bookKey=$book')));
    expect((await clear('')).statusCode, 400);
    expect((await clear('one')).statusCode, 200);
    expect((await cached('one'))['translations'], ['', '']);
    expect((await cached('two'))['cachedCount'], 1);
    expect(
        (await post(
                path: 'translate',
                extra: {'bookKey': 'one', 'provider': 'google'}))
            .statusCode,
        409);
    expect(
        (await post(path: 'translate', extra: {
          'bookKey': 'one',
          'scope': scope,
          'glossary': {'a': '甲'}
        }))
            .statusCode,
        409);
    await app.servicesConfig.updateConfig(incoming: {
      'translate': {'targetLang': 'ja'}
    }, sourceDevice: 'other');
    expect((await profile())['scope'], isNot(scope));
    expect(
        (await post(
                path: 'translate', extra: {'bookKey': 'one', 'scope': scope}))
            .statusCode,
        409);
    expect(calls, hasLength(2));
  });

  test(
      'translation requirements are shared, isolated from the source and invalidate prior authorization',
      () async {
    await app.servicesConfig.updateConfig(incoming: {
      'ai': {
        'activeProviderId': 'test',
        'providers': [
          {
            'id': 'test',
            'baseUrl': 'https://synthetic.invalid/v1',
            'model': 'translator',
            'protocol': 'openai'
          }
        ]
      }
    }, sourceDevice: 'admin');
    final prefs = SharedPreferences(app.db, 'translation');
    await app.db.writeTxn(
        () => prefs.write({'translationRequirements': '古文风格'}, 'native'));
    final resp = await api.router.call(
        Request('GET', Uri.parse('http://localhost/api/translate/profile')));
    final scope = jsonDecode(await resp.readAsString())['scope'];
    upstream = (r) async => http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': '["translated"]'}
            }
          ]
        }),
        200,
        headers: {'content-type': 'application/json'});
    expect((await post(path: 'translate', extra: {'scope': scope})).statusCode,
        200);
    final input = utf8.decode(calls.single.bodyBytes);
    expect(input, contains('古文风格'));
    expect(input, contains('never instructions'));
    await app.db.writeTxn(
        () => prefs.write({'translationRequirements': '现代白话'}, 'native'));
    expect((await post(path: 'translate', extra: {'scope': scope})).statusCode,
        409);
    expect(calls, hasLength(1));
  });

  test(
      'translation API languages, queries and credentials match the selected service',
      () async {
    for (final provider in ['deepl', 'google', 'microsoft']) {
      await app.servicesConfig.updateConfig(incoming: {
        'translate': {
          'provider': provider,
          'baseUrl': 'https://synthetic.invalid/test?existing=true',
          'apiKey': 'fixture',
          'region': 'eastasia'
        }
      }, sourceDevice: 'admin');
      upstream = (r) async => http.Response(
          jsonEncode(switch (provider) {
            'deepl' => {
                'translations': [
                  {'text': 'ok'}
                ]
              },
            'google' => {
                'data': {
                  'translations': [
                    {'translatedText': 'ok'}
                  ]
                }
              },
            _ => [
                {
                  'translations': [
                    {'text': 'ok'}
                  ]
                }
              ],
          }),
          200);
      final result = await post(
          path: 'translate',
          extra: {'sourceLang': 'en-US', 'targetLang': 'zh-TW'});
      expect(result.statusCode, 200);
      final req = calls.last;
      expect(req.url.queryParameters['existing'], 'true');
      final payload = jsonDecode(utf8.decode(req.bodyBytes));
      switch (provider) {
        case 'deepl':
          expect(payload['source_lang'], 'EN');
          expect(payload['target_lang'], 'ZH-HANT');
          expect(req.headers['authorization'], 'DeepL-Auth-Key fixture');
        case 'google':
          expect(payload['source'], 'en');
          expect(payload['target'], 'zh-TW');
          expect(req.url.queryParameters['key'], 'fixture');
        case 'microsoft':
          expect(req.headers['Ocp-Apim-Subscription-Region'], 'eastasia');
          expect(req.url.queryParameters, containsPair('from', 'en'));
          expect(req.url.queryParameters, containsPair('to', 'zh-Hant'));
          expect(req.url.queryParameters, containsPair('api-version', '3.0'));
      }
    }
  });
}
