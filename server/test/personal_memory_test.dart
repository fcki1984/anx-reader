import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server, model;
  late Map<String, String> headers;
  final requests = <Map>[];
  String? hold;
  late Completer<void> started, release;
  late String memoryReply;
  late String endpoint;
  Future<http.Response> call(String path,
      {Object? data, String method = 'POST', Map<String, String>? auth}) async {
    final req = http.Request(
        method, Uri.parse('http://127.0.0.1:${server.port}/api/$path'))
      ..headers.addAll(auth ?? headers);
    if (data != null) req.body = jsonEncode(data);
    return http.Response.fromStream(await req.send());
  }

  Future<Json> ok(String path, {Object? data, String method = 'POST'}) async {
    final res = await call(path, data: data, method: method);
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(utf8.decode(res.bodyBytes));
  }

  const route = 'reading-data/memories/change';
  Future<List> list() async =>
      (await ok('reading-data/memories', method: 'GET'))['items'];
  Map write(String id, String? text, [String? version]) => {
        'id': id,
        'data': text == null
            ? null
            : {
                'text': text,
                'tags': ['local']
              },
        if (version != null) 'revision': version
      };
  Future<Map> change(List edits) async =>
      (await ok(route, data: {'writes': edits}))['revisions'];
  setUp(() async {
    requests.clear();
    hold = null;
    started = Completer<void>();
    release = Completer<void>();
    memoryReply = '{"selected":[0]}';
    dir = await Directory.systemTemp.createTemp('memory-check-');
    app = AnxCloudApp(dataDir: dir.path);
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json'
    };
    model = await HttpServer.bind('127.0.0.1', 0);
    endpoint = 'http://127.0.0.1:${model.port}/v1';
    model.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      requests.add(body);
      if (body['model'] == hold) {
        started.complete();
        await release.future;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'choices': [
          {
            'message': {
              'content':
                  body['model'] == 'memory' ? memoryReply : 'saved answer'
            }
          }
        ],
        'usage': {'prompt_tokens': 19, 'completion_tokens': 2}
      }));
      await req.response.close();
    });
    await ok('services/config', method: 'PUT', data: {
      'ai': {
        'activeProviderId': 'ci',
        'providers': [
          {
            'id': 'ci',
            'model': 'main',
            'models': ['main', 'memory'],
            'protocol': 'openai',
            'baseUrl': endpoint,
            'apiKey': 'synthetic'
          }
        ]
      }
    });
  });
  tearDown(() async {
    if (!release.isCompleted) release.complete();
    await model.close(force: true);
    await server.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  test(
      'merge, edit and undo use exact versions, including deletions, and reject partial writes',
      () async {
    final initial = await change([write('1', 'first'), write('2', 'second')]);
    final merge = [
      write('3', 'merged'),
      write('1', null, initial['1']),
      write('2', null, initial['2'])
    ];
    Future<int> attempt(List edits) async =>
        (await call(route, data: {'writes': edits})).statusCode;
    expect(await attempt([...merge, write('1', 'duplicate')]), 400);
    expect(await attempt([...merge, write('4', 'x', 'stale')]), 409);
    expect(
        await attempt([
          {
            'id': '3',
            'data': {'text': 'secret', 'tags': [], 'source': 'local'}
          }
        ]),
        400);
    expect(await list(), hasLength(2));
    final merged = await change(merge);
    expect((await list()).single['data']['text'], 'merged');
    expect(await attempt(merge), 409);
    final edited = await change([write('3', 'edited', merged['3'])]);
    final undo = [
      write('1', 'first', merged['1']),
      write('2', 'second', merged['2']),
      write('3', null, edited['3'])
    ];
    expect(
        await attempt([...undo.take(2), write('3', null, merged['3'])]), 409);
    expect((await list()).single['data']['text'], 'edited');
    await change(undo);
    expect((await list()).map((m) => m['data']['text']),
        unorderedEquals(['first', 'second']));
    expect(await attempt(undo), 409);
    expect(
        (await call(route,
                auth: {...headers, 'x-anx-generation': 'old'},
                data: {'writes': merge}))
            .statusCode,
        409);
    expect(
        (await call(route, auth: {}, data: {'writes': merge})).statusCode, 401);
    expect(requests, isEmpty);
  });
  test('cloud source survives edits from clients that do not know provenance',
      () async {
    final revisions = await change([
      {
        'id': '91',
        'data': {
          'text': 'I prefer concise explanations.',
          'tags': [],
          'sources': [
            {'sessionId': 'source-session', 'messageId': 'question-91'}
          ]
        }
      }
    ]);
    await change([
      {
        'id': '91',
        'revision': revisions['91'],
        'data': {
          'text': 'I prefer concise explanations with examples.',
          'tags': []
        }
      }
    ]);
    expect((await list()).single['data']['sources'], [
      {'sessionId': 'source-session', 'messageId': 'question-91'}
    ]);
    final invalid = await call(route, data: {
      'writes': [
        {
          'id': '92',
          'data': {
            'text': 'Invalid source',
            'tags': [],
            'sources': [
              {'sessionId': '', 'messageId': 'q'}
            ]
          }
        }
      ]
    });
    expect(invalid.statusCode, 400);
  });
  test(
      'proposal merge returns local undo revisions without copying original texts into the reply',
      () async {
    await change([write('1', 'secret-one'), write('2', 'secret-two')]);
    final tools = <String, ReaderTool>{}, proposals = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: 'proposal',
        grants: {'personal_memory'},
        memoryIds: {'1', '2'},
        proposals: proposals);
    await tools['personal_memory']!.invoke({
      'action': 'merge',
      'ids': ['2', '1'],
      'text': 'merged'
    });
    final saved = await ok('ai/sessions/proposal', method: 'PUT', data: {
      'messages': [
        {'role': 'user', 'id': 'q', 'content': 'merge'}
      ]
    });
    final row = app.db.db
        .select(
            "SELECT payload_json FROM ai_sessions WHERE session_id='proposal'")
        .single;
    final session = jsonDecode(row['payload_json'] as String) as Map;
    session['_webMeta'] = [
      {'id': 'q', 'proposals': proposals}
    ];
    app.db.db.execute(
        "UPDATE ai_sessions SET payload_json=? WHERE session_id='proposal'",
        [jsonEncode(session)]);
    final response = await ok('ai/proposals', data: {
      'sessionId': 'proposal',
      'revision': saved['seq'],
      'proposalId': proposals.single['id'],
      'state': 'applied',
      'grant': 'personal_memory'
    });
    expect(jsonEncode(response), isNot(contains('secret-')));
    expect(response['memoryTarget'], '2');
    final revisions = response['memoryRevisions'];
    await change([
      write('1', 'secret-one', revisions['1']),
      write('2', 'secret-two', revisions['2'])
    ]);
    expect(await list(), hasLength(2));
  });
  Future<http.Response> send(String sid, String text, Map options) async {
    final messages = [
      {'role': 'user', 'id': 'q', 'content': text}
    ];
    final turn = await ok('ai/sessions/$sid',
        method: 'PUT', data: {'messages': messages});
    return call('ai/chat/stream', data: {
      'sessionId': sid,
      'revision': turn['seq'],
      'messages': messages,
      ...options
    });
  }

  test(
      'only authorized model sees candidate sentences and custom rule, no library, stale destination or opt-out',
      () async {
    await change([write('1', 'secret-one'), write('2', 'secret-two')]);
    final options = {
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai']),
      'memoryEffort': 'low',
      'memoryRules': 'Only keep preferences.'
    };
    const text = 'I prefer short examples.';
    final main = await send('ordinary', text, {});
    expect(main.body, contains('event: done'));
    expect(requests, hasLength(1));
    expect(jsonEncode(requests), isNot(contains('secret-')));
    final stale = await send(
        'stale', text, {...options, 'memoryTarget': '["wrong","openai"]'});
    expect(stale.statusCode, 409);
    expect(requests, hasLength(1));
    final response = await send('auto', text, options);
    expect(response.body, contains('event: memory'), reason: response.body);
    expect(response.body, contains('"added":1'));
    expect(response.body, contains('"inputTokens":19'));
    expect(requests, hasLength(3));
    expect(requests.last['model'], 'memory');
    expect(jsonEncode(requests.last), contains('Only keep preferences.'));
    expect(jsonEncode(requests.last), contains('up to three zero-based'));
    expect(jsonEncode(requests.last), isNot(contains('secret-')));
    expect(jsonEncode(requests.last), isNot(contains('saved answer')));
    expect(jsonEncode(requests[1]), isNot(contains('Only keep preferences.')));
    expect(await list(), hasLength(3));
    final automatic = (await list())
        .singleWhere((item) => item['data']['sources'] != null);
    expect(automatic['data']['sources'], [
      {'sessionId': 'auto', 'messageId': 'q'}
    ]);
    await send('skip', 'Do not remember this.', options);
    await send('selected', text, {...options, 'selectedText': 'quotation'});
    await send('included', text, {
      ...options,
      'memory': {'id': '1', 'text': 'secret-one'}
    });
    expect(requests, hasLength(6));
    expect(jsonEncode(requests.last), contains('secret-one'));
    expect(jsonEncode(requests.last), isNot(contains('secret-two')));
    expect(await list(), hasLength(3));
  });

  for (final stage in ['main', 'memory']) {
    test(
        'cancel local memory during $stage keeps the answer without writing a memory',
        () async {
      hold = stage;
      final response = send('inflight', 'I prefer concise explanations.', {
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai'])
      });
      await started.future.timeout(const Duration(seconds: 5));
      await ok('ai/memory/stop');
      release.complete();
      final events = (await response).body;
      expect(events, contains('event: done'));
      expect(events, contains('saved answer'));
      expect(events, contains('"stopped":true'));
      expect(await list(), isEmpty);
      expect(requests, hasLength(stage == 'main' ? 1 : 2));
    });
  }
  test('another device cannot interrupt a pending extraction', () async {
    final other =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    hold = 'main';
    final response = send('other', 'I prefer concise explanations.', {
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    });
    await started.future.timeout(const Duration(seconds: 5));
    final result = await call('ai/memory/stop',
        auth: {...headers, 'authorization': 'Bearer ${other.token}'});
    expect(result.statusCode, 200);
    release.complete();
    expect((await response).body, contains('"added":1'));
    expect(await list(), hasLength(1));
  });
  test('automatic provenance is cloud-persisted after the web response disconnects', () async {
    hold = 'memory';
    final messages = [
      {'role': 'user', 'id': 'question-disconnect', 'content': 'I prefer concise explanations.'}
    ];
    final turn = await ok('ai/sessions/disconnected', method: 'PUT', data: {'messages': messages});
    final request = http.Request('POST', Uri.parse('http://127.0.0.1:${server.port}/api/ai/chat/stream'))
      ..headers.addAll(headers)
      ..body = jsonEncode({
        'sessionId': 'disconnected',
        'revision': turn['seq'],
        'messages': messages,
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai'])
      });
    final client = http.Client();
    final response = await client.send(request);
    final subscription = response.stream.listen((_) {});
    await started.future.timeout(const Duration(seconds: 5));
    await subscription.cancel();
    client.close();
    release.complete();
    List items = [];
    for (var attempt = 0; attempt < 50; attempt++) {
      items = await list();
      if (items.isNotEmpty) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(items, hasLength(1));
    expect(items.single['data']['sources'], [
      {'sessionId': 'disconnected', 'messageId': 'question-disconnect'}
    ]);
  });
  test(
      'bad extraction leaves answer intact and repeated sentences do not duplicate records',
      () async {
    final options = {
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    };
    memoryReply = '{"selected":[-1,8]}';
    final response = await send('invalid', 'I prefer examples.', options);
    expect(response.body, contains('"invalid":true'));
    expect(response.body, contains('event: done'));
    expect(await list(), isEmpty);
    memoryReply = '{"selected":[0,1,2,3]}';
    const text =
        'I prefer examples. I like diagrams. I prefer analogies. I enjoy comparisons.';
    expect((await send('first', text, options)).body, contains('"added":3'));
    expect((await send('again', text, options)).body, contains('"added":0'));
    expect(await list(), hasLength(3));
  });
  Future<String> browserSession() async => (await app.auth.createWebSession(
          deviceName: 'Memory test', userAgent: 'synthetic browser'))
      .sessionToken;

  if (Platform.environment['ANX_ROLE_CHECK'] case final String script) {
    test(
        'global and book roles and memory receipts stay with the submitted turn',
        () async {
      final result = await Process.run('node', [
        script
      ], environment: {
        'MEMORY_TEST_ORIGIN': 'http://127.0.0.1:${server.port}',
        'MEMORY_TEST_SESSION': await browserSession(),
      });
      print(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(requests, hasLength(2));
      for (final (index, label) in ['global', 'book'].indexed) {
        final sent = jsonEncode(requests[index]);
        expect(sent, contains('selected-$label'));
        expect(sent, contains('Read carefully $label'));
        expect(sent,
            isNot(contains(index == 0 ? 'selected-book' : 'selected-global')));
        expect(sent, isNot(contains('unrelated-memory')));
        expect(sent, isNot(contains('unsubmitted-draft')));
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
  if (Platform.environment['ANX_MEMORY_CHECK'] case final String script) {
    test(
        'browser manages private records and sends only the selected automatic route',
        () async {
      await ok('services/config', method: 'PUT', data: {
        'ai': {
          'taskDefaults': {
            'memory': {'id': 'ci', 'model': 'memory', 'effort': 'low'}
          }
        }
      });
      final result = await Process.run('node', [
        script
      ], environment: {
        'MEMORY_TEST_ORIGIN': 'http://127.0.0.1:${server.port}',
        'MEMORY_PEER_SESSION': await browserSession(),
        'MEMORY_TEST_SESSION': await browserSession(),
      });
      print(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      expect(requests, hasLength(3));
      expect(jsonEncode(requests.first), contains('secret-two'));
      expect(
          jsonEncode(requests.skip(1).toList()), isNot(contains('secret-two')));
      expect(requests.last['model'], 'memory');
      expect(jsonEncode(requests.last),
          contains('Save only durable preferences.'));
      for (final private in [
        'private-origin',
        'another-origin',
        'secret-one',
        'discard-one',
        'discard-two',
        'edited-joint'
      ]) {
        expect(jsonEncode(requests), isNot(contains(private)));
      }
      final stored = await list();
      expect(stored, hasLength(3));
      const preference = 'I prefer short examples.';
      final sessions =
          (await ok('ai/sessions', method: 'GET'))['sessions'] as List;
      final source = [
        for (final session in sessions)
          for (final message in session['messages'])
            if (message['role'] == 'user' && message['content'] == preference)
              {'sessionId': session['id'], 'messageId': message['id']}
      ];
      expect(source, hasLength(1));
      final automatic = stored.singleWhere((r) => r['data']['text'] == preference);
      expect(automatic['data'], {'text': preference, 'tags': [], 'sources': source});
      for (final text in ['secret-one', 'secret-two']) {
        final manual = stored.singleWhere((r) => r['data']['text'] == text);
        expect((manual['data'] as Map).keys, unorderedEquals(['tags', 'text']));
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
