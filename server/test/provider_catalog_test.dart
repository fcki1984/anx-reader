import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:test/test.dart';
import 'package:shelf/shelf.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late CloudServicesConfigStore config;
  setUp(() {
    root = Directory.systemTemp.createTempSync('anx-provider-catalog-');
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });
  const a = {
    'id': 'a',
    'name': 'First',
    'baseUrl': 'https://a.invalid',
    'protocol': 'openai',
    'model': 'same',
    'models': ['same', 'spare'],
    'apiKey': 'synthetic-only'
  };
  const b = {
    'id': 'b',
    'name': 'Second',
    'baseUrl': 'https://b.invalid',
    'protocol': 'responses',
    'model': 'same',
    'models': ['same']
  };
  Future<Map> save(Map ai) async =>
      (await config.updateConfig(incoming: {'ai': ai}, sourceDevice: 'test'))
          .$2['ai'];

  test(
      'two equal aliases stay independent across prefix, default and availability edits',
      () async {
    final initial = await save({
      'providers': [a, b]
    });
    expect(initial['scenes']['chat'], {'id': 'a', 'model': 'same'});
    final endpoint = initial['providers'][1]['endpointTag'];
    final edited = await save({
      'providers': [
        a,
        {...b, 'prefix': ' task '}
      ],
      'routes': {
        'chat': {'id': 'b', 'model': 'same'}
      },
      'taskDefaults': {
        for (final task in [
          'compression',
          'memory',
          'followUp',
          'webAgent',
          'bookAgent'
        ])
          task: {'id': 'b', 'model': 'same'}
      }
    });
    expect(edited['providers'][1]['prefix'], 'task');
    expect(edited['providers'][1]['endpointTag'], endpoint);
    expect(jsonEncode(edited), isNot(contains('synthetic-only')));
    expect(config.forScene('chat')!['baseUrl'], b['baseUrl']);
    expect(config.forScene('chat')!['model'], 'same');
    expect(config.forScene('translate')!['id'], 'a');
    for (final task in [
      'compression',
      'memory',
      'followUp',
      'webAgent',
      'bookAgent'
    ]) {
      expect(config.forTask(task)!['id'], 'b');
      expect(config.forTask(task)!['model'], 'same');
    }
    final disabled = await save({
      'providers': [
        a,
        {...b, 'enabled': false}
      ]
    });
    expect(disabled['providers'][1]['prefix'], 'task');
    expect(config.forScene('chat'), isNull);
    expect(config.modelChoice('["b","same"]'), isNull);
    expect(config.forTask('webAgent'), isNull);
    expect(config.forScene('ocr')!['id'], 'a');
    final cleared = await save({
      'providers': [
        a,
        {...b, 'prefix': '', 'enabled': true}
      ]
    });
    expect(cleared['providers'][1]['prefix'], isNull);
    expect(config.forScene('chat')!['id'], 'b');
    await expectLater(
        save({
          'providers': [
            {...b, 'prefix': 'bad\nname'}
          ]
        }),
        throwsFormatException);
  });

  test(
      'old conversations retain the first known target across redirects and removal',
      () async {
    final initial = await save({
      'activeProviderId': 'a',
      'providers': [a, b]
    });
    final tag = initial['providers'][0]['endpointTag'];
    final protocol = await save({
      'providers': [
        {
          ...a,
          'modelProtocols': {'spare': 'responses'}
        },
        b
      ]
    });
    expect(
        protocol['providers'][0]['legacyEndpoints'], {'spare': '$tag:openai'});
    final redirect = await save({
      'providers': [
        {...a, 'baseUrl': 'https://changed.invalid'},
        b
      ]
    });
    final tags = redirect['providers'][0]['legacyEndpoints'];
    expect(tags, {'same': '$tag:openai', 'spare': '$tag:openai'});
    expect(jsonEncode(tags), isNot(contains('invalid')));
    expect(redirect['providers'][1]['legacyEndpoints'], isNull);
    await save({
      'providers': [b]
    });
    final again = await save({
      'providers': [a, b]
    });
    expect(again['providers'][0]['legacyEndpoints'], tags);
  });

  test('legacy defaults cannot move to an edited or replacement provider',
      () async {
    await save({
      'activeProviderId': 'a',
      'providers': [a, b],
      'routes': {
        'ocr': {'id': 'b', 'model': 'same'}
      }
    });
    expect(config.forScene('chat')!['id'], 'a');
    await save({
      'providers': [
        {
          ...a,
          'model': 'spare',
          'models': ['spare']
        },
        b
      ]
    });
    expect(config.forScene('chat'), isNull);
    expect(config.forScene('inline'), isNull);
    expect(config.forScene('ocr')!['id'], 'b');
    await save({
      'providers': [b]
    });
    expect(config.forScene('chat'), isNull);
    expect(config.forScene('translate'), isNull);
    expect(config.forScene('ocr')!['id'], 'b');
  });

  test(
      'accepted questions carry a private route before an answer, even after a rename',
      () {
    final endpoint = '${'a' * 64}:openai';
    final row = ConversationCodec.append(
        null,
        {
          'id': 's',
          'updatedAtMs': 1,
          '_service': 'a',
          '_model': 'same',
          '_modelSelection': 'explicit',
          '_modelEndpoint': endpoint,
          'messages': [
            {'role': 'user', 'id': 'q', 'content': 'question'}
          ]
        },
        0);
    final first = ConversationCodec.web(row, 1);
    expect(first['modelEndpoint'], endpoint);
    expect(first['messages'].single, isNot(contains('_route')));
    final renamed = ConversationCodec.append(
        row,
        {
          ...first,
          'customTitle': 'edited',
          'updatedAtMs': 2,
          'serviceId': 'forged',
          'model': 'forged',
          'modelEndpoint': 'forged',
        },
        1);
    final next = ConversationCodec.web(renamed, 2);
    expect(next['serviceId'], 'a');
    expect(next['model'], 'same');
    expect(next['modelEndpoint'], endpoint);
    expect(next['modelSelection'], 'explicit');
    expect(ConversationCodec.forClient(renamed)['modelChoice']['endpoint'],
        endpoint);
  });

  test(
      'a prefix edit keeps the raw alias, selected server and Responses cache key',
      () async {
    final gateway = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() => gateway.close(force: true));
    final calls = <Map>[];
    gateway.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      calls.add({'path': req.uri.path, ...body});
      req.response.headers.contentType = ContentType('text', 'event-stream');
      req.response.write(
          'data: {"type":"response.output_text.delta","delta":"saved"}\n\n'
          'data: {"type":"response.completed","response":{}}\n\n');
      await req.response.close();
    });
    final url = 'http://127.0.0.1:${gateway.port}';
    final credential =
        await app.auth.issueDeviceToken(deviceName: 'test', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${credential.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
    final handle = app.buildHandler();
    Future<String> request(String method, String path,
        {Object? data, int status = 200}) async {
      final res = await handle(Request(
          method, Uri.parse('http://127.0.0.1/api/$path'),
          headers: headers, body: data == null ? null : jsonEncode(data)));
      final raw = await res.readAsString();
      expect(res.statusCode, status, reason: raw);
      return raw;
    }

    Future<Map> catalog(String prefix, {bool enabled = true}) => save({
          'providers': [
            {...a, 'baseUrl': '$url/a', 'protocol': 'responses'},
            {...b, 'baseUrl': '$url/b', 'prefix': prefix, 'enabled': enabled}
          ],
          'routes': {
            'chat': {'id': 'a', 'model': 'same'}
          }
        });
    const chat = 'fixture';
    final chatTarget = jsonEncode(['b', 'same', '$url/b', 'responses']);
    Map? previous;
    for (final prefix in ['', 'task']) {
      await catalog(prefix);
      final question = {
        'role': 'user',
        'id': 'q-${calls.length}',
        'content': 'try'
      };
      final session =
          jsonDecode(await request('PUT', 'ai/sessions/$chat', data: {
        if (previous != null) 'revision': previous['revision'],
        'messages': [...?previous?['messages'], question],
      }));
      final post = {
        'sessionId': chat,
        'revision': session['seq'],
        'messages': [question],
        'providerId': 'b',
        'model': 'same',
        'chatTarget': chatTarget,
      };
      if (prefix.isNotEmpty) {
        await catalog(prefix, enabled: false);
        await request('POST', 'ai/chat/stream', data: post, status: 400);
        expect(calls, hasLength(1));
        await catalog(prefix);
        await request('POST', 'ai/chat/stream',
            data: {...post, 'providerId': 'a'}, status: 409);
        expect(calls, hasLength(1));
      }
      final response = await request('POST', 'ai/chat/stream', data: post);
      expect(response, contains('event: done'));
      previous =
          (jsonDecode(await request('GET', 'ai/sessions'))['sessions'] as List)
              .single;
      expect(previous!['serviceId'], 'b');
      expect(previous['model'], 'same');
      expect(previous['modelSelection'], 'explicit');
      expect(previous['messages'].last['model'], 'same');
    }
    expect(calls, hasLength(2));
    expect(calls.map((r) => r['path']), everyElement('/b/responses'));
    expect(calls.map((r) => r['model']), everyElement('same'));
    expect(calls.first['prompt_cache_key'], isNotEmpty);
    expect(calls.last['prompt_cache_key'], calls.first['prompt_cache_key']);
    expect(jsonEncode(calls), isNot(contains('task-same')));
  });
}
