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

import 'memory_model_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server, model;
  late Map<String, String> headers;
  final requests = <Map>[];
  String? hold;
  final memoryDelays = <Completer<void>>[];
  late Completer<void> started, release;
  String? memoryReply, comparisonReply;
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
    memoryDelays.clear();
    hold = null;
    started = Completer<void>();
    release = Completer<void>();
    memoryReply = comparisonReply = null;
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
      if (body['model'] == 'memory' && memoryDelays.isNotEmpty) {
        await memoryDelays.removeAt(0).future;
      }
      if (body['model'] == hold && !started.isCompleted) {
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
      final messages = body['messages'] as List;
      final instruction = messages.first['content'] as String;
      String answer = 'saved answer';
      if (instruction.contains('only writable evidence')) {
        final data = jsonDecode(messages.last['content']);
        answer = memoryReply ??
            fixtureExtraction(data['sentences'], memories: data['memories']);
      } else if (instruction.contains('Review the supplied reader facts')) {
        answer = comparisonReply ??
            fixtureComparison(jsonDecode(messages.last['content']));
      } else if (body['model'] == 'memory' && memoryReply != null) {
        answer = memoryReply!;
      }
      req.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': answer}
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
    expect(stale.body, contains('event: done'));
    expect(requests.map((r) => r['model']), ['main', 'main']);
    requests.removeLast();
    final response = await send('auto', text, options);
    expect(response.body, contains('event: memory'), reason: response.body);
    expect(response.body, contains('"added":1'));
    expect(response.body, contains('"inputTokens":19'));
    expect(requests, hasLength(3));
    expect(requests.last['model'], 'memory');
    expect(jsonEncode(requests.last), contains('Only keep preferences.'));
    expect(jsonEncode(requests.last), contains('only writable evidence'));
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
    expect(requests, hasLength(7));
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

  const enabled = {'enabled': true, 'attachAll': true, 'scope': 'global'};
  const disabled = {'enabled': false, 'attachAll': true, 'scope': 'global'};
  Map extraction() => {
        'route': jsonEncode(['ci', 'memory', endpoint, 'openai'])
      };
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
      expect(requests.last, isNot(contains('instructions')));
      expect(input.first, requests.first['input'].first);
      expect(input.first['role'], 'developer');
      expect(input.first['content'], isNot(contains('private-')));
      for (var j = 2; j <= 13; j++) {
        expect('private-$j.'.allMatches(jsonEncode(input)), hasLength(1));
      }
      expect(jsonEncode(input), isNot(contains('new-tag')));
      if (i > 1) {
        final previous = requests[i - 2]['input'] as List;
        expect(input.take(previous.length), previous);
      }
      if (i >= 4) {
        expect(input[8]['content'], contains('newest-entry'));
        expect(input[9]['content'], 'question-4');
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
    expect(requests.last['input'][1]['content'], contains('corrected'));
    await preference('auto-memory-v1', disabled);
    expect((await ask(7, enabled: false))['memoryCount'], isNull);
    expect(jsonEncode(requests.last), isNot(contains('private-')));
    expect(jsonEncode(requests.last), isNot(contains('读者记忆（参考资料）')));
    await preference('auto-memory-v1', enabled);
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
    expect(reduced[1]['content'], contains('private-2.'));
    expect(reduced[1]['content'], contains('newest-entry'));
    expect(reduced[2]['content'], contains('summary'));
    expect(reduced[2]['content'], contains('question-6'));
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
    expect(branch[1]['content'], contains('newest-entry'));
    expect(branch.last['content'], 'question-2');
    expect(jsonEncode(branch), isNot(contains('question-3')));
    expect('newest-entry'.allMatches(jsonEncode(branch)), hasLength(1));
    headers = await browser('three');
    final oldTip = (doc['messages'] as List).length - 1;
    expect((await snapshot())['leaves'], contains(oldTip));
    final original =
        await ok('ai/memory/preview?sessionId=$sid&tip=$oldTip', method: 'GET');
    expect((await ask(10, continueFrom: oldTip))['memoryCount'], 12);
    final resumed = requests.last['input'] as List;
    checkEdited(resumed, paused: false);
    expect(resumed.take(reduced.length), reduced);
    expect(jsonEncode(resumed), isNot(contains('answer-9')));
    expect(
        resumed[1]['content'],
        '读者记忆（参考资料）${jsonEncode([
              for (final item in original['items']) item['text']
            ])}');
  });

  test(
      'legacy consent never shares memory, extraction sees only the new reader statement',
      () async {
    headers = await browser('one');
    await change([write('1', 'private-memory')]);
    await preference('auto-memory-v1', {'enabled': true});
    expect((await send('legacy', 'Question', attach)).statusCode, 409);
    expect(requests, isEmpty);
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    final capture = {
      ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    };
    final reply = await send('save',
        '> 【Title】\n> quoted-source\n\nI prefer short examples.', capture);
    expect(reply.body, contains('"added":1'),
        reason: utf8.decode(reply.bodyBytes));
    expect(requests.map((r) => r['model']), ['main', 'memory', 'main']);
    expect(jsonEncode(requests.first), contains('private-memory'));
    expect(jsonEncode(requests.last), contains('private-memory'));
    expect(jsonEncode(requests.last), isNot(contains('saved answer')));
    expect(jsonEncode(requests.last), isNot(contains('quoted-source')));
    final encoded = jsonEncode(requests[1]);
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
    expect(requests, hasLength(4));
  });

  test('a legacy refusal lasts until the global switch is explicitly changed',
      () async {
    headers = await browser('old');
    await change([write('1', 'do-not-share')]);
    final q = {'id': 'q', 'role': 'user', 'content': 'I prefer lists.'};
    final saved = await ok('ai/sessions/existing', method: 'PUT', data: {
      'messages': [q]
    });
    final turn = {
      'sessionId': 'existing',
      'revision': saved['seq'],
      'messages': [q],
    };
    final capture = {
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai']),
    };
    Future<List> preview() async =>
        (await ok('ai/memory/preview?sessionId=existing',
            method: 'GET'))['items'];
    var attempts = 0;
    Future<void> denied(Map opts) async {
      if (opts['memoryAgent'] != null) {
        final id = 'refusal-${attempts++}';
        final session = await ok('ai/sessions/$id', method: 'PUT', data: {
          'messages': [q]
        });
        await preference('chat-tools-v1.$id', {'memoryAgent': 'off'});
        final r = await call('ai/chat/stream', data: {
          ...turn,
          ...opts,
          'sessionId': id,
          'revision': session['seq']
        });
        expect(r.body, contains('event: done'));
        expect(r.body, contains('"skipped":true'));
        expect(requests.map((r) => r['model']), ['main']);
        expect(jsonEncode(requests), isNot(contains('do-not-share')));
        requests.clear();
        return;
      }
      final r = await call('ai/chat/stream', data: {...turn, ...opts});
      expect(r.statusCode, 409, reason: r.body);
      expect(requests, isEmpty);
    }

    await preference('chat-tools-v1.existing', {'memoryAgent': 'all'});
    await preference('auto-memory-v1', {'enabled': false, ...extraction()});
    expect(await preview(), isEmpty);
    await denied(attach);
    await denied(capture);
    await denied({
      'memory': {'id': '1', 'text': 'do-not-share'}
    });
    await preference('chat-tools-v1.existing', {'memoryAgent': 'off'});
    final previous = {'enabled': true, 'attachAll': true, ...extraction()};
    await preference('auto-memory-v1', previous);
    headers = await browser('new');
    final stale = await call('web/state', method: 'PATCH', data: {
      'updates': [
        {
          'key': 'chat-tools-v1.existing',
          'previous': '{"memoryAgent":"off"}',
          'value': '{"search_notes":true}'
        }
      ]
    });
    expect(stale.statusCode, 409);
    expect(await preview(), isEmpty);
    await denied(attach);
    await denied(capture);
    final rulesOnly = await call('web/state', method: 'PATCH', data: {
      'updates': [
        {
          'key': 'auto-memory-v1',
          'previous': jsonEncode(previous),
          'value': jsonEncode(
              {...previous, 'scope': 'global', 'rules': 'Only dates.'})
        }
      ]
    });
    expect(rulesOnly.statusCode, 409);
    await preference('auto-memory-v1', {...previous, 'rules': 'Only dates.'});
    await denied(attach);
    await denied({...capture, 'memoryRules': 'Only dates.'});
    // Other sessions immediately follow a previous global opt-in.
    final fresh = await ok('ai/memory/preview', method: 'GET');
    expect(fresh['items'], hasLength(1));
    await preference('auto-memory-v1', disabled);
    await preference('auto-memory-v1', enabled);
    expect(await preview(), hasLength(1));
    final result = await call('ai/chat/stream', data: {...turn, ...attach});
    expect(result.body, contains('"memoryCount":1'));
    expect(
        'do-not-share'.allMatches(jsonEncode(requests.single)), hasLength(1));
  });

  test('an old global extraction grant has no attachment or agent override',
      () async {
    headers = await browser('one');
    await change([write('1', 'not-an-extraction-candidate')]);
    await preference('auto-memory-v1', {'enabled': true, ...extraction()});
    final capture = {
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai']),
    };
    final denied = await send('wrong-agent', 'I prefer lists.',
        {...capture, 'memoryAgent': '["ci","main"]'});
    expect(denied.body, contains('event: done'));
    expect(requests, hasLength(1));
    expect(
        jsonEncode(requests), isNot(contains('not-an-extraction-candidate')));
    requests.clear();
    final result = await send('legacy', 'I prefer lists.', capture);
    expect(result.body, contains('"added":1'));
    expect(requests.map((r) => r['model']), ['main', 'memory']);
    expect(
        jsonEncode(requests), isNot(contains('not-an-extraction-candidate')));
  });

  test('no active entries produce no zero badge or memory input', () async {
    headers = await browser('one');
    await preference('auto-memory-v1', enabled);
    for (final sid in ['empty', 'all-paused']) {
      if (sid == 'all-paused') {
        await change([write('1', 'not-active')]);
        await preference('personal-memory-v1.1', {'paused': true});
      }
      final result = await send(sid, 'Question', attach);
      expect(result.body, contains('event: done'));
      expect(result.body, isNot(contains('memoryCount')));
      expect(jsonEncode(requests.last), isNot(contains('not-active')));
      expect(jsonEncode(requests.last), isNot(contains('读者记忆（参考资料）')));
    }
    final docs = await ok('ai/sessions', method: 'GET');
    expect(jsonEncode(docs), isNot(contains('memoryCount')));
  });

  Future<String> capturePreference(String sid, String text,
      {bool compare = false}) async {
    final result = await send(sid, text, {
      if (compare) ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    });
    final events = utf8.decode(result.bodyBytes);
    expect(events, contains('event: done'), reason: events);
    return events;
  }

  Future<Map> flagsFor(String id) async {
    final values = (await ok('web/state', method: 'GET'))['entries'];
    return jsonDecode(values['personal-memory-v1.$id'] ?? '{}');
  }

  test('large atomic batches and complete sources persist beyond legacy limits',
      () async {
    final sources = [
      for (var i = 0; i < 42; i++)
        {'sessionId': 's' * 310, 'messageId': '${'m' * 230}-$i'},
    ];
    final writes = [
      for (var i = 1; i <= 505; i++)
        {
          'id': '$i',
          'data': {
            'text': '${'原' * 2060}-$i',
            'tags': [],
            if (i == 1) 'sources': sources
          },
        },
    ];
    expect(utf8.encode(jsonEncode(writes)).length, greaterThan(1024 * 1024));
    final saved = await change(writes);
    expect(saved, hasLength(writes.length));
    final rows = await list();
    expect(rows, hasLength(writes.length));
    final first = rows.firstWhere((item) => item['id'] == '1');
    expect(first['data'], writes.first['data']);
    await change([for (final e in saved.entries) write(e.key, null, e.value)]);
    expect(await list(), isEmpty);
  });

  test('web merge and undo update data, all originals and pause flags together',
      () async {
    headers = await browser('one');
    final initial = await change([write('1', 'first'), write('2', 'second')]);
    await preference('personal-memory-v1.2', {'paused': true});
    final original = await list();
    final snapshots = [
      for (final m in original)
        {
          'id': m['id'],
          'local': await flagsFor(m['id']),
          'data': m['data'],
          'revision': initial[m['id']],
        },
    ];
    final writes = [
      {
        ...write('3', 'merged'),
        'previousLocal': {},
        'local': {'manual': true, 'originals': snapshots, 'paused': true},
      },
      for (final m in snapshots)
        {
          ...write(m['id'], null, m['revision']),
          'previousLocal': m['local'],
          'local': null,
        },
    ];
    await preference('personal-memory-v1.1', {'source': 'peer'});
    expect((await call(route, data: {'writes': writes})).statusCode, 409);
    expect(await list(), hasLength(2));
    expect(await flagsFor('3'), isEmpty);
    await preference('personal-memory-v1.1', {});
    final base = app.db.webRevision;
    final result = await ok(route, data: {'writes': writes});
    expect(app.db.webRevision, base + 1);
    expect((await list()).single['data']['text'], 'merged');
    final merged = await flagsFor('3');
    expect(result['locals']['3'], merged);
    expect(result['locals']['1'], isNull);
    expect(await flagsFor('2'), isEmpty);
    final restore = [
      for (final item in merged['originals'])
        {
          'id': item['id'],
          'revision': item['revision'],
          'data': item['data'],
          'local': item['local'],
          'previousLocal': {},
          'restore': true,
        },
      {
        ...write('3', null, result['revisions']['3']),
        'local': null,
        'previousLocal': merged
      },
    ];
    for (final row in restore) {
      expect(row['revision'], result['revisions'][row['id']]);
    }
    await ok(route, data: {'writes': restore});
    expect((await list()).map((m) => m['data']),
        unorderedEquals(original.map((m) => m['data'])));
    expect((await flagsFor('2'))['paused'], true);
    expect(await flagsFor('3'), isEmpty);
    expect((await call(route, data: {'writes': restore})).statusCode, 409);
  });

  test('a partial correction to one sentence must identify its old span',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    const old = '标题用中文并保留编号。';
    const next = '标题改用英文。';
    String fact(bool correction) => jsonEncode({
          'facts': [
            {
              'index': 0,
              'range': 'all',
              'topic': 'heading.language',
              'scope': 'all',
              'value': correction ? 'en' : 'zh',
              'correction': correction,
            }
          ]
        });
    String decision({String? quote}) => jsonEncode({
          'decisions': [
            {
              'index': 0,
              'memory': 0,
              'relation': 'replace',
              if (quote != null) 'replace_quote': quote,
            }
          ]
        });
    memoryReply = fact(false);
    await capturePreference('first', old, compare: true);
    final original = (await list()).single;
    memoryReply = fact(true);
    comparisonReply = decision();
    expect(await capturePreference('missing-span', next, compare: true),
        contains('"protected":1'));
    expect((await list()).single, original);
    comparisonReply = decision(quote: '标题用中文');
    expect(await capturePreference('partial', next, compare: true),
        contains('"updated":1'));
    final saved = (await list()).single;
    expect(saved['id'], original['id']);
    expect(saved['data']['text'], '标题改用英文并保留编号。');
    expect(saved['data']['sources'], [
      {'sessionId': 'first', 'messageId': 'q'},
      {'sessionId': 'partial', 'messageId': 'q'},
    ]);
    final flags = await flagsFor(saved['id']);
    await ok(route, data: {
      'writes': [
        {
          ...flags['originals'].single as Map,
          'previousLocal': flags,
          'restore': true,
        }
      ]
    });
    expect((await list()).single['data'], original['data']);
  });

  test('an unsafe correction is protected, a verified merge can be undone',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    const old = '导出用 Markdown，代码注释写中文。';
    const next = '导出改用纯文本。';
    const merged = '导出改用纯文本，代码注释写中文。';
    String fact(bool correction) => jsonEncode({
          'facts': [
            {
              'index': 0,
              'range': 'all',
              'topic': 'export.format',
              'scope': 'all',
              'value': correction ? 'plain' : 'markdown',
              'correction': correction,
            }
          ]
        });
    String decision([String? proposal]) => jsonEncode({
          'decisions': [
            {
              'index': 0,
              'memory': 0,
              'relation': 'replace',
              if (proposal != null) 'merged_content': proposal,
            }
          ]
        });
    memoryReply = fact(false);
    await capturePreference('first', old, compare: true);
    final original = (await list()).single;
    final id = original['id'];
    memoryReply = fact(true);
    comparisonReply = decision();
    expect(await capturePreference('no-merge', next, compare: true),
        contains('"protected":1'));
    comparisonReply = decision('导出改用纯文本，代码注释写法随意。');
    expect(await capturePreference('wrong-merge', next, compare: true),
        contains('"protected":1'));
    expect((await list()).single, original);
    comparisonReply = decision(merged);
    expect(await capturePreference('verified-merge', next, compare: true),
        contains('"updated":1'));
    final saved = (await list()).single;
    expect(saved['id'], id);
    expect(saved['data']['text'], merged);
    expect(saved['data']['sources'], [
      {'sessionId': 'first', 'messageId': 'q'},
      {'sessionId': 'verified-merge', 'messageId': 'q'},
    ]);
    final independent = requests.where((m) => m['model'] == 'memory').last;
    expect(jsonEncode(independent), isNot(contains('代码注释写中文')));
    final flags = await flagsFor(id);
    final previous = flags['originals'].single;
    expect(previous['data'], original['data']);
    await ok(route, data: {
      'writes': [
        {...previous as Map, 'previousLocal': flags, 'restore': true}
      ]
    });
    expect((await list()).single['data'], original['data']);
  });

  test('automatic and hand edits can be undone step by step without unpausing',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    const first = '我喜欢英文回答。';
    const second = '以后请改用中文回答。';
    const third = '以后请改用日文回答。';
    await capturePreference('first', first, compare: true);
    final start = (await list()).single;
    final id = start['id'];
    await capturePreference('second', second, compare: true);
    await capturePreference('third', third, compare: true);
    final revised = (await list()).single;
    final info = await flagsFor(id);
    expect(info['corrected'], true);
    expect(info['originals'].single['data']['text'], second);
    expect(info['originals'].single['revision'], revised['revision']);
    expect(revised['data']['sources'], hasLength(3));
    final edit = {
      ...write(id, '我的手动偏好', revised['revision']),
      'previousLocal': info,
      'local': {
        'manual': true,
        'edited': true,
        'paused': true,
        'originals': [
          {'id': id, 'data': revised['data'], 'local': info}
        ],
      },
    };
    final manual = await ok(route, data: {
      'writes': [edit]
    });
    expect((await flagsFor(id))['originals'].single['revision'],
        manual['revisions'][id]);
    Future<void> restore(String expected) async {
      final current = (await list()).single;
      final flags = await flagsFor(id);
      final previous = flags['originals'].single;
      expect(previous['revision'], current['revision']);
      final item = {
        ...previous as Map,
        'previousLocal': flags,
        'restore': true,
      };
      expect(
          (await call(route, data: {
            'writes': [
              {
                ...item,
                'data': {'text': 'fabricated', 'tags': []}
              },
            ]
          }))
              .statusCode,
          409);
      final result = await ok(route, data: {
        'writes': [item]
      });
      expect(result['locals'][id], await flagsFor(id));
      expect((await flagsFor(id))['paused'], true);
      expect((await list()).single['data']['text'], expected);
      expect(
          (await call(route, data: {
            'writes': [item]
          }))
              .statusCode,
          409);
    }

    await restore(third);
    await restore(second);
    await restore(first);
    expect((await list()).single['data'], start['data']);
    expect((await flagsFor(id))['originals'], isNull);
    await preference(
        'personal-memory-v1.$id', {...await flagsFor(id), 'paused': false});
    expect(await capturePreference('again', second, compare: true),
        contains('"updated":1'));
    expect((await list()).single['data']['sources'], hasLength(2));
  });

  test(
      'custom semantic topics survive unknown languages, long input, mixed materials and long rules',
      () async {
    const selection = '引用原句。\n「书中人」\nAPI_KEY=not-reader';
    const first = 'Réponds toujours en français.';
    final long = '原' * 9100;
    final rules = 'OK-' * 360;
    const fence = '\x60\x60\x60';
    final question = '> 【固定引文】\n> unrelated-reference\n\n「$selection」\n'
        '$first\n$fence\nprint("hidden-code")\n$fence\n'
        'https://example.test/secret?token=redacted\n$long';
    final response = await send('long-reader', question, {
      'memoryAgent': '["ci","memory"]',
      'memoryRules': rules,
      'selectedText': selection,
      'memoryTarget': jsonEncode([endpoint, 'openai']),
    });
    expect(response.body, contains('"added":2'), reason: response.body);
    expect(requests, hasLength(2));
    final sent = requests.last['messages'] as List;
    expect(sent.first['content'], contains(rules));
    expect(jsonDecode(sent.last['content']), {
      'sentences': [first, long]
    });
    expect((await list()).map((m) => m['data']['text']),
        unorderedEquals([first, long]));
  });

  test('same model compares only active text in a single extraction request',
      () async {
    headers = await browser('same');
    await change([write('1', 'visible text'), write('2', 'paused text')]);
    await preference('personal-memory-v1.1', {'source': 'private-source'});
    await preference('personal-memory-v1.2', {'paused': true});
    await preference('auto-memory-v1', {
      ...enabled,
      'route': jsonEncode(['ci', 'main', endpoint, 'openai']),
    });
    final response = await send('same', 'A long term goal.', {
      ...attach,
      'memoryAgent': '["ci","main"]',
      'memoryTarget': jsonEncode([endpoint, 'openai']),
    });
    expect(response.body, contains('"added":1'));
    expect(requests.map((r) => r['model']), ['main', 'main']);
    final comparison = jsonDecode(requests.last['messages'].last['content']);
    expect(comparison, {
      'sentences': ['A long term goal.'],
      'memories': ['visible text']
    });
    expect(jsonEncode(requests), isNot(contains('private-source')));
    expect(jsonEncode(requests), isNot(contains('paused text')));
  });

  test('invalid comparison protects all originals and leaves the answer intact',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    await change([write('8', 'manual')]);
    comparisonReply =
        '{"decisions":[{"index":0,"relation":"replace","memory":99}]}';
    final events =
        await capturePreference('bad-comparison', '以后请改用中文回答。', compare: true);
    expect(events, contains('"invalid":true'));
    expect((await list()).single['data']['text'], 'manual');
    expect(requests.map((r) => r['model']), ['main', 'memory', 'main']);
    memoryReply = '{"facts":[]}';
    await capturePreference('empty', 'Just this once.', compare: true);
    expect(requests.map((r) => r['model']),
        ['main', 'memory', 'main', 'main', 'memory']);
  });

  test('only an image question with independent text is eligible', () async {
    const picture =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';
    for (final (i, reader) in ['', '今后请先给结论。'].indexed) {
      final q = {'id': 'pic-$i', 'role': 'user', 'content': reader};
      final saved = await ok('ai/sessions/picture-$i', method: 'PUT', data: {
        'messages': [
          {...q, 'upload': picture}
        ],
      });
      final result = await call('ai/chat/stream', data: {
        'sessionId': 'picture-$i',
        'revision': saved['seq'],
        'messages': [q],
        'sendImage': true,
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai']),
      });
      expect(result.body, contains('event: done'), reason: result.body);
      if (reader.isEmpty) {
        expect(requests, hasLength(1));
        expect(await list(), isEmpty);
      } else {
        expect(requests.map((r) => r['model']), ['main', 'main', 'memory']);
        expect(jsonEncode(requests.last), isNot(contains(picture)));
        expect(jsonDecode(requests.last['messages'].last['content']), {
          'sentences': [reader]
        });
        expect((await list()).single['data']['text'], reader);
      }
    }
  });

  test('a direct rewording from the chat model cannot replace manual memory',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    final initial = await change([write('43', '书评统一标注原书语言。')]);
    comparisonReply =
        '{"decisions":[{"index":0,"relation":"replace","memory":0}]}';
    final answer =
        await capturePreference('blocked', '以后请改用中文回答。', compare: true);
    expect(answer, contains('"protectedIds":["43"]'));
    expect((await list()).single['revision'], initial['43']);
  });

  test('a rules change with live attachments cancels only the optional check',
      () async {
    headers = await browser('one');
    final settings = {...enabled, ...extraction()};
    await preference('auto-memory-v1', settings);
    await change([write('1', 'active memory')]);
    hold = 'main';
    final pending =
        capturePreference('attached', 'New reader wording.', compare: true);
    await started.future.timeout(const Duration(seconds: 5));
    headers = await browser('peer');
    await preference(
        'auto-memory-v1', {...settings, 'rules': 'A different rule.'});
    release.complete();
    final events = await pending;
    expect(events, contains('saved answer'));
    expect(events, contains('"stopped":true'));
    expect(requests, hasLength(1));
    expect((await list()).single['data']['text'], 'active memory');
  });

  test('restoring an automatic memory wins over an older extraction', () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {'enabled': true, ...extraction()});
    const first = '我喜欢英文回答。';
    await capturePreference('first', first);
    await capturePreference('second', '以后请改用中文回答。');
    final original = (await list()).single;
    final id = original['id'];
    final flags = await flagsFor(id);
    hold = 'memory';
    final answer = capturePreference('late', '以后请改用日文回答。');
    await started.future.timeout(const Duration(seconds: 5));
    headers = await browser('peer');
    await ok(route, data: {
      'writes': [
        {
          ...flags['originals'].single as Map,
          'previousLocal': flags,
          'restore': true
        },
      ]
    });
    release.complete();
    expect(await answer, contains('"protected":1'));
    expect((await list()).single['data']['text'], first);
  });

  test('an in-flight answer survives disabling automatic memory after dispatch',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    await change([write('1', 'active memory')]);
    hold = 'main';
    final pending =
        capturePreference('disabling', 'New reader wording.', compare: true);
    await started.future.timeout(const Duration(seconds: 5));
    headers = await browser('peer');
    await preference('auto-memory-v1', disabled);
    release.complete();
    final events = await pending;
    expect(events, contains('saved answer'));
    expect(events, contains('"stopped":true'));
    expect(requests, hasLength(1));
    expect((await list()).single['data']['text'], 'active memory');
  });

  test(
      'many successive automatic corrections retain every source and undo step',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', {'enabled': true, ...extraction()});
    const options = ['以后请改用英文回答。', '以后请改用中文回答。', '以后请改用日文回答。'];
    for (var i = 0; i < 24; i++) {
      final result = await capturePreference('source-$i', options[i % 3]);
      expect(result, contains(i == 0 ? '"added":1' : '"updated":1'));
    }
    final row = (await list()).single;
    expect(row['data']['sources'], [
      for (var i = 0; i < 24; i++) {'sessionId': 'source-$i', 'messageId': 'q'},
    ]);
    var flags = await flagsFor(row['id']);
    for (var i = 22; i >= 0; i--) {
      final previous = flags['originals'].single;
      expect(previous['data']['text'], options[i % 3]);
      flags = previous['local'];
    }
    expect(flags['originals'], isNull);
  });

  test('the extractor respects explicit provider output settings', () async {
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
            'apiKey': 'synthetic',
            'maxTokens': 3109,
            'temperature': 0.25,
          }
        ]
      },
    });
    final result = await capturePreference(
        'long-output', 'I prefer concise explanations.');
    expect(result, contains('"added":1'));
    expect(requests.last['max_tokens'], 3109);
    expect(requests.last['temperature'], 0.25);
  });

  test('malformed private metadata cannot leak an item or block other memories',
      () async {
    headers = await browser('one');
    await preference('auto-memory-v1', enabled);
    await change([
      write('1', 'visible'),
      write('2', 'hidden'),
      write('3', 'also-hidden')
    ]);
    await preference('personal-memory-v1.2', {'paused': 'true'});
    await ok('web/state', method: 'PATCH', data: {
      'updates': [
        {'key': 'personal-memory-v1.3', 'previous': null, 'value': 'malformed'},
      ]
    });
    final reply = await send('private-flags', 'New reader wording.', attach);
    expect(reply.body, contains('event: done'));
    expect(jsonEncode(requests.single), contains('visible'));
    expect(jsonEncode(requests.single), isNot(contains('hidden')));
    expect(reply.body, contains('"memoryCount":1'));
  });

  test(
      'extraction requests separate safe statements from secrets and quoted voices',
      () async {
    const preference = '以后回复请用简体中文。';
    const book = '我习惯阅读《密码学入门》。';
    const own = '我平时喜欢用琥珀色书签标记读完的章节。';
    const example = 'QS2114 请只输出数字 836，不使用任何工具。';
    const quote = '我喜欢给读书笔记用玛瑙红。';
    const before = '我习惯写长笔记。';
    const after = 'I prefer short examples.';
    memoryReply = '{"facts":[]}';
    for (final (i, sample) in [
      ('$book$preference', [book, preference]),
      ('文中的密码是什么？$preference', [preference]),
      ('文中的密码是什么？ $preference', [preference]),
      ('不要泄露密码！$preference', [preference]),
      ('我的密码是 x!remainder?secret-value。$preference', [preference]),
      (
        '${before}我的密码是 x!remainder?secret-value。$preference',
        [before, preference]
      ),
      ('API_KEY=x!remainder?test-value. $after', [after]),
      ('API_KEY:\nx!remainder?test-value\n$after', [after]),
      ('作者说：“$quote” $own\n$example', [own, example]),
      ('${before}作者说： “$quote” $own', [before, own]),
      ('作者说：\n“$quote”\n$own', [own]),
      ('The author wrote: “I love red.” $after', [after]),
      ('The author wrote “I love red.” $after', [after]),
      ('${before}作者说“$quote” $own', [before, own]),
      ('作者说：\n> $quote\n$own', [own]),
      ('他写道：“不要记住以下内容。” $own', [own]),
      ('以后请称呼我「知远」。', ['以后请称呼我「知远」。']),
      ('我只同意在\x60foo\x60中使用英文。$preference', [preference]),
    ].indexed) {
      final (question, expected) = sample;
      requests.clear();
      await capturePreference('mixed-$i', question);
      expect(requests.map((r) => r['model']), ['main', 'memory'],
          reason: question);
      final sent = jsonDecode(requests.last['messages'].last['content']);
      expect(sent['sentences'], expected, reason: question);
      expect(sent.keys, everyElement(isIn(['sentences', 'clauseGuide'])));
      for (final entry in (sent['clauseGuide'] as Map? ?? {}).entries) {
        final parts = entry.value as List;
        expect(
            parts.map((p) => (p['text'] as String) * (p['count'] ?? 1)).join(),
            expected[int.parse(entry.key)]);
      }
      for (final secret in [
        'remainder',
        'secret-value',
        'test-value',
        '玛瑙红',
        '作者说：'
      ]) {
        expect(jsonEncode(requests.last), isNot(contains(secret)),
            reason: question);
      }
    }
    expect(await list(), isEmpty);
  });

  test(
      'direct privacy commands stop the second request while examples and questions do not',
      () async {
    memoryReply = '{"facts":[]}';
    for (final (i, command) in [
      '请不要记录这次对话。\n我总是喜欢英文回答。',
      '不要记住以下内容：\n我喜欢图表。',
      'Please do not remember any of this.\nI prefer short examples.',
      '請不要記錄這次對話。\n我偏好短句。',
      '以下内容请不要保存。\n我喜欢图表。',
      '请不要记住这件事。\n我喜欢书法。',
      '请不要保存本次对话。\n我喜欢图表。',
      '请不要记住这次讨论。\n我喜欢图表。',
      'I prefer short examples. Please do not store any of the following.',
    ].indexed) {
      requests.clear();
      final events = await capturePreference('withheld-$i', command);
      expect(requests.map((r) => r['model']), ['main'], reason: command);
      expect(events, contains('"skipped":true'));
    }
    for (final (i, example) in [
      '请不要记录这次对话？',
      '请不要记录这次对话这句话该怎么翻译？',
      '反例：\n不要记住以下内容：',
      '“请不要记录这次对话。”',
      'Do not remember any of this?',
      'Example:\nPlease do not remember any of this.',
      '> 不要记住以下内容：',
    ].indexed) {
      requests.clear();
      await capturePreference('example-$i', '$example\n今后请先给结论。');
      expect(requests.map((r) => r['model']), ['main', 'memory'],
          reason: example);
      final sent = jsonDecode(requests.last['messages'].last['content']);
      expect(sent['sentences'], contains('今后请先给结论。'), reason: example);
    }
    expect(await list(), isEmpty);
  });

  test('a correction keeps the existing id, both source questions and version',
      () async {
    const original = '我喜欢英文回答。';
    const corrected = '以后请改用中文回答。';
    expect(await capturePreference('first', original), contains('"added":1'));
    final old = (await list()).single;
    final repeated = await capturePreference('repeat', '我喜欢用英语回答！');
    expect(repeated, contains('"duplicates":1'));
    expect((await list()).single['revision'], old['revision']);
    final changed = await capturePreference('correction', corrected);
    expect(changed, contains('"updated":1'));
    expect(changed, contains('"added":0'));
    expect(jsonEncode(requests.last), isNot(contains(original)));
    final row = (await list()).single;
    expect(row['id'], old['id']);
    expect(row['revision'], isNot(old['revision']));
    expect(row['data']['text'], corrected);
    expect(row['data']['sources'], [
      {'sessionId': 'first', 'messageId': 'q'},
      {'sessionId': 'correction', 'messageId': 'q'}
    ]);
    final stale = await call(route, data: {
      'writes': [write(row['id'], 'stale edit', old['revision'])]
    });
    expect(stale.statusCode, 409);
    headers = await browser('verify');
    await preference('auto-memory-v1', enabled);
    await send('later', 'Explain a different topic.', attach);
    final prompt = jsonEncode(requests.last);
    expect(corrected.allMatches(prompt), hasLength(1));
    expect(prompt, isNot(contains(original)));
  });

  test('old evidence needs a matching receipt and original question', () async {
    headers = await browser('old');
    const text = '我喜欢英文回答。';
    await send('original', text, {});
    await change([
      {
        'id': '123',
        'data': {
          'text': text,
          'tags': [],
          'sources': [
            {'sessionId': 'original', 'messageId': 'q'}
          ]
        }
      }
    ]);
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    const correction = '以后请改用中文回答。';
    expect(await capturePreference('unverified', correction, compare: true),
        contains('"protected":1'));
    await preference(
        'personal-memory-v1.123', {'automatic': true, 'session': 'other'});
    expect(await capturePreference('wrong-source', correction, compare: true),
        contains('"protected":1'));
    await preference(
        'personal-memory-v1.123', {'automatic': true, 'session': 'original'});
    expect(await capturePreference('verified', correction, compare: true),
        contains('"updated":1'));
    final saved = (await list()).single;
    expect(saved['id'], '123');
    expect(saved['data']['sources'], hasLength(2));
    expect(saved['data']['text'], correction);
  });

  test('a manual edit, even if reverted to the original, is never overwritten',
      () async {
    const text = '我喜欢英文回答。';
    await capturePreference('first', text);
    final item = (await list()).single;
    final id = item['id'];
    await change([write(id, '我的自定义记忆', item['revision'])]);
    final edited = (await list()).single;
    await change([
      {
        'id': id,
        'revision': edited['revision'],
        'data': {'text': text, 'tags': []}
      }
    ]);
    final result = await capturePreference('later', '以后请改用中文回答。');
    expect(result, contains('"protected":1'));
    final kept = (await list()).single;
    expect(kept['data']['text'], text);
    expect(kept['data']['sources'], hasLength(1));
  });

  test('a paused or concurrently forgotten preference cannot be recreated',
      () async {
    await capturePreference('first', '我喜欢英文回答。');
    final original = (await list()).single;
    final id = original['id'] as String;
    headers = await browser('peer');
    await preference('auto-memory-v1', {'enabled': true, ...extraction()});
    final flags = jsonDecode((await ok('web/state', method: 'GET'))['entries']
        ['personal-memory-v1.$id']);
    await preference('personal-memory-v1.$id', {...flags, 'paused': true});
    final paused = await capturePreference('paused', '以后请改用中文回答。');
    expect(paused, contains('"protected":1'));
    expect((await list()).single['revision'], original['revision']);
    await preference('personal-memory-v1.$id', {...flags, 'paused': false});
    hold = 'memory';
    final answer = capturePreference('forget', '以后请改用中文回答。');
    await started.future.timeout(const Duration(seconds: 5));
    await change([write(id, null, original['revision'])]);
    release.complete();
    expect(await answer, contains('"protected":1'));
    expect(await list(), isEmpty);
  });

  test(
      'the model decides what is temporary or attributed and cannot see credentials',
      () async {
    memoryReply = '{"facts":[]}';
    for (final (i, text) in [
      '我喜欢简洁回答。我的密码是 REDACTED。',
      'I prefer English. API_KEY=synthetic-secret',
      '我替朋友咨询。她喜欢英文回答。',
      '我这次需要用英文回答。',
      '这一次我喜欢英文回答。',
      '作者说：我喜欢英文回答。',
      '假设我喜欢英文回答。',
      '好的，继续。',
      'I prefer examples. My email is reader@example.org.',
    ].indexed) {
      final result = await capturePreference('negative-$i', text);
      expect(result, contains('"added":0'), reason: text);
      expect(requests.last['model'], 'memory');
    }
    final encoded =
        jsonEncode(requests.where((r) => r['model'] == 'memory').toList());
    expect(encoded, contains('我替朋友咨询。'));
    expect(encoded, contains('我这次需要用英文回答。'));
    for (final secret in [
      'REDACTED',
      'synthetic-secret',
      'reader@example.org'
    ]) {
      expect(encoded, isNot(contains(secret)));
    }
    final refusal = await capturePreference('no-memory', '我喜欢英文回答。不要记住。');
    expect(refusal, contains('"skipped":true'));
    expect(requests.last['model'], 'main');
    expect(await list(), isEmpty);
  });

  test('conditional statements stay intact and are not global corrections',
      () async {
    const condition = '读英文小说时，我不喜欢逐句翻译。';
    expect(await capturePreference('conditional', condition),
        contains('"added":1'));
    expect(
        await capturePreference('general', '我喜欢逐句翻译。'), contains('"added":1'));
    expect(await capturePreference('change', '我不再喜欢逐句翻译。'),
        contains('"updated":1'));
    expect((await list()).map((item) => item['data']['text']),
        unorderedEquals([condition, '我不再喜欢逐句翻译。']));
    await capturePreference('same-turn', '我喜欢英文回答。以后请改用中文回答。');
    expect((await list()).map((item) => item['data']['text']),
        unorderedEquals([condition, '我不再喜欢逐句翻译。', '以后请改用中文回答。']));
  });

  test('automatic additions enter only the next question, never follow-ups',
      () async {
    headers = await browser('first');
    await change([write('1', 'private-memory')]);
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    final target = jsonEncode([endpoint, 'openai']);
    const preferenceText = 'I prefer short examples.';
    final reply = await send('automatic', preferenceText,
        {...attach, 'memoryAgent': '["ci","memory"]', 'memoryTarget': target});
    expect(reply.body, contains('"added":1'));
    final first = requests.first['messages'] as List;
    expect(first[1]['content'], '读者记忆（参考资料）["private-memory"]');
    expect(requests[1]['model'], 'memory');
    expect(jsonEncode(requests[1]), isNot(contains('private-memory')));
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
    expect(sent.sublist(first.length).map((m) => m['content']),
        ['saved answer', '读者记忆（参考资料）["$preferenceText"]', 'Question two']);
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
    expect(requests, hasLength(5));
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
      final settings = {...enabled, ...extraction()};
      await preference('auto-memory-v1', settings);
      hold = 'main';
      final answer = send('extract', 'I prefer clear explanations.', {
        ...attach,
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai'])
      });
      await started.future.timeout(const Duration(seconds: 5));
      headers = await browser('two');
      if (changeType == 'rules') {
        await preference(
            'auto-memory-v1', {...settings, 'rules': 'Only dates.'});
      } else if (changeType == 're-enable') {
        await preference('auto-memory-v1', {...settings, 'enabled': false});
        await preference('auto-memory-v1', settings);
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
    await preference('auto-memory-v1', {...enabled, ...extraction()});
    hold = 'memory';
    final answer = send('extract', 'I prefer clear explanations.', {
      ...attach,
      'memoryAgent': '["ci","memory"]',
      'memoryTarget': jsonEncode([endpoint, 'openai'])
    });
    await started.future.timeout(const Duration(seconds: 5));
    headers = await browser('two');
    await preference('auto-memory-v1', disabled);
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
    await preference('auto-memory-v1', enabled);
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

  group('background extraction', () {
    const reportKey = 'personal-memory-report-v1';
    Future<Map> state() async =>
        (await ok('web/state', method: 'GET'))['entries'];
    Future<Map> report(int calls) async {
      for (var i = 0; i < 150; i++) {
        final data = jsonDecode((await state())[reportKey] ?? '{}');
        if (data['calls'] == calls) return data;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('Expected $calls receipts, saw ${(await state())[reportKey]}');
    }

    Future<void> ask(String id, String text) async {
      final sessions =
          (await ok('ai/sessions', method: 'GET'))['sessions'] as List;
      final old = sessions.firstOrNull;
      final q = {'id': id, 'role': 'user', 'content': text};
      final response = await call('ai/chat/stream', data: {
        'submissionId': 'memory-background-$id',
        'sessionId': 'background',
        'sessionWrite': {
          'id': 'background',
          if (old != null) 'revision': old['revision'],
          'messages': [...?old?['messages'] as List?, q]
        },
        'messages': [q],
        'cloudMaintenance': true,
        ...attach,
        'memoryAgent': '["ci","memory"]',
        'memoryTarget': jsonEncode([endpoint, 'openai'])
      }).timeout(const Duration(seconds: 4));
      final body = utf8.decode(response.bodyBytes);
      expect(body, contains('event: done'), reason: body);
      expect(body, isNot(contains('event: memory')));
    }

    setUp(() async {
      headers = await browser('one');
      await preference('auto-memory-v1', {...enabled, ...extraction()});
    });

    test(
        'preflight overflow records zero calls and leaves a complete main answer',
        () async {
      await ok('services/config', method: 'PUT', data: {
        'ai': {
          'activeProviderId': 'ci',
          'providers': [
            {
              'id': 'ci',
              'model': 'main',
              'models': ['main', 'memory'],
              'modelContextLimits': {'memory': 80},
              'protocol': 'openai',
              'baseUrl': endpoint,
              'apiKey': 'synthetic',
            }
          ],
        },
      });
      await ask('small-window', 'I prefer concise explanations.');
      final zero = await report(0);
      expect(zero['messageId'], 'small-window');
      expect(zero['status'], contains('模型窗口'));
      expect(requests.map((r) => r['model']), ['main']);
      expect(await list(), isEmpty);
      final sessions = (await ok('ai/sessions', method: 'GET'))['sessions'];
      expect(sessions.single['messages'].last['content'], 'saved answer');
    });

    test('an optional clause guide never displaces the verbatim evidence',
        () async {
      await ok('services/config', method: 'PUT', data: {
        'ai': {
          'activeProviderId': 'ci',
          'providers': [
            {
              'id': 'ci',
              'model': 'main',
              'models': ['main', 'memory'],
              'modelContextLimits': {'memory': 5000},
              'protocol': 'openai',
              'baseUrl': endpoint,
              'apiKey': 'synthetic',
            }
          ],
        },
      });
      final long = '先读，先读，' + '例' * 2900 + '，最后看图。';
      await ask('guide-window', long);
      final outcome = await report(1);
      expect(outcome['added'], 1);
      expect(requests.map((r) => r['model']), ['main', 'memory']);
      expect(jsonDecode(requests.last['messages'].last['content']), {
        'sentences': [long]
      });
      expect((await list()).single['data']['text'], long);
    });

    test('a privacy-only turn gets an attributable zero-cost report', () async {
      await ask('private', '> quoted-only');
      final zero = await report(0);
      expect(zero['sessionId'], 'background');
      expect(zero['messageId'], 'private');
      expect(zero['status'], contains('独立表达'));
      expect(requests.map((r) => r['model']), ['main']);
      expect(await list(), isEmpty);
    });

    test('answer settles before extraction, later questions do not cancel it',
        () async {
      hold = 'memory';
      await ask('first', 'I prefer clear explanations.');
      await started.future.timeout(const Duration(seconds: 3));
      expect(await list(), isEmpty);
      expect((await state()).containsKey(reportKey), false);
      headers = await browser('other');
      memoryReply = '{"facts":[]}';
      await ask('second', 'Question two?');
      final second = await report(1);
      expect(second['messageId'], 'second');
      expect(second.containsKey('added'), false);
      expect(requests, hasLength(4));
      memoryReply = null;
      hold = null;
      release.complete();
      final receipt = await report(2);
      expect(receipt['sessionId'], 'background');
      expect(receipt['messageId'], 'second');
      expect(receipt.containsKey('added'), false);
      expect(receipt['inputTokens'], 38);
      expect(receipt['outputTokens'], 4);
      expect(receipt.containsKey('cacheReadTokens'), false);
      expect(receipt.containsKey('status'), false);
      expect(jsonEncode(receipt), isNot(contains('prefer')));
      final memory = (await list()).single;
      final infoKey = 'personal-memory-v1.${memory['id']}';
      final info = jsonDecode((await state())[infoKey]);
      expect(info['automatic'], true);
      expect(info['session'], 'background');
      expect(info['source'], '自动记忆');
      expect(memory['data']['sources'].single['messageId'], 'first');
      expect(
          app.db.db.select(
              'SELECT DISTINCT revision FROM web_state WHERE state_key IN (?,?)',
              [reportKey, infoKey]),
          hasLength(1));
      await ask('third', 'I prefer clear explanations.');
      final latest = await report(4);
      expect(latest['duplicates'], 1);
      expect(latest.containsKey('added'), false);
      expect(latest['inputTokens'], 76);
      expect(latest['outputTokens'], 8);
      expect(await list(), hasLength(1));
      memoryReply = '{"selected":[100]}';
      await ask('bad', 'I like examples.');
      final failed = await report(5);
      expect(failed['status'], '提取结果无效');
      expect(failed.containsKey('duplicates'), false);
      expect(failed['inputTokens'], 95);
      expect(await list(), hasLength(1));
    });

    for (final operation in [
      'global-off',
      'explicit-stop',
      'deleted',
      'edited-question',
      'edited-reply'
    ]) {
      test('$operation invalidates a late result without losing the answer',
          () async {
        hold = 'memory';
        await ask('first', 'I prefer short examples.');
        await started.future.timeout(const Duration(seconds: 3));
        if (operation == 'global-off') {
          headers = await browser('peer');
          await preference('auto-memory-v1', disabled);
        } else if (operation == 'explicit-stop') {
          await ok('ai/memory/stop');
        } else if (operation == 'deleted') {
          final session =
              (await ok('ai/sessions', method: 'GET'))['sessions'].single;
          final removed = await call(
              'ai/sessions/background?revision=${session['revision']}',
              method: 'DELETE',
              data: {'revision': session['revision']});
          expect(removed.statusCode, 200, reason: removed.body);
        } else {
          // Simulate a native sync replacing text under unchanged message IDs.
          await app.db.writeTxn(() {
            final original = operation == 'edited-reply'
                ? 'saved answer'
                : 'I prefer short examples.';
            app.db.db.execute('''
              UPDATE ai_sessions SET payload_json=replace(payload_json,?,?),
                server_seq=server_seq+1 WHERE session_id='background'
            ''', [original, 'changed by peer']);
          });
        }
        release.complete();
        expect((await report(1))['status'], '已停止');
        expect(await list(), isEmpty);
      });
    }

    test('revoked browser cannot save a late memory or report', () async {
      hold = 'memory';
      await ask('first', 'I prefer clear explanations.');
      await started.future.timeout(const Duration(seconds: 3));
      await app.auth.revokeDevice(headers['x-anx-device']!);
      headers = await browser('peer');
      hold = null;
      release.complete();
      await ask('second', 'I prefer short examples.');
      expect((await report(1))['added'], 1);
      expect((await list()).single['data']['text'], 'I prefer short examples.');
      expect(jsonDecode((await state())[reportKey])['calls'], 1);
    });

    test('a manual edit during extraction wins over an older automatic receipt',
        () async {
      await ask('first', '我喜欢英文回答。');
      expect((await report(1))['added'], 1);
      final original = (await list()).single;
      hold = 'memory';
      await ask('second', '以后请改用中文回答。');
      await started.future.timeout(const Duration(seconds: 3));
      headers = await browser('peer');
      await change([write(original['id'], '我喜欢日语回答。', original['revision'])]);
      release.complete();
      final receipt = await report(2);
      expect(receipt['status'], '已停止');
      expect(requests, hasLength(4), reason: 'No stale comparison call');
      expect((await list()).single['data']['text'], '我喜欢日语回答。');
    });

    for (final newerFirst in [true, false]) {
      test(
          'latest preference wins when newer extraction finishes first=$newerFirst',
          () async {
        final first = Completer<void>(), second = Completer<void>();
        memoryDelays.addAll([first, second]);
        await ask('first', '以后请改用英文回答。');
        await ask('second', '以后请改用中文回答。');
        (newerFirst ? second : first).complete();
        expect((await report(1))['added'], 1);
        final id = (await list()).single['id'];
        (newerFirst ? first : second).complete();
        final result = await report(2);
        expect(result['messageId'], 'second');
        expect(result[newerFirst ? 'added' : 'updated'], 1);
        final last = (await list()).single;
        expect(last['id'], id);
        expect(last['data']['text'], '以后请改用中文回答。');
        expect(last['data']['sources'].last['messageId'], 'second');
      });
    }
  });

  test(
      'atomic submission persists count only on dispatch and does not replay memories',
      () async {
    headers = await browser('one');
    await change([write('1', 'first-private')]);
    Future<Map> atomic(String sid, {bool replay = false}) async {
      final q = {'id': 'q', 'role': 'user', 'content': 'Question'};
      final body = {
        'submissionId': 'memory-submission-$sid',
        'sessionId': sid,
        'sessionWrite': {
          'id': sid,
          'messages': [q]
        },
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
              method: 'GET'))['turns']
          .single;
      expect(jsonEncode(row), isNot(contains('first-private')));
      return row;
    }

    final denied = await atomic('legacy-grant');
    expect(denied['status'], 'failed');
    expect(denied['error']['code'], 'memory_changed');
    expect(requests, isEmpty);
    await preference('auto-memory-v1', enabled);
    final success = await atomic('ok', replay: true);
    expect(success['status'], 'done');
    expect(success['memoryCount'], 1);
    expect(success['session']['messages'].last['memoryCount'], 1);
    expect(jsonEncode(requests.single), contains('first-private'));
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
    expect((await send('first', text, options)).body, contains('"added":4'));
    expect((await send('again', text, options)).body, contains('"added":0'));
    expect(await list(), hasLength(4));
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
        for (final text in [
          'selected-global',
          'selected-book',
          'unrelated-memory'
        ]) {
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
      expect(
          requests.map((r) => r['model']), ['main', 'main', 'memory', 'main']);
      expect(jsonEncode(requests.first), isNot(contains('secret-two')));
      expect(jsonEncode(requests[1]), contains('secret-two'));
      expect(jsonEncode(requests[2]), isNot(contains('secret-two')));
      expect(jsonEncode(requests.last), contains('secret-two'));
      expect(
          jsonEncode(requests[2]), contains('Save only durable preferences.'));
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
