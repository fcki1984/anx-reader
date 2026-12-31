import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show ThoughtVersions;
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
      if (hold == '503') {
        req.response.statusCode = 503;
        await req.response.close();
        return;
      }
      if (req.uri.path == '/v1/responses') {
        req.response.write(jsonEncode({
          'output': [
            {
              'type': 'message',
              'content': [
                {'type': 'output_text', 'text': 'answer-${requests.length}'}
              ]
            }
          ],
          'usage': {
            'input_tokens': 10000 + requests.length * 100,
            if (requests.length % 5 != 0)
              'input_tokens_details': {
                'cached_tokens': requests.length == 1 ? 0 : 9000
              },
          }
        }));
        await req.response.close();
        return;
      }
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
    final automatic =
        (await list()).singleWhere((item) => item['data']['sources'] != null);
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

  Future<Map<String, String>> browser(String name) async {
    final session =
        await app.auth.createWebSession(deviceName: name, userAgent: 'test');
    return {
      'cookie': app.auth
          .buildSetCookieHeader(session.sessionToken, isHttps: false)
          .split(';')
          .first,
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  }

  Future<void> preference(String key, Map data) async {
    final current = await ok('web/state', method: 'GET');
    await ok('web/state', method: 'PATCH', data: {
      'updates': [
        {
          'key': key,
          'previous': current['entries'][key],
          'value': jsonEncode(data)
        }
      ]
    });
  }

  const enabled = {'enabled': true, 'attachAll': true};
  const attach = {'memoryEnabled': true};
  test(
      'Responses rebuilds the same prefix across browsers, edits, branches and compaction',
      () async {
    headers = await browser('one');
    await ok('services/config', method: 'PUT', data: {
      'ai': {
        'providers': [
          {
            'id': 'ci',
            'model': 'main',
            'protocol': 'responses',
            'baseUrl': endpoint
          }
        ],
        'activeProviderId': 'ci'
      }
    });
    final revisions = await change(
        [for (int i = 13; i >= 2; --i) write('$i', 'private-$i.')]);
    const sid = 'prefix';
    Future<Map> snapshot() async =>
        (await ok('ai/sessions', method: 'GET'))['sessions'].single;
    Future<List> preview() async =>
        (await ok('ai/memory/preview?sessionId=$sid', method: 'GET'))['items'];
    Future<Map> ask(int round,
        {bool enabled = true, Map? summary, int? continueFrom}) async {
      final old = round == 1 ? null : await snapshot();
      final q = {
        'id': 'q-$round',
        'role': 'user',
        'content': 'question-$round'
      };
      final saved = await ok('ai/sessions/$sid', method: 'PUT', data: {
        if (old != null) 'revision': old['revision'],
        if (continueFrom != null) 'continueFrom': continueFrom,
        if (summary != null) 'contextSummary': summary,
        'messages': [...?old?['messages'] as List?, q]
      });
      final response = await call('ai/chat/stream', data: {
        'sessionId': sid,
        'revision': saved['seq'],
        'messages': [q],
        'memoryEnabled': enabled,
      });
      final text = utf8.decode(response.bodyBytes);
      expect(text, contains('event: done'), reason: text);
      final doc = await snapshot();
      expect(jsonEncode(doc), isNot(contains('private-')));
      expect(doc.containsKey('_memoryAnchors'), isFalse);
      final answer = doc['messages'].last;
      final usage = answer['usage'];
      expect(usage['inputTokens'], 10000 + round * 100);
      expect(
          usage['requests'].single['cacheReadTokens'],
          round % 5 == 0
              ? null
              : round == 1
                  ? 0
                  : 9000);
      expect(requests.last['prompt_cache_key'],
          requests.first['prompt_cache_key']);
      return answer;
    }

    await preference('auto-memory-v1', enabled);
    expect((await preview()).map((x) => x['id']),
        [for (int i = 2; i <= 13; i++) '$i']);
    for (var i = 1; i <= 5; i++) {
      if (i == 2) {
        headers = await browser('two');
        final retagged = write('2', 'private-2.', revisions['2']);
        retagged['data']['tags'] = ['new-tag'];
        revisions.addAll(await change([retagged]));
      }
      if (i == 4) {
        await change([write('1', 'newest-entry')]);
        expect((await preview()).last['id'], '1');
      }
      final answer = await ask(i);
      expect(answer['memoryCount'], i < 4 ? 12 : 13);
      final input = requests.last['input'] as List;
      expect(requests.last.containsKey('tools'), false);
      expect(requests.last['instructions'], requests.first['instructions']);
      expect(requests.last['instructions'], isNot(contains('private-')));
      for (var j = 2; j <= 13; j++) {
        expect('private-$j.'.allMatches(jsonEncode(input)), hasLength(1));
      }
      expect(jsonEncode(input), isNot(contains('new-tag')));
      if (i > 1) {
        final previous = requests[i - 2]['input'] as List;
        expect(input.take(previous.length), previous);
      }
      if (i >= 4) {
        expect(input[7]['content'], contains('newest-entry'));
        expect(input[8]['content'], 'question-4');
      }
    }
    final raw = app.db.db
        .select('SELECT payload_json FROM ai_sessions')
        .single['payload_json'];
    final anchors = jsonDecode(raw as String)['_memoryAnchors'];
    expect(anchors['2'], 'q-1');
    expect(anchors['1'], 'q-4');
    expect(raw, isNot(contains('private-')));
    expect(jsonEncode(app.db.getAiHistoryBundle()),
        isNot(contains('_memoryAnchors')));

    await preference('personal-memory-v1.2', {'paused': true});
    await change([
      write('3', 'corrected', revisions['3']),
      write('4', null, revisions['4'])
    ]);
    expect((await ask(6))['memoryCount'], 11);
    final edited = jsonEncode(requests.last['input']);
    void checkEdited(List input, {required bool paused}) {
      final expected = [
        if (!paused) 'private-2.',
        'corrected',
        for (var i = 5; i <= 13; i++) 'private-$i.',
        'newest-entry',
      ];
      const prefix = '读者记忆（参考资料）';
      final attached = [
        for (final m in input)
          if (m['content'].startsWith(prefix))
            ...jsonDecode(m['content'].substring(prefix.length)) as List
      ];
      expect(attached, unorderedEquals(expected));
    }

    checkEdited(requests.last['input'], paused: true);
    for (final id in ['2', '3', '4']) {
      expect(edited, isNot(contains('private-$id.')));
    }
    expect(requests.last['input'].first['content'], contains('corrected'));
    await preference('chat-tools-v1.$sid', {'memoryAgent': 'off'});
    expect((await ask(7, enabled: false))['memoryCount'], isNull);
    expect(jsonEncode(requests.last), isNot(contains('private-')));
    expect(jsonEncode(requests.last), isNot(contains('读者记忆（参考资料）')));
    await preference('chat-tools-v1.$sid', {'memoryAgent': 'all'});
    await preference('personal-memory-v1.2', {'paused': false});
    final before = await snapshot();
    expect(
        (await ask(8, summary: {
          'throughId': before['messages'][9]['id'],
          'text': 'summary'
        }))['memoryCount'],
        12);
    final reduced = requests.last['input'] as List;
    checkEdited(reduced, paused: false);
    expect(reduced[0]['content'], contains('private-2.'));
    expect(reduced[0]['content'], contains('newest-entry'));
    expect(reduced[1]['content'], contains('summary'));
    expect(reduced[1]['content'], contains('question-6'));
    final doc = await snapshot();
    final retry = await call('ai/chat/stream', data: {
      'sessionId': sid,
      'revision': doc['revision'],
      'retryMessageId': doc['messages'][3]['id'],
      'messages': [doc['messages'][2]],
      ...attach,
    });
    expect(retry.body, contains('event: done'),
        reason: utf8.decode(retry.bodyBytes));
    final branch = requests.last['input'] as List;
    checkEdited(branch, paused: false);
    expect(branch[0]['content'], contains('newest-entry'));
    expect(branch.last['content'], 'question-2');
    expect(jsonEncode(branch), isNot(contains('question-3')));
    expect('newest-entry'.allMatches(jsonEncode(branch)), hasLength(1));
    headers = await browser('three');
    final oldTip = (doc['messages'] as List).length - 1;
    expect((await snapshot())['leaves'], contains(oldTip));
    final original = await ok('ai/memory/preview?sessionId=$sid&tip=$oldTip',
        method: 'GET');
    expect((await ask(10, continueFrom: oldTip))['memoryCount'], 12);
    final resumed = requests.last['input'] as List;
    checkEdited(resumed, paused: false);
    expect(resumed.take(reduced.length), reduced);
    expect(jsonEncode(resumed), isNot(contains('answer-9')));
    expect(resumed.first['content'],
        '读者记忆（参考资料）${jsonEncode([for (final item in original['items']) item['text']])}');
  });

  test(
      'legacy consent never shares memory, extraction sees only the new reader statement',
      () async {
    headers = await browser('one');
    await change([write('1', 'private-memory')]);
    await preference('auto-memory-v1', {'enabled': true});
    expect((await send('legacy', 'Question', attach)).statusCode, 409);
    expect(requests, isEmpty);
    await preference('auto-memory-v1', enabled);
    final capture = {
      ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    };
    final reply = await send('save',
        '> 【Title】\n> quoted-source\n\nI prefer short examples.', capture);
    expect(reply.body, contains('"added":1'),
        reason: utf8.decode(reply.bodyBytes));
    expect(requests, hasLength(2));
    expect(jsonEncode(requests.first), contains('private-memory'));
    final encoded = jsonEncode(requests.last);
    expect(encoded, contains('I prefer short examples.'));
    for (final excluded in [
      'private-memory',
      'quoted-source',
      'saved answer'
    ]) {
      expect(encoded, isNot(contains(excluded)));
    }
    headers = await browser('two');
    await send('other', 'Question', attach);
    expect(jsonEncode(requests.last), contains('I prefer short examples.'));
    await preference('auto-memory-v1', {'enabled': false, 'attachAll': true});
    expect((await send('stale', 'Question', capture)).statusCode, 409);
    expect(requests, hasLength(3));
  });

  test('automatic additions enter only the next question, never follow-ups',
      () async {
    headers = await browser('first');
    await change([write('1', 'private-memory')]);
    await preference('auto-memory-v1', enabled);
    final target = jsonEncode([endpoint, 'openai']);
    const preferenceText = 'I prefer short examples.';
    final reply = await send('automatic', preferenceText, {
      ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': target
    });
    expect(reply.body, contains('"added":1'));
    final first = requests.first['messages'] as List;
    expect(first[1]['content'], '读者记忆（参考资料）["private-memory"]');
    expect(jsonEncode(requests.last), isNot(contains('private-memory')));
    headers = await browser('second');
    final doc = (await ok('ai/sessions', method: 'GET'))['sessions'].single;
    final q = {'id': 'second', 'role': 'user', 'content': 'Question two'};
    final saved = await ok('ai/sessions/automatic', method: 'PUT', data: {
      'revision': doc['revision'],
      'messages': [...doc['messages'], q]
    });
    final next = await call('ai/chat/stream', data: {
      'sessionId': 'automatic',
      'revision': saved['seq'],
      'messages': [q],
      ...attach
    });
    expect(next.body, contains('"memoryCount":2'));
    final sent = requests.last['messages'] as List;
    expect(sent.take(first.length), first);
    expect(sent.sublist(first.length).map((m) => m['content']), [
      'saved answer',
      '读者记忆（参考资料）["$preferenceText"]',
      'Question two'
    ]);
    final end = (await ok('ai/sessions', method: 'GET'))['sessions'].single;
    memoryReply = '["Follow-up one?", "Follow-up two?"]';
    final result = await ok('ai/turn-assistance', data: {
      'sessionId': 'automatic',
      'revision': end['revision'],
      'messageId': end['messages'].last['id'],
      'followUp': '["ci","memory"]',
      'followUpTarget': target
    });
    expect(result['suggestions'], hasLength(2));
    expect(requests, hasLength(4));
    expect(requests.last['model'], 'memory');
    expect(jsonEncode(requests.last), contains('Question two'));
    for (final text in ['private-memory', preferenceText, '读者记忆（参考资料）']) {
      expect(jsonEncode(requests.last), isNot(contains(text)));
    }
  });

  test('oversized active memory set is never silently clipped or forwarded',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', enabled);
    await ok('services/config', method: 'PUT', data: {
      'ai': {
        'providers': [
          {
            'id': 'ci',
            'model': 'main',
            'protocol': 'openai',
            'baseUrl': endpoint,
            'contextLimit': 1024
          }
        ],
        'activeProviderId': 'ci'
      }
    });
    await change([for (int i = 0; i < 12; i++) write('$i', '$i${'全量' * 170}')]);
    final result = await send('long', 'Question', attach);
    final events = utf8.decode(result.bodyBytes);
    expect(events, contains('整理记忆'));
    expect(events, contains('上下文更大的模型'));
    expect(requests, isEmpty);
  });

  for (final changeType in ['rules', 're-enable', 'model']) {
    test('a peer changing $changeType cancels only the pending extraction',
        () async {
      headers = await browser('one');
      await preference('auto-memory-v1', enabled);
      hold = 'main';
      final answer = send('extract', 'I prefer clear explanations.', {
        ...attach,
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai'])
      });
      await started.future.timeout(const Duration(seconds: 5));
      headers = await browser('two');
      if (changeType == 'rules') {
        await preference('auto-memory-v1', {...enabled, 'rules': 'Only dates.'});
      } else if (changeType == 're-enable') {
        for (final choice in ['off', 'all']) {
          await preference('chat-tools-v1.extract', {
            'memoryAgent': choice,
            'changes': {'auto_memory': 'changed-$choice'}
          });
        }
      } else {
        await ok('services/config', method: 'PUT', data: {
          'ai': {
            'activeProviderId': 'ci',
            'providers': [
              {
                'id': 'ci',
                'model': 'main',
                'models': ['main', 'other'],
                'protocol': 'openai',
                'baseUrl': endpoint,
                'apiKey': 'synthetic'
              }
            ]
          }
        });
      }
      release.complete();
      final events = utf8.decode((await answer).bodyBytes);
      expect(events, contains('event: done'), reason: events);
      expect(events, contains('"stopped":true'));
      expect(requests, hasLength(1));
      expect(await list(), isEmpty);
    });
  }

  test('turning memory off on a peer stops an in-flight extraction write',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', enabled);
    hold = 'memory';
    final answer = send('extract', 'I prefer clear explanations.', {
      ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    });
    await started.future.timeout(const Duration(seconds: 5));
    headers = await browser('two');
    await preference('chat-tools-v1.extract', {'memoryAgent': 'off'});
    release.complete();
    final events = (await answer).body;
    expect(events, contains('event: done'));
    expect(events, contains('"stopped":true'));
    expect(await list(), isEmpty);
  });

  test(
      'a failed first request keeps its original anchor before a later question',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', enabled);
    await change([write('1', 'earlier')]);
    hold = '503';
    final failed = await send('failed', 'Question', attach);
    expect(failed.body, contains('event: error'));
    final doc = (await ok('ai/sessions', method: 'GET'))['sessions'].single;
    expect(doc['messages'], hasLength(1));
    expect(jsonEncode(doc), isNot(contains('earlier')));
    hold = null;
    await change([write('2', 'later')]);
    final q = {'id': 'next', 'role': 'user', 'content': 'next question'};
    final saved = await ok('ai/sessions/failed', method: 'PUT', data: {
      'revision': doc['revision'],
      'messages': [...doc['messages'], q]
    });
    final result = await call('ai/chat/stream', data: {
      'revision': saved['seq'],
      'messages': [q],
      'sessionId': 'failed',
      ...attach
    });
    expect(result.body, contains('event: done'),
        reason: utf8.decode(result.bodyBytes));
    final input = requests.last['messages'] as List;
    expect(input.take(3), requests.first['messages']);
    expect(input[3]['content'], contains('later'));
    expect(input.last['content'], 'next question');
  });

  test(
      'enable mid-conversation excludes conflict heads and keeps earlier turns clean',
      () async {
    headers = await browser('one');
    await change([write('1', 'active'), write('2', 'older-version')]);
    await app.db.writeTxn(() {
      final concurrent = ThoughtVersions.initial(
          app.db.nextServerHlc(nodeId: 'offline-peer'),
          jsonEncode({'text': 'competing-version', 'tags': []}));
      app.db.putReadingDataRecordsInTxn(
          kind: 'memories',
          incomingRecords: {'2': concurrent.toJson()},
          sourceDevice: 'peer');
    });
    final inventory = await list();
    expect(inventory.singleWhere((m) => m['id'] == '2')['hasConflict'], true);
    expect((await send('mid', 'initial question', {})).body,
        contains('event: done'));
    final doc = (await ok('ai/sessions', method: 'GET'))['sessions'].single;
    await preference('chat-tools-v1.mid', {'memoryAgent': 'all'});
    final preview = await ok('ai/memory/preview?sessionId=mid', method: 'GET');
    expect(preview['items'], [
      {'id': '1', 'text': 'active'}
    ]);
    final q = {'id': 'next', 'role': 'user', 'content': 'next question'};
    final saved = await ok('ai/sessions/mid', method: 'PUT', data: {
      'revision': doc['revision'],
      'messages': [...doc['messages'], q]
    });
    final result = await call('ai/chat/stream', data: {
      'revision': saved['seq'],
      'messages': [q],
      'sessionId': 'mid',
      ...attach
    });
    expect(result.body, contains('event: done'),
        reason: utf8.decode(result.bodyBytes));
    final input = requests.last['messages'] as List;
    expect(input[1]['content'], 'initial question');
    expect(input[2]['content'], 'saved answer');
    expect(input[3]['content'], contains('active'));
    expect(input[4]['content'], 'next question');
    expect(jsonEncode(input), isNot(contains('-version')));
  });

  test('atomic submission persists count only on dispatch and does not replay memories', () async {
    headers = await browser('one');
    await change([write('1', 'first-private')]);
    Future<Map> atomic(String sid, {bool replay = false}) async {
      final q = {'id': 'q', 'role': 'user', 'content': 'Question'};
      final body = {
        'submissionId': 'memory-submission-$sid',
        'sessionId': sid,
        'sessionWrite': {'id': sid, 'messages': [q]},
        'initialTools': '{"memoryAgent":"all"}',
        'messages': [q],
        ...attach,
      };
      final result = await call('ai/chat/stream', data: body);
      expect(result.statusCode, 200, reason: result.body);
      if (replay) {
        headers = await browser('two');
        expect((await call('ai/chat/stream', data: body)).statusCode, 200);
      }
      final row = (await ok('ai/turns?submissionId=memory-submission-$sid',
          method: 'GET'))['turns'].single;
      expect(jsonEncode(row), isNot(contains('first-private')));
      return row;
    }
    final success = await atomic('ok', replay: true);
    expect(success['status'], 'done');
    expect(success['memoryCount'], 1);
    expect(success['session']['messages'].last['memoryCount'], 1);
    expect(jsonEncode(requests.single), contains('first-private'));
    await ok('services/config', method: 'PUT', data: {
      'ai': {
        'providers': [
          {
            'id': 'ci', 'model': 'main', 'protocol': 'openai',
            'baseUrl': endpoint, 'contextLimit': 1024
          }
        ],
        'activeProviderId': 'ci'
      }
    });
    await change([for (int i = 2; i < 12; i++) write('$i', '$i${'全量' * 170}')]);
    final failed = await atomic('too-long');
    expect(failed['status'], 'failed');
    expect(failed['error']['code'], 'model_context_limit');
    expect(failed.containsKey('memoryCount'), false);
    expect(requests, hasLength(1));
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
  test(
      'automatic provenance is cloud-persisted after the web response disconnects',
      () async {
    hold = 'memory';
    final messages = [
      {
        'role': 'user',
        'id': 'question-disconnect',
        'content': 'I prefer concise explanations.'
      }
    ];
    final turn = await ok('ai/sessions/disconnected',
        method: 'PUT', data: {'messages': messages});
    final request = http.Request(
        'POST', Uri.parse('http://127.0.0.1:${server.port}/api/ai/chat/stream'))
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
        expect(sent, contains('Read carefully $label'));
        for (final text in ['selected-global', 'selected-book', 'unrelated-memory']) {
          expect(text.allMatches(sent), hasLength(1));
        }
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
      expect(jsonEncode(requests.first), isNot(contains('secret-two')));
      expect(jsonEncode(requests[1]), contains('secret-two'));
      expect(jsonEncode(requests.last), isNot(contains('secret-two')));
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
      final automatic =
          stored.singleWhere((r) => r['data']['text'] == preference);
      expect(automatic['data'],
          {'text': preference, 'tags': [], 'sources': source});
      for (final text in ['secret-one', 'secret-two']) {
        final manual = stored.singleWhere((r) => r['data']['text'] == text);
        expect((manual['data'] as Map).keys, unorderedEquals(['tags', 'text']));
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
