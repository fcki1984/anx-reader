import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart';
import 'package:anx_sync_core/reading_skill.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer listener, provider;
  late CloudServicesConfigStore config;
  late Map<String, String> headers;
  late Uri base;
  late List<({String path, String? key, Map body})> calls;
  late int status;
  String? probeReply;
  String? requestedSkill;
  String getUrl() => 'http://127.0.0.1:${provider.port}/v1';
  Map<String, dynamic> providerData() => {
        'id': 'cloud',
        'model': 'default',
        'protocol': 'openai',
        'baseUrl': getUrl(),
        'apiKey': 'mock-primary',
        'apiKeys': [
          {'id': 'a', 'key': 'mock-secondary', 'label': '工作'},
          {'id': 'off', 'key': 'mock-stopped', 'enabled': false},
        ],
        'models': ['responses', 'anthropic', 'gemini', '自选模型'],
        'contextLimit': 65536,
        'modelProtocols': {
          'responses': 'responses',
          'anthropic': 'anthropic',
          'gemini': 'gemini'
        },
        'modelContextLimits': {'responses': 16384, 'gemini': 4096},
      };
  Future<Map> configure(Map<String, dynamic> providerData,
      {int rpm = 0}) async {
    final result = await config.updateConfig(incoming: {
      'ai': {
        'activeProviderId': 'cloud',
        'providers': [providerData],
        'rpm': rpm,
        'routes': {
          'translate': {'id': 'cloud', 'model': 'responses'}
        }
      },
      'search': {'baseUrl': '${getUrl()}/search', 'apiKey': 'mock-tavily'},
    }, sourceDevice: 'admin');
    return result.$2;
  }

  Future<http.Response> request(String model,
          {String protocol = 'openai',
          bool live = false,
          String? affinity,
          int? version,
          Map? body,
          String? route,
          Map<String, String>? other}) =>
      http.post(base.resolve(route ?? '/api/services/model/cloud'),
          headers: {
            ...headers,
            'x-anx-services-version': (version ?? config.revision).toString(),
            'x-anx-protocol': protocol,
            'x-anx-model': base64Url.encode(utf8.encode(model)),
            'x-anx-stream': live ? '1' : '0',
            if (affinity != null) 'x-anx-affinity': affinity,
            ...?other
          },
          body: jsonEncode(body ??
              (protocol == 'gemini'
                  ? {'contents': []}
                  : {'model': model, 'stream': live, 'messages': []})));
  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-service-device-');
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
    listener = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${listener.port}');
    final login = await app.auth
        .issueDeviceToken(deviceName: 'test-phone', platform: 'android');
    headers = {
      'authorization': 'Bearer ${login.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    status = 200;
    probeReply = null;
    requestedSkill = null;
    calls = [];
    provider = await HttpServer.bind('127.0.0.1', 0);
    provider.listen((r) async {
      final body = jsonDecode(await utf8.decoder.bind(r).join()) as Map;
      final key = r.headers.value('authorization') ??
          r.headers.value('x-api-key') ??
          r.headers.value('x-goog-api-key');
      expect(r.headers.value('x-anx-library'), isNull);
      expect(r.headers.value('x-anx-output-mode'), isNull);
      expect(r.headers.value('cookie'), isNull);
      calls.add((path: r.uri.toString(), key: key, body: body));
      r.response.statusCode = status;
      if (status >= 300) {
        r.response.headers.set('location', '${getUrl()}/unexpected');
        r.response.write('synthetic confidential detail');
      } else if (r.uri.path.endsWith('/search')) {
        r.response.write(jsonEncode({
          'results': [
            {
              'url': 'https://example.org',
              'title': 'Example',
              'content': 'sample'
            },
            {'url': 'https://example.org/2', 'content': 'mock-tavily'}
          ]
        }));
      } else if (requestedSkill != null) {
        r.response.headers.contentType = ContentType.json;
        final ran = (body['messages'] as List).any((m) => m['role'] == 'tool');
        final reply = {
          'role': 'assistant',
          'content': ran ? 'Finished' : null,
          if (!ran)
            'tool_calls': [
              {
                'type': 'function',
                'id': 'request',
                'function': {
                  'name': 'load_reading_skill',
                  'arguments': jsonEncode({'skill': requestedSkill}),
                }
              }
            ],
        };
        r.response.write(jsonEncode({
          'choices': [
            {'message': reply}
          ]
        }));
      } else if (probeReply != null) {
        r.response.headers.contentType = ContentType.json;
        r.response.write(probeReply);
      } else if (body['stream'] == true || r.uri.query == 'alt=sse') {
        r.response.write('data: ok\n\n');
      } else {
        r.response.write('{"ok":true}');
      }
      await r.response.close();
    });
  });
  tearDown(() async {
    await listener.close(force: true);
    await provider.close(force: true);
    await app.close();
    root.deleteSync(recursive: true);
  });
  test('a new provider uses 0.8 and editing other fields preserves a saved temperature',
      () async {
    await configure(providerData());
    expect(config.resolveAiProvider()!['temperature'], 0.8);
    for (final chosen in [0.4, 0.0]) {
      await configure({...providerData(), 'temperature': chosen});
      await configure({...providerData(), 'name': 'New label'});
      expect(config.resolveAiProvider()!['temperature'], chosen);
    }
  });
  test(
      'draft tests pin saved keys and route one model without saving or echoing private data',
      () async {
    await configure(providerData());
    final rev = config.revision;
    expect(await config.acquire(config.resolveAiProvider()!), 'mock-primary');
    Future<http.Response> probe(Map draft,
            {int? version, String id = 'cloud'}) =>
        http.post(base.resolve('/api/services/test-ai'),
            headers: headers,
            body: jsonEncode({
              'providerId': id,
              'draft': draft,
              'revision': version ?? rev,
            }));
    final original = {
      'baseUrl': getUrl(),
      'protocol': 'openai',
      'modelProtocol': 'openai',
      'model': 'default',
      'savedSlot': 'primary',
    };
    expect((await probe(original, version: rev - 1)).statusCode, 409);
    expect((await probe(original, id: 'unknown')).statusCode, 400);
    for (final change in [
      {'baseUrl': '${getUrl()}/changed'},
      {'protocol': 'responses'},
      {'modelProtocol': 'gemini'},
      {'model': 'responses'},
      {'savedSlot': 'off'},
      {'savedSlot': 'gone'},
      {'savedSlot': null},
      {'key': 'ambiguous'},
      {'baseUrl': '${getUrl()}?x=1', 'savedSlot': null, 'key': 'new'},
      {'baseUrl': false},
    ]) {
      expect((await probe({...original, ...change})).statusCode, 400,
          reason: '$change');
    }
    expect(calls, isEmpty);
    probeReply =
        '{"output":[{"type":"message","content":[{"type":"output_text","text":"mock-sensitive-value"}]}]}';
    final draft = {
      ...original,
      'baseUrl': '${getUrl()}/changed',
      'savedSlot': null,
      'key': 'mock-draft',
      'model': 'unsaved',
      'modelProtocol': 'responses'
    };
    final result = await probe(draft, id: 'unsaved-provider');
    expect(result.statusCode, 200, reason: result.body);
    expect(result.body, isNot(contains('mock-')));
    expect(calls.single.key, 'Bearer mock-draft');
    expect(calls.single.path, '/v1/changed/responses');
    expect(calls.single.body['model'], 'unsaved');
    expect(
        (await probe({
          ...original,
          'model': 'responses',
          'modelProtocol': 'responses',
          'savedSlot': 'a'
        }))
            .statusCode,
        200);
    expect(calls.last.path, '/v1/responses');
    expect(calls.last.key, 'Bearer mock-secondary');
    probeReply = '{"choices":[{"message":{"content":"OK"}}]}';
    expect((await probe(original)).statusCode, 200);
    expect(calls.last.key, 'Bearer mock-primary');
    expect(calls.last.path, '/v1/chat/completions');
    probeReply = '{"choices":[{"message":{"content":" "}}]}';
    expect((await probe(original)).statusCode, 502);
    status = 307;
    final redirect = await probe(original);
    expect(redirect.statusCode, 502);
    expect(redirect.body, isNot(contains('confidential')));
    expect(calls, hasLength(5));
    expect(config.revision, rev);
    expect(config.resolveAiProvider()!['model'], 'default');
    expect(config.resolveAiProvider()!['baseUrl'], getUrl());
    expect(config.resolveAiProvider()!['apiKey'], 'mock-primary');
    expect(await config.acquire(config.resolveAiProvider()!), 'mock-secondary');
  });

  test(
      'skill trials are opt-in, target-bound and cannot include a conversation',
      () async {
    await configure(providerData());
    final target = jsonEncode(['cloud', 'default', getUrl(), 'openai']);
    Future<http.Response> attempt([Map? extra]) =>
        http.post(base.resolve('/api/ai/skill-trial'),
            headers: headers,
            body: jsonEncode({
              'target': target,
              'method': 'Synthetic instructions',
              'sample': 'Example only',
              ...?extra,
            }));
    expect(
        (await attempt({
          'target':
              jsonEncode(['cloud', 'default', '${getUrl()}/other', 'openai'])
        }))
            .statusCode,
        409);
    expect(
        (await attempt({
          'target': jsonEncode(['cloud', 'default', getUrl(), 'responses'])
        }))
            .statusCode,
        409);
    expect((await attempt({'sessionId': 'not-a-session'})).statusCode, 400);
    expect((await attempt({'method': ' '})).statusCode, 400);
    final tooLarge = await attempt({'sample': '例' * 100000});
    expect(tooLarge.statusCode, 400);
    expect(tooLarge.body, contains('context_limit'));
    expect(calls, isEmpty);
    probeReply =
        '{"choices":[{"message":{"content":"<think>private</think>Answer<followups>again?</followups>"}}]}';
    final method = '方法' * 5000 + '指令尾';
    final sample = '样例' * 5000 + '样例尾';
    final result = await attempt({'method': method, 'sample': sample});
    expect(result.statusCode, 200, reason: result.body);
    expect(jsonDecode(result.body)['answer'], 'Answer');
    final request = calls.single.body;
    expect(request['tools'], isNull);
    expect(request['messages'], hasLength(2));
    expect(jsonDecode(request['messages'].last['content']),
        {'body': method, 'request': sample});
    probeReply = '{"choices":[{"message":{"content":"<think>private"}}]}';
    expect((await attempt()).statusCode, 502);
  });

  test(
      'all eight reading methods load their exact procedure only when selected',
      () async {
    await configure(providerData());
    Future<http.Response> send(String sid, String selection) async {
      final question = {
        'role': 'user',
        'id': 'q',
        'content': 'Read the example.'
      };
      final session = await http.put(base.resolve('/api/ai/sessions/$sid'),
          headers: headers,
          body: jsonEncode({
            'title': 'Test',
            'messages': [question]
          }));
      expect(session.statusCode, 200, reason: session.body);
      return http.post(base.resolve('/api/ai/chat/stream'),
          headers: headers,
          body: jsonEncode({
            'sessionId': sid,
            'revision': jsonDecode(session.body)['seq'],
            'messages': [question],
            'useSkills': true,
            'skillIds': [selection],
          }));
    }

    expect(ReadingSkill.values, hasLength(8));
    for (final skill in ReadingSkill.values) {
      calls.clear();
      requestedSkill = skill.name;
      final reply = await send('method-${skill.name}', skill.name);
      expect(reply.body, contains('event: done'), reason: reply.body);
      expect(calls, hasLength(2));
      final first = calls.first.body;
      final declaration = first['tools'].single['function'];
      expect(declaration['name'], 'load_reading_skill');
      expect(declaration['parameters']['properties']['skill']['enum'],
          [skill.name]);
      expect(jsonEncode(first), isNot(contains('Self-check:')));
      final result = jsonDecode(calls.last.body['messages'].last['content']);
      expect(result['method'], skill.procedure);
      expect(result['skill'], skill.name);
      expect(reply.body, isNot(contains('Self-check:')));
      expect(reply.body, contains('"skill":"${skill.name}"'));
    }
    calls.clear();
    requestedSkill = 'terms';
    final outside = await send('out-of-scope', 'inspection');
    expect(outside.body, isNot(contains('event: error')));
    expect(outside.body, contains('"status":"skipped"'));
    expect(outside.body, contains('"code":"tool_scope"'));
    expect(outside.body, contains('event: done'));
    expect(outside.body, contains('event: delta'));
    expect(calls, hasLength(2));
    expect(
        calls.first.body['tools'].single['function']['parameters']['properties']
            ['skill']['enum'],
        ['inspection']);
    expect(calls.last.body['tools'], calls.first.body['tools']);
    final skip = jsonDecode(calls.last.body['messages'].last['content']);
    expect(skip['status'], 'skipped');
    expect(skip['code'], 'tool_scope');
    expect(skip.containsKey('method'), isFalse);
    for (final call in calls) {
      expect(jsonEncode(call.body), isNot(contains(ReadingSkill.terms.procedure)));
    }
    expect(outside.body, isNot(contains(ReadingSkill.terms.procedure)));
    final sessions = jsonDecode((await http.get(base.resolve('/api/ai/sessions'),
            headers: headers)).body)['sessions'] as List;
    final retained = sessions.singleWhere((item) => item['id'] == 'out-of-scope');
    expect(retained['messages'].length, 2);
    expect(retained['messages'].last['content'], 'Finished');
    expect(retained['messages'].last['toolSteps'].single['code'], 'tool_scope');
    expect(jsonEncode(retained), isNot(contains(ReadingSkill.terms.procedure)));
  });

  test(
      'automatic legacy value, explicit 2048, omitted fields and reset stay distinct',
      () async {
    await configure({...providerData(), 'maxTokens': 2048, 'temperature': 0});
    expect(config.resolveAiProvider()!['maxTokens'], 2048);
    final old = config.loadRawConfig();
    old['ai']['providers'].single.remove('maxTokensExplicit');
    app.db.setPrivateServiceConfig(config.vault.seal(old));
    expect(config.loadMaskedConfig()['ai']['providers'].single['maxTokens'],
        isNull);
    expect((await request('default')).statusCode, 200);
    expect(calls.single.body.containsKey('max_tokens'), isFalse);
    expect(calls.single.body['temperature'], 0);
    await configure({...providerData(), 'maxTokens': 2048});
    final view = await configure(providerData());
    final provider = view['ai']['providers'].single;
    expect(provider['maxTokens'], 2048);
    expect(provider['maxTokensExplicit'], true);
    expect(provider['temperature'], 0);
    await configure({...providerData(), 'maxTokens': null});
    expect(config.resolveAiProvider()!['maxTokens'], isNull);
    final before = config.revision;
    for (final change in [
      {'temperature': -0.01},
      {'temperature': 2.01},
      {'temperature': '1'},
      {'maxTokens': 0},
      {'maxTokens': 3.5},
      {'maxTokens': '24'},
      {'maxTokens': 9007199254740992},
      {'contextLimit': 0},
      {'contextLimit': 9007199254740992},
      {
        'modelContextLimits': {'gemini': 9007199254740992}
      },
    ]) {
      final response = await http.put(base.resolve('/api/services/config'),
          headers: headers,
          body: jsonEncode({
            'ai': {
              'providers': [
                {...providerData(), ...change}
              ]
            },
          }));
      expect(response.statusCode, 400, reason: response.body);
      expect(config.revision, before);
    }
    expect(calls, hasLength(1));
  });

  test(
      'positive safe window and output settings survive the old range boundaries',
      () async {
    await configure({
      ...providerData(),
      'maxTokens': 2500001,
      'contextLimit': 10000001,
      'modelContextLimits': {'gemini': 50, 'responses': 9007199254740991},
    });
    final selected = config.resolveAiProvider()!;
    expect(selected['maxTokens'], 2500001);
    expect(selected['contextLimit'], 10000001);
    expect(config.modelChoice('["cloud","gemini"]')!['contextLimit'], 50);
    expect(config.modelChoice('["cloud","responses"]')!['contextLimit'],
        9007199254740991);
    expect(calls, isEmpty);
  });

  test(
      'an automatic provider keeps explicit SDK output limits on all protocols',
      () async {
    await configure({...providerData(), 'maxTokens': null, 'temperature': 0});
    for (final (protocol, model, field) in [
      ('openai', 'default', 'max_tokens'),
      ('responses', 'responses', 'max_output_tokens'),
      ('anthropic', 'anthropic', 'max_tokens'),
      ('gemini', 'gemini', 'maxOutputTokens'),
    ]) {
      for (final mode in [null, 'provider', 'task']) {
        final response = await request(model, protocol: protocol, other: {
          if (mode != null) 'x-anx-output-mode': mode
        }, body: {
          if (protocol == 'gemini') ...{
            'contents': [],
            'generationConfig': {field: 3000}
          } else ...{
            'model': model,
            'messages': [],
            field: 3000
          },
        });
        expect(response.statusCode, 200, reason: response.body);
        final actual = calls.last.body;
        final settings = actual['generationConfig'] ?? actual;
        expect(settings[field], 3000);
        expect(settings['temperature'], 0);
      }
    }
    expect(calls, hasLength(12));
  });

  test('SDK window errors use the chosen model and never reach the provider',
      () async {
    await configure({...providerData(), 'maxTokens': 5000});
    for (final (mode, budget) in [
      ('provider', 3000),
      ('task', 4096),
      ('task', 12000),
      (null, 4096),
    ]) {
      final result = await request('gemini', protocol: 'gemini', other: {
        if (mode != null) 'x-anx-output-mode': mode
      }, body: {
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': 'PRIVATE'}
            ]
          }
        ],
        'generationConfig': {'maxOutputTokens': budget},
      });
      expect(result.statusCode, 400, reason: result.body);
      expect(jsonDecode(result.body)['error'], 'model_context_limit');
      expect(result.body, isNot(contains('PRIVATE')));
      expect(calls, isEmpty);
    }
    final version = config.revision;
    await configure({...providerData(), 'maxTokens': 3000});
    final stale = await request('gemini', protocol: 'gemini', version: version);
    expect(stale.statusCode, 409);
    expect(jsonDecode(stale.body)['error'], 'services_changed');
    expect(calls, isEmpty);
    final current = await request('gemini', protocol: 'gemini');
    expect(current.statusCode, 200);
    expect(calls.single.body['generationConfig']['maxOutputTokens'], 3000);
  });

  test('changing a model window cancels an already queued SDK request',
      () async {
    await configure({...providerData(), 'maxTokens': 3000}, rpm: 1);
    expect((await request('gemini', protocol: 'gemini')).statusCode, 200);
    final queued = request('gemini', protocol: 'gemini');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(calls, hasLength(1));
    await configure({
      ...providerData(),
      'maxTokens': 3000,
      'modelContextLimits': {'gemini': 2048},
    }, rpm: 1);
    final stale = await queued.timeout(const Duration(seconds: 3));
    expect(stale.statusCode, 409);
    expect(jsonDecode(stale.body)['error'], 'services_changed');
    final next = await request('gemini', protocol: 'gemini')
        .timeout(const Duration(seconds: 3));
    expect(next.statusCode, 400);
    expect(jsonDecode(next.body)['error'], 'model_context_limit');
    expect(calls, hasLength(1));
  });

  test(
      'native requests use provider generation controls while explicit task budgets survive',
      () async {
    await configure({...providerData(), 'maxTokens': 3333, 'temperature': 1.4});
    for (final (protocol, model, field, temperature, output) in [
      ('openai', 'default', 'max_tokens', 1.4, 3333),
      ('responses', 'responses', 'max_output_tokens', 1.4, 3333),
      ('anthropic', 'anthropic', 'max_tokens', 1, 3333),
      ('gemini', 'gemini', 'maxOutputTokens', 1.4, 3333),
    ]) {
      for (final mode in ['provider', 'task']) {
        final options = {
          'temperature': 0.01,
          (protocol == 'openai' ? 'max_completion_tokens' : field): 512,
        };
        final reply = await request(model, protocol: protocol, other: {
          'x-anx-output-mode': mode
        }, body: {
          if (protocol == 'gemini') ...{
            'contents': [],
            'generationConfig': {...options, 'topP': 0.8}
          } else ...{
            'model': model,
            'messages': [],
            ...options,
          },
          'tools': [
            {'name': 'tool'}
          ]
        });
        expect(reply.statusCode, 200, reason: reply.body);
        final actual = calls.last.body;
        final settings = actual['generationConfig'] ?? actual;
        expect(settings[field], mode == 'task' ? 512 : output);
        expect(settings['temperature'], temperature);
        expect(settings.containsKey('max_completion_tokens'), false);
        if (protocol == 'gemini') expect(settings['topP'], 0.8);
        expect(actual['tools'].single['name'], 'tool');
      }
    }
    await configure({...providerData(), 'maxTokens': 100, 'temperature': 0.65});
    for (final option in [null, 'task', 'provider']) {
      final reply = await request('default', other: {
        if (option != null) 'x-anx-output-mode': option
      }, body: {
        'model': 'default',
        'messages': [],
        'reasoning_effort': 'high',
        'max_tokens': 8192
      });
      expect(reply.statusCode, 200);
      expect(calls.last.body['max_completion_tokens'],
          option == 'provider' ? 100 : 8192);
      expect(calls.last.body.containsKey('max_tokens'), isFalse);
      expect(calls.last.body['temperature'], 0.65);
      expect(calls.last.body['reasoning_effort'], 'high');
    }
    final n = calls.length;
    for (final raw in [
      {},
      {'max_tokens': -1},
      {'max_tokens': 1, 'max_completion_tokens': 1}
    ]) {
      expect(
          (await request('default',
                  other: {'x-anx-output-mode': 'task'},
                  body: {'model': 'default', 'messages': [], ...raw}))
              .statusCode,
          400);
    }
    expect(
        (await request('default', other: {'x-anx-output-mode': 'other'}))
            .statusCode,
        400);
    expect(calls.length, n);
  });

  test('an enabled primary key stays available when extra keys are off',
      () async {
    final view = await configure({
      ...providerData(),
      'apiKeys': [
        {'id': 'off', 'key': 'mock-stopped', 'enabled': false}
      ]
    });
    final masked = view['ai']['providers'].single;
    expect(masked['available'], isTrue);
    expect(jsonEncode(view), isNot(contains('mock-')));
    final oldVersion = config.revision;
    await configure({...providerData(), 'baseUrl': '${getUrl()}/changed'});
    final result = await http.post(base.resolve('/api/services/test-ai'),
        headers: headers,
        body: jsonEncode({'revision': oldVersion, 'providerId': 'cloud'}));
    expect(result.statusCode, 409);
    expect(calls, isEmpty);
  });

  test(
      'each SDK is limited to configured model, version, path and server credentials',
      () async {
    final view = await configure(providerData());
    expect(view['revision'], config.revision);
    expect(jsonEncode(view), isNot(contains('mock-')));
    expect(view['translate']['effectiveModel'], 'responses');
    expect(view['translate']['effectiveProtocol'], 'responses');
    expect(config.forScene('translate')!['contextLimit'], 16384);
    expect(config.resolveAiProvider()!['contextLimit'], 65536);
    expect(config.modelChoice('["cloud","gemini"]')!['contextLimit'], 4096);
    for (final (protocol, model, end) in [
      ('openai', 'default', '/v1/chat/completions'),
      ('openai', '自选模型', '/v1/chat/completions'),
      ('responses', 'responses', '/v1/responses'),
      ('anthropic', 'anthropic', '/v1/messages'),
      ('gemini', 'gemini', '/v1/models/gemini:generateContent'),
    ]) {
      for (final live in [false, true]) {
        final resp = await request(model,
            protocol: protocol,
            live: live,
            affinity: 'a' * 64,
            other: {'cookie': 'unused=bad', 'x-api-key': 'ignored'});
        expect(resp.statusCode, 200, reason: resp.body);
        expect(resp.body, live ? 'data: ok\n\n' : '{"ok":true}');
        expect(
            calls.last.path,
            live && protocol == 'gemini'
                ? '/v1/models/gemini:streamGenerateContent?alt=sse'
                : end);
        expect(
            calls.last.key,
            {'gemini', 'anthropic'}.contains(protocol)
                ? 'mock-primary'
                : 'Bearer mock-primary');
      }
    }
    await request('default', affinity: 'b' * 64);
    expect(calls.last.key, 'Bearer mock-secondary');
    await request('default', affinity: 'a' * 64);
    expect(calls.last.key, 'Bearer mock-primary');
    final n = calls.length;
    expect((await request('not-configured')).statusCode, 400);
    expect((await request('responses')).statusCode, 400);
    expect((await request('default', body: {'model': 'unselected'})).statusCode,
        400);
    expect((await request('default', version: 0)).statusCode, 409);
    expect((await request('default', affinity: 'raw private title')).statusCode,
        400);
    expect(
        (await request('default', other: {'authorization': 'Bearer obsolete'}))
            .statusCode,
        401);
    expect(
        (await request('default', other: {'x-anx-library': 'other'}))
            .statusCode,
        409);
    expect(
        (await http.post(base.resolve('/api/services/model/cloud'),
                headers: headers))
            .statusCode,
        409);
    expect(calls, hasLength(n));
    final search = await request('default',
        route: '/api/services/search',
        body: {
          'query': 'public',
          'max_results': 3,
          'baseUrl': 'https://ignored.invalid'
        });
    expect(calls.last.path, '/v1/search');
    expect(calls.last.key, 'Bearer mock-tavily');
    expect(calls.last.body, {'query': 'public', 'max_results': 3});
    expect(jsonDecode(search.body)['results'], hasLength(1));
    expect(search.body, isNot(contains('mock-')));
    for (final error in [401, 413, 429, 502, 307]) {
      status = error;
      final result = await request('default');
      expect(result.statusCode, error == 307 ? 502 : error);
      expect(result.body, isNot(contains('synthetic confidential')));
      expect(result.headers['location'], isNull);
    }
    expect(calls, hasLength(n + 6));
  });
  test(
      'updating the catalogue preserves keys by ID, never at another address or protocol',
      () async {
    final first = await configure(providerData());
    final old = first['revision'];
    final visible = first['ai']['providers'].single as Map<String, dynamic>;
    final second = await configure({...visible, 'primaryEnabled': false});
    expect(second['ai']['providers'].single['available'], true);
    expect((await request('default')).statusCode, 200);
    expect(calls.single.key, 'Bearer mock-secondary');
    final conflict = await http.put(base.resolve('/api/services/config'),
        headers: headers,
        body: jsonEncode({
          'revision': old,
          'ai': {'providers': []}
        }));
    expect(conflict.statusCode, 409);
    expect((await request('default', version: old)).statusCode, 409);
    for (final route in ['translate', 'tts/synthesize', 'services/search']) {
      expect(
          (await request('default', version: old, route: '/api/$route'))
              .statusCode,
          409);
    }
    await configure({
      ...visible,
      'primaryEnabled': false,
      'apiKeys': [
        {'id': 'a', 'enabled': false}
      ]
    });
    expect(config.resolveAiProvider(), null);
    expect((await request('default')).statusCode, 400);
    expect(calls, hasLength(1));
    for (final override in [
      {'baseUrl': '${getUrl()}/other'},
      {'protocol': 'responses'}
    ]) {
      await configure(providerData());
      await configure({...visible, ...override});
      final raw = config.loadRawConfig()['ai'];
      expect(jsonEncode(raw), isNot(contains('mock-')));
      expect(config.resolveAiProvider(), null);
    }
    for (final url in [
      'https://secret@invalid.example',
      'https://invalid.example/path?key=s',
      'https://example.org/#fake'
    ]) {
      await expectLater(
          configure({...visible, 'baseUrl': url}), throwsFormatException);
    }
    await expectLater(
        configure({
          ...visible,
          'modelContextLimits': {'responses': 0}
        }),
        throwsFormatException);
    await expectLater(
        configure({
          ...visible,
          'apiKeys': [
            {'id': 'a'},
            {'id': 'a'}
          ]
        }),
        throwsFormatException);
    await expectLater(
        configure({
          ...visible,
          'modelProtocols': {'default': 'unavailable'}
        }),
        throwsFormatException);
  });
  test(
      'queued requests are cancelled after revocation or a changed service, no stale dispatch',
      () async {
    await configure(providerData(), rpm: 1);
    expect((await request('default')).statusCode, 200);
    final queued = request('default');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(calls, hasLength(1));
    await configure({...providerData(), 'enabled': false}, rpm: 1);
    expect((await queued.timeout(const Duration(seconds: 3))).statusCode, 409);
    expect(calls, hasLength(1));
    expect(config.forScene('translate'), isNull);
    await configure({...providerData(), 'enabled': true}, rpm: 1);
    final device = app.db.db
        .select('SELECT device_id FROM devices')
        .first['device_id'] as String;
    final revoked = request('default');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    app.db.db.execute(
        'UPDATE devices SET revoked_at_ms=1 WHERE device_id=?', [device]);
    expect((await revoked.timeout(const Duration(seconds: 3))).statusCode, 401);
    expect(calls, hasLength(1));
  });
}
