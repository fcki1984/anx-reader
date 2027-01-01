import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/routes/translate_tts_routes.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late TranslateAndTtsRoutes api;
  late Future<http.Response> Function(dynamic body) upstream;
  final calls = <dynamic>[];

  setUp(() {
    root = Directory.systemTemp.createTempSync('reading-assistance-');
    app = AnxCloudApp(dataDir: root.path);
    calls.clear();
    api = TranslateAndTtsRoutes(
        db: app.db,
        configStore: app.servicesConfig,
        httpClient: MockClient((req) {
          final data = jsonDecode(utf8.decode(req.bodyBytes));
          calls.add(data);
          return upstream(data);
        }));
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });
  Future<void> configure(String provider, {int? output, int? window}) async {
    await app.servicesConfig.updateConfig(incoming: {
      'translate': {
        'provider': provider,
        'baseUrl': 'https://synthetic.invalid/translate',
        'apiKey': 'local'
      },
      'ai': {
        'activeProviderId': 'test',
        'providers': [
          {
            'id': 'test',
            'baseUrl': 'https://synthetic.invalid/v1',
            'model': 'translator',
            'protocol': 'openai',
            if (output != null) 'maxTokens': output,
            if (window != null) 'contextLimit': window
          }
        ]
      },
      'tts': {
        'engine': 'custom',
        'baseUrl': 'https://synthetic.invalid/speech',
        'voice': 'fixture'
      },
    }, sourceDevice: 'local');
  }

  http.Response ok(Object obj) =>
      http.Response.bytes(utf8.encode(jsonEncode(obj)), 200,
          headers: {'content-type': 'application/json'});
  http.Response model(String text) => ok({
        'choices': [
          {
            'message': {'content': text}
          }
        ]
      });
  Future<Response> post(Map<String, dynamic> data,
          [String path = 'translate']) =>
      api.router.call(Request('POST', Uri.parse('http://localhost/api/$path'),
          body: jsonEncode(data)));
  Future<Map> run(Map<String, dynamic> data,
      [String path = 'translate']) async {
    final res = await post(data, path);
    final raw = await res.readAsString();
    expect(res.statusCode, 200, reason: raw.length < 500 ? raw : null);
    return jsonDecode(raw) as Map;
  }

  test(
      'explanation keeps long text once, accepts both client formats and leaves the task to the model',
      () async {
    await configure('ai');
    upstream = (_) async => model('meaning');
    final selected = 'start𠮷' + '真'.padLeft(40000, '一') + ' end';
    for (final context in [
      'earlier $selected later',
      {'before': 'earlier', 'after': 'later'}
    ]) {
      final result = await run(
          {'text': selected, 'context': context, 'language': 'de'},
          'translate/explain');
      expect(result['explanation'], 'meaning');
      final messages = calls.last['messages'];
      expect(jsonDecode(messages.last['content']),
          {'selection': selected, 'before': 'earlier', 'after': 'later'});
    }
    await run({'text': 'word', 'language': 'de'}, 'translate/explain');
    expect(calls.first['messages'].first, calls.last['messages'].first);
    expect(jsonEncode(calls.last['messages'].first), contains('in de'));
    expect(app.db.db.select('SELECT * FROM translation_cache'), isEmpty);
  });

  test(
      'explanation reports the configured context limit without sending a clipped selection',
      () async {
    await configure('ai', window: 1000);
    upstream = (_) async => model('unused');
    final res = await post({'text': '甲' * 4000}, 'translate/explain');
    expect(res.statusCode, 400);
    expect(
        jsonDecode(await res.readAsString())['error'], 'explanation_too_large');
    expect(calls, isEmpty);
  });

  test('keeps positions and caches only valid translations beyond 32 items',
      () async {
    await configure('custom');
    final texts = [for (var i = 0; i < 69; i++) 'item$i'];
    upstream = (body) async => ok({
          'translations': [
            for (final t in body['texts'])
              if (t == 'item1')
                null
              else if (t == 'item2')
                9
              else if (t == 'item35')
                '  '
              else
                '译$t'
          ]
        });
    final res = await run({'texts': texts});
    expect(res['failedIndices'], [1, 2, 35]);
    expect(res['translatedCount'], 66);
    expect(res['translations'][68], '译item68');
    expect(res['translations'][1], '');
    expect(app.db.db.select('SELECT * FROM translation_cache'), hasLength(66));
    calls.clear();
    upstream = (body) async => ok({
          'translations': [for (final t in body['texts']) '补$t']
        });
    final retry = await run({'texts': texts});
    expect(calls.single['texts'], ['item1', 'item2', 'item35']);
    expect(retry['cachedCount'], 66);
    expect(retry['translations'][35], '补item35');
    expect(retry['translations'][68], '译item68');
    upstream = (_) async => ok({
          'translations': ['uncertain']
        });
    final mismatch = await run({
      'texts': ['item68', 'newOne', 'newTwo']
    });
    expect(mismatch['translations'], ['译item68', '', '']);
    expect(mismatch['failedIndices'], [1, 2]);
  });

  for (final provider in ['deepl', 'google', 'microsoft', 'ai']) {
    test(
        '$provider splits an oversized selection, never loses a code point and keeps successful pieces',
        () async {
      await configure(provider, output: 1000, window: 10000);
      final source = '甲𠮷' * (provider == 'ai' ? 1200 : 30000);
      final submitted = <String>[];
      upstream = (body) async {
        final texts = switch (provider) {
          'microsoft' => [for (final t in body) t['Text']],
          'deepl' => body['text'] as List,
          'google' => body['q'] as List,
          _ => jsonDecode((body['messages'].last['content'] as String)
              .split('Source: ')
              .last) as List,
        };
        submitted.addAll(texts.cast<String>());
        if (calls.length == 2) return http.Response('offline', 503);
        return switch (provider) {
          'microsoft' => ok([
              for (final _ in texts)
                {
                  'translations': [
                    {'text': 'valid'}
                  ]
                }
            ]),
          'deepl' => ok({
              'translations': [
                for (final _ in texts) {'text': 'valid'}
              ]
            }),
          'google' => ok({
              'data': {
                'translations': [
                  for (final _ in texts) {'translatedText': 'valid'}
                ]
              }
            }),
          _ => model(jsonEncode([for (final _ in texts) 'valid'])),
        };
      };
      final result = await run({
        'usage': 'selection',
        'texts': [source]
      });
      expect(calls.length, greaterThan(1));
      expect(submitted.join() == source, isTrue);
      if (provider == 'microsoft')
        expect(submitted.every((s) => s.runes.length <= 50000), isTrue);
      if (provider == 'google' || provider == 'deepl') {
        expect(
            calls.every((b) =>
                utf8.encode(jsonEncode(b)).length <=
                (provider == 'google' ? 100000 : 128 * 1024)),
            isTrue);
      }
      final parts = result['parts'] as List;
      expect(parts.map((p) => p['source']).join() == source, isTrue);
      expect(parts[0]['translation'], 'valid');
      expect(parts[1]['translation'], '');
      expect(result['translations'], ['']);
      expect(result['failedIndices'], [0]);
      expect(app.db.db.select('SELECT * FROM translation_cache'), isEmpty);
    });
  }
  test(
      'a change of service or a revoked AI permission stops the next paid batch',
      () async {
    await configure('microsoft');
    upstream = (_) async {
      await configure('custom');
      return ok([
        {
          'translations': [
            {'text': 'late'}
          ]
        }
      ]);
    };
    final large = {'text': '𠮷' * 52001, 'usage': 'selection'};
    expect((await post(large)).statusCode, 409);
    expect(calls, hasLength(1));
    expect(app.db.db.select('SELECT * FROM translation_cache'), isEmpty);
    calls.clear();
    await configure('ai', output: 1000, window: 10000);
    upstream = (_) async {
      app.db.db.execute(
          'INSERT INTO web_state(state_key, state_value,revision) VALUES(?,?,1)',
          ['ai-scene-off-v1.translate', '1']);
      return model('["late"]');
    };
    expect((await post(large)).statusCode, 403);
    expect((await post({'text': 'word'}, 'translate/explain')).statusCode, 403);
    expect(calls, hasLength(1));
    expect(app.db.db.select('SELECT * FROM translation_cache'), isEmpty);
  });
  test('reassembly keeps the line break even if the provider trims a chunk',
      () async {
    await configure('microsoft');
    final source = '甲' * 26000 + '\n' + '乙' * 26000;
    upstream = (body) async => ok([
          for (final part in body)
            {
              'translations': [
                {'text': (part['Text'] as String).trim()}
              ]
            }
        ]);
    final result = await run({'text': source, 'usage': 'selection'});
    expect(calls, hasLength(2));
    expect(result['translation'] == source, isTrue);
    expect(result.containsKey('failedIndices'), isFalse);
    expect(
        (await run({'text': source, 'usage': 'selection'}))['cachedCount'], 1);
    expect(calls, hasLength(2));
  });
  test('custom speech accepts the full text if its endpoint permits it',
      () async {
    await configure('custom');
    upstream = (_) async => http.Response.bytes([73, 68, 51], 200,
        headers: {'content-type': 'audio/mpeg'});
    final text = '𠮷' * 18000;
    expect((await post({'text': text}, 'tts/synthesize')).statusCode, 200);
    expect(calls.single['text'] == text, isTrue);
  });
}
