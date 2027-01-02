import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart'
    show toolCompactionPrompt;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

/// Real cookie, HTTP, SSE, reader tools and cloud state. Only the two
/// upstream destinations are local fixtures, both on the same loopback port.
void main() {
  const sessionId = 'synthetic-handoff';
  const reportKey = 'autoCompact-result-v1.$sessionId';
  const policyStamp = 'test-policy-stamp';
  const questionText = '请联网搜索渡口资料，再用计算器分别计算 1/0 和 6*7。QUESTION_MARKER';
  const query = '渡口 SEARCH_MARKER';
  const answer = '合成回答 ANSWER_MARKER';
  const secret = 'fixture-only-KEY_MARKER';
  const rawTail = 'TAIL_MARKER';
  late AnxCloudApp app;
  late HttpServer api, upstream;
  late http.Client client;
  late Map<String, String> headers;
  late String searchUrl;
  late List<_Json> modelRequests, searches, toolSummaries;
  late List<(String, _Json)> script;
  late int searchStatus, modelStatus, summaryStatus;
  late bool pauseDuringTools, emptyAnswer;

  Future<Map<String, String>> visit(String name) async {
    final session =
        await app.auth.createWebSession(deviceName: name, userAgent: 'testing');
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

  Future<String> call(String method, String path, [_Json? body]) async {
    final req = http.Request(
        method, Uri.parse('http://127.0.0.1:${api.port}/api/$path'))
      ..headers.addAll(headers);
    if (body != null) req.body = jsonEncode(body);
    final response = await http.Response.fromStream(await client.send(req));
    final text = utf8.decode(response.bodyBytes);
    expect(response.statusCode, 200, reason: '$method $path $text');
    return text;
  }

  Future<_Json> get(String path) async => jsonDecode(await call('GET', path));

  Future<void> choice(String key, String value) async {
    await call('PATCH', 'web/state', {
      'updates': [
        {'key': key, 'previous': null, 'value': value},
      ]
    });
  }

  Future<_Json?> report({required bool wait}) async {
    for (var i = 0; i < (wait ? 100 : 1); i++) {
      final entries = (await get('web/state'))['entries'] as Map;
      final raw = entries[reportKey];
      if (raw is String) return jsonDecode(raw);
      if (wait) await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return null;
  }

  Future<List<_Json>> logs() async {
    final snapshot = await get('admin/logs');
    expect(snapshot['enabled'], isTrue);
    final entries = (snapshot['entries'] as List).cast<_Json>();
    for (final sensitive in [
      'MARKER',
      'PRIVATE',
      '/search',
      'http://',
      '6*7',
      sessionId,
      headers['cookie']!,
      headers['x-anx-device']!,
    ]) {
      expect(jsonEncode(snapshot), isNot(contains(sensitive)));
    }
    for (final entry in entries) {
      expect(entry['atMs'], greaterThan(0));
      expect(entry['durationMs'], greaterThanOrEqualTo(0));
    }
    return entries.reversed
        .where((e) => const {'tool', 'search', 'chat'}.contains(e['category']))
        .toList();
  }

  Future<String> submit(String id, {bool managed = true, Map? previous}) {
    final q = {'id': 'q-$id', 'role': 'user', 'content': questionText};
    return call('POST', 'ai/chat/stream', {
      'submissionId': id,
      'sessionId': sessionId,
      'sessionWrite': {
        'id': sessionId,
        if (previous != null) 'revision': previous['revision'],
        'messages': [...?previous?['messages'] as List?, q],
      },
      'scope': 'general',
      if (managed) 'cloudMaintenance': true,
      'messages': [q],
      'webSearch': searchUrl,
      'grants': ['calculator'],
    });
  }

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('reader-handoff-api-');
    app = AnxCloudApp(dataDir: root.path);
    api = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    upstream = await HttpServer.bind('127.0.0.1', 0);
    client = http.Client();
    addTearDown(() async {
      client.close();
      await api.close(force: true);
      await app.close();
      await upstream.close(force: true);
      await root.delete(recursive: true);
    });
    modelRequests = [];
    toolSummaries = [];
    searches = [];
    script = [];
    searchStatus = modelStatus = summaryStatus = 200;
    pauseDuringTools = emptyAnswer = false;
    upstream.listen((req) async {
      final data = jsonDecode(await utf8.decoder.bind(req).join()) as _Json;
      final res = req.response;
      if (req.uri.path == '/search') {
        searches.add(data);
        res.statusCode = searchStatus;
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode(searchStatus != 200
            ? {'error': 'PRIVATE-search-body'}
            : {
                'results': [
                  for (int i = 1; i <= 5; i++)
                    {
                      'title': '渡口文献 $i',
                      'url': 'https://example.org/$i',
                      'content': '可核对摘录 $i ${'渡' * 480}$rawTail',
                    }
                ]
              }));
      } else if (jsonEncode(data).contains(toolCompactionPrompt)) {
        toolSummaries.add(data);
        if (summaryStatus != 200) {
          res.statusCode = summaryStatus;
          res.write('PRIVATE-interrupted-summary');
          await res.close();
          return;
        }
        res.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        res.write(
            'data: {"choices":[{"index":0,"delta":{"content":"可核对摘录 1 和第 5 条材料。"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2500,"completion_tokens":18}}\n\ndata: [DONE]\n\n');
      } else {
        modelRequests.add(data);
        if (pauseDuringTools && modelRequests.length == 3) {
          // A different browser pauses the conversation before the last
          // result becomes eligible to trigger a handoff.
          final owner = headers;
          headers = await visit('pausing peer');
          await choice('autoCompact-session-v1.$sessionId', 'paused.peer');
          headers = owner;
        }
        res.statusCode = modelStatus;
        if (modelStatus != 200) {
          res.write('PRIVATE-model-body');
        } else {
          res.headers.contentType =
              ContentType('text', 'event-stream', charset: 'utf-8');
          final step = script.isEmpty ? null : script.removeAt(0);
          final delta = step == null
              ? {'content': emptyAnswer ? '' : answer}
              : {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'operation-${modelRequests.length}',
                      'type': 'function',
                      'function': {
                        'name': step.$1,
                        'arguments': jsonEncode(step.$2),
                      }
                    }
                  ]
                };
          res.write('data: ${jsonEncode({
                'choices': [
                  {
                    'index': 0,
                    'delta': delta,
                    'finish_reason': step == null ? 'stop' : 'tool_calls'
                  }
                ]
              })}\n\ndata: [DONE]\n\n');
        }
      }
      await res.close();
    });
    headers = await visit('first');
    final base = 'http://127.0.0.1:${upstream.port}';
    searchUrl = '$base/search';
    await call('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'model': 'main',
            'protocol': 'openai',
            'baseUrl': '$base/v1',
            'apiKey': secret,
            'contextLimit': 16384,
            'maxTokens': 256,
          },
          {
            'id': 'independent',
            'model': 'other-summary-model',
            'protocol': 'openai',
            'baseUrl': '$base/independent/v1',
            'apiKey': 'INDEPENDENT-ONLY',
            'contextLimit': 16384,
          }
        ]
      },
      'search': {'baseUrl': searchUrl, 'apiKey': secret}
    });
    await choice('tool-defaults-v1',
        jsonEncode({'search_web': true, 'calculator': true}));
  });

  for (final mode in [
    'enabled',
    'active',
    'independent-summary-provider',
    'missing-summary-provider',
    'failed-summary',
    'paused-during-tools',
    'disabled',
    'paused',
    'unmanaged',
    'below',
    'invalid'
  ]) {
    test('cookie Web tool handoff and original call pairs when $mode',
        () async {
      Map? previous;
      pauseDuringTools = mode == 'paused-during-tools';
      if (mode == 'failed-summary') summaryStatus = 503;
      final stamp = mode == 'paused' || mode == 'active' ? '$mode.fixture' : '';
      if (stamp.isNotEmpty) {
        final first = await submit('create-existing-turn', managed: false);
        expect(first, contains('event: done'), reason: first);
        previous = (await get('ai/sessions'))['sessions'].single;
        await choice('autoCompact-session-v1.$sessionId', stamp);
        modelRequests.clear();
      }
      await choice(
          'autoCompact-v1',
          jsonEncode({
            'stamp': policyStamp,
            'enabled': mode != 'disabled',
            'useConversation': !mode.endsWith('-summary-provider'),
            if (mode == 'independent-summary-provider')
              'route': jsonEncode(['independent', 'other-summary-model']),
            if (mode == 'missing-summary-provider')
              'route': jsonEncode(['removed-provider', 'removed-model']),
            'trigger': mode == 'below' ? 95 : 12,
            'release': mode == 'invalid' ? 20 : 6,
            'recent': 6,
            'output': 256,
          }));
      script.addAll([
        ('search_web', {'query': query}),
        ('calculator', {'expression': '1/0'}),
        ('calculator', {'expression': '6*7'}),
      ]);
      await call('DELETE', 'admin/logs', {'confirm': true});
      final id = 'managed-tool-chain-$mode';
      final response =
          await submit(id, managed: mode != 'unmanaged', previous: previous);
      expect(response, contains('event: done'), reason: response);
      expect(response, contains(answer));
      expect(modelRequests, hasLength(4));
      expect(searches, hasLength(1));
      expect(searches.single['query'], query);
      final applied = [
        'enabled',
        'active',
        'independent-summary-provider',
        'missing-summary-provider'
      ].contains(mode);
      for (final (i, request) in modelRequests.indexed) {
        final compressed = applied && i == 3;
        final prompt = jsonEncode(request['messages']);
        expect(prompt.contains('结果摘要'), compressed, reason: 'request $i');
        expect(prompt.contains(rawTail), i > 0 && !compressed,
            reason: 'request $i');
        expect(prompt, contains(questionText));
        for (int step = 1; step <= i; step++) {
          final paired = !compressed || step > 1;
          expect(
              'operation-$step'.allMatches(prompt), hasLength(paired ? 2 : 0));
        }
      }
      final last = jsonEncode(modelRequests.last['messages']);
      for (var source = 1; source <= 5; source++) {
        expect('https://example.org/$source'.allMatches(last), hasLength(1));
      }
      expect(last, contains('可核对摘录 1'));
      expect(last, contains('tool_calculator'));
      expect(last, contains('42'));

      headers = await visit('second');
      final turn = (await get('ai/turns?submissionId=$id'))['turns'].single;
      expect(turn['status'], 'done');
      final session = turn['session'];
      final reply = session['messages'].last;
      expect(reply['content'], answer);
      expect(reply['toolSteps'].map((step) => step['status']),
          ['success', 'failed', 'success']);
      expect(reply['toolSteps'].last['result'], 42);
      expect(jsonEncode(session),
          isNot(matches(RegExp('结果摘要|TAIL_MARKER|SEARCH_MARKER'))));
      final result = await report(wait: applied || mode == 'failed-summary');
      final saved = reply['usage']['compaction']?['toolCompaction'];
      expect(reply['usage']['requestCount'], 4);
      expect(saved, result?['toolCompaction']);
      if (pauseDuringTools) {
        expect(
            (await get('web/state'))['entries']
                ['autoCompact-session-v1.$sessionId'],
            'paused.peer');
      }
      if (applied) {
        expect(result, isNotNull);
        expect(result!['managed'], isTrue);
        expect(result['policyStamp'], policyStamp);
        expect(result['sessionStamp'], stamp);
        expect(result['revision'], session['revision']);
        expect(result['messageId'], reply['id']);
        final summary = result['toolCompaction'];
        expect(summary['covered'], 1);
        expect(summary['retained'], 2);
        expect(summary['summarized'], 1);
        expect(summary['requests'], 1);
        expect(summary['usage']['inputTokens'], 2500);
        expect(summary['usage']['outputTokens'], 18);
        expect(toolSummaries.single['model'], 'main');
        expect(toolSummaries.single['tools'], isNull);
        expect(jsonEncode(toolSummaries.single), contains('可核对摘录 5'));
        expect(jsonEncode(toolSummaries.single), contains(rawTail));
        expect(jsonEncode(toolSummaries.single), isNot(contains(secret)));
        expect(result['checkpoint'], isNull);
        expect(jsonEncode(result), isNot(contains('MARKER')));
      } else if (mode == 'failed-summary') {
        expect(toolSummaries.single['model'], 'main');
        expect(result!['toolCompaction']['failed'], true);
        expect(result['toolCompaction']['retained'], 3);
        expect(result['toolCompaction']['summarized'], 0);
        expect(result['toolCompaction']['covered'], 0);
        expect(result['toolCompaction']['requests'], 1);
        expect(jsonEncode([result, reply, modelRequests]),
            isNot(contains('PRIVATE-interrupted-summary')));
      } else {
        expect(result?['toolCompaction'], isNull);
        expect(toolSummaries, isEmpty);
      }
      expect(modelRequests, hasLength(4),
          reason: 'a summary must not replay a main step or repeat a lookup');
    });
  }

  test(
      'a calculator failure and a successful lookup remain readable on another browser',
      () async {
    script.addAll([
      ('search_web', {'query': query}),
      ('calculator', {'expression': '1/0'}),
      ('calculator', {'expression': '6*7'}),
    ]);
    await call('DELETE', 'admin/logs', {'confirm': true});
    final response = await submit('successful-search-failed-calculation');
    expect(response, contains('event: done'), reason: response);
    headers = await visit('second');
    final entries = await logs();
    expect(entries.map((r) => (r['category'], r['status'])),
        [('search', 'ok'), ('tool', 'error'), ('tool', 'ok'), ('chat', 'ok')]);
    expect(entries[1]['code'], 'tool_calculator');
    expect(entries[1]['message'], contains('无法计算'));
  });

  test(
      'disabling service logs still runs the tools but records no chat, search, or tool events',
      () async {
    script.addAll([
      ('search_web', {'query': query}),
      ('calculator', {'expression': '6*7'}),
    ]);
    await call('DELETE', 'admin/logs', {'confirm': true});
    await call('PATCH', 'admin/logs', {'enabled': false});
    final response = await submit('disabled-service-log');
    expect(response, contains('event: done'), reason: response);
    expect(response, contains(answer));
    expect(searches, hasLength(1));
    expect(modelRequests, hasLength(3));
    final snapshot = await get('admin/logs');
    expect(snapshot['enabled'], isFalse);
    expect(snapshot['entries'], isEmpty);
  });

  test('a search failure has a readable search log while the chat succeeds',
      () async {
    searchStatus = 429;
    script.addAll([
      ('search_web', {'query': query}),
      ('calculator', {'expression': '6*7'}),
    ]);
    await call('DELETE', 'admin/logs', {'confirm': true});
    final response = await submit('failed-search-successful-chat');
    expect(response, contains('event: done'), reason: response);
    expect(response, contains('search_429'));
    expect(response, isNot(contains('PRIVATE')));
    final entries = await logs();
    expect(entries.map((r) => (r['category'], r['status'])),
        [('search', 'error'), ('tool', 'ok'), ('chat', 'ok')]);
    expect(entries.map((r) => r['trace']).toSet(), hasLength(1));
    expect(entries.every((r) => r['related'] == true), isTrue);
    expect(entries.first['operation'], '联网搜索');
    expect(entries.last['httpStatus'], 200);
    expect(entries.first['httpStatus'], 429);
    expect(entries.first['code'], 'search_429');
    expect(entries.first['message'], contains('限流'));
  });

  test('DEBUG traces response headers and a failed lookup without upstream bodies', () async {
    searchStatus = 503;
    script.add(('search_web', {'query': query}));
    await call('DELETE', 'admin/logs', {'confirm': true});
    await call('PATCH', 'admin/logs', {'level': 'DEBUG'});
    final response = await submit('failed-search-debug');
    expect(response, contains('event: done'), reason: response);
    final entries = await logs();
    expect(entries.map((r) => r['level']), ['DEBUG', 'ERROR', 'INFO']);
    expect(entries[1]['httpStatus'], 503);
    final trace = entries.last['trace'];
    final chain = (await get('admin/logs?trace=$trace'))['entries'] as List;
    expect(chain.first['operation'], '主模型返回响应头');
    expect(chain.first['level'], 'DEBUG');
    expect(chain.last['operation'], 'AI 会话');
    expect(chain.every((entry) => entry['trace'] == trace), isTrue);
    expect(chain.every((entry) => entry['durationMs'] >= 0), isTrue);
    await call('PATCH', 'admin/logs', {'level': 'ERROR'});
    final errors = (await get('admin/logs?trace=$trace'))['entries'] as List;
    expect(errors.single['httpStatus'], 503);
    expect(errors.single['related'], isNull);
  });

  test('empty answers keep completed tools on the failed turn and allow retry',
      () async {
    script.add(('calculator', {'expression': '6*7'}));
    emptyAnswer = true;
    await call('DELETE', 'admin/logs', {'confirm': true});
    const id = 'no-text-after-tool-results';
    final response = await submit(id);
    expect(response, contains('event: error'), reason: response);
    expect(response, contains('model_empty'));
    expect(response, isNot(contains('event: done')));
    expect(response, isNot(contains('event: delta')));
    expect(modelRequests, hasLength(3));
    expect(modelRequests[1]['tools'], modelRequests.first['tools']);
    expect(modelRequests.last['tools'], isNull);
    expect(jsonEncode(modelRequests.last['messages']), contains('operation-1'));
    headers = await visit('second');
    final turn = (await get('ai/turns?submissionId=$id'))['turns'].single;
    expect(turn['status'], 'failed');
    expect(turn['error']['code'], 'model_empty');
    expect(turn['session']['messages'], hasLength(1));
    expect(turn['toolSteps'].single['result'], 42);
    expect(turn['messageId'], isNull);
    final entries = await logs();
    expect(entries.map((r) => (r['category'], r['status'])),
        [('tool', 'ok'), ('chat', 'error')]);
    expect(entries.last['code'], 'model_empty');
    expect(entries.last['message'], contains('未返回回复正文'));
    emptyAnswer = false;
    final retried = await call('POST', 'ai/chat/stream', {
      'sessionId': sessionId,
      'submissionId': 'retry-after-empty-result',
      'revision': turn['revision'],
      'retryMessageId': turn['questionId'],
      'messages': [turn['session']['messages'].single],
      'grants': ['calculator'],
      'webSearch': searchUrl,
    });
    expect(retried, contains('event: done'), reason: retried);
    expect(modelRequests, hasLength(4));
    expect(modelRequests.last['tools'], modelRequests.first['tools']);
    final recovered = (await get('ai/sessions'))['sessions'].single;
    expect(recovered['messages'], hasLength(2));
    expect(recovered['messages'].last['content'], answer);
  });

  test(
      'an upstream failure records chat error, never a successful SSE handshake',
      () async {
    modelStatus = 503;
    await call('DELETE', 'admin/logs', {'confirm': true});
    final response = await submit('unavailable-provider-chat');
    expect(response, contains('model_5xx'), reason: response);
    expect(response, isNot(contains('PRIVATE')));
    final entries = await logs();
    expect(entries, hasLength(1));
    expect(entries.single['category'], 'chat');
    expect(entries.single['status'], 'error');
    expect(entries.single['httpStatus'], 503);
    expect(entries.single['code'], 'model_5xx');
    expect(entries.single['message'], contains('暂时不可用'));
  });
}
