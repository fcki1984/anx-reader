import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart'
    show ModelUsage, streamModel;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

typedef _Map = Map<String, dynamic>;

void main() {
  const sid = 'generation-test-session';
  const attempt = 'generation-sample-001';
  late HttpServer cloud, upstream;
  late http.Client client;
  late Map<String, String> headers;
  late List<_Map> requests;
  late Future<_Map> Function(_Map) respond;

  Future<String> call(String method, String path, [_Map? body]) async {
    final request = http.Request(
        method, Uri.parse('http://127.0.0.1:${cloud.port}/api/$path'))
      ..headers.addAll(headers);
    if (body != null) request.body = jsonEncode(body);
    final response = await http.Response.fromStream(await client.send(request));
    final text = utf8.decode(response.bodyBytes);
    expect(response.statusCode, 200, reason: text);
    return text;
  }

  Future<_Map> json(String method, String path, [_Map? body]) async =>
      jsonDecode(await call(method, path, body));
  Future<_Map> lastSession() async =>
      (await json('GET', 'ai/sessions'))['sessions'].single;
  Future<_Map> receipt() async =>
      (await json('GET', 'ai/turns?submissionId=$attempt'))['turns'].single;

  Future<void> configure(
      {int? output,
      int window = 16000,
      num temperature = 0,
      String key = 'fixture-only-key',
      String protocol = 'responses',
      String memory = 'extract-a'}) async {
    await json('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'test',
        'providers': [
          {
            'id': 'test',
            'model': 'alias',
            'protocol': protocol,
            'models': ['alias', 'extract-a', 'extract-b'],
            'contextLimit': window,
            'temperature': temperature,
            'maxTokens': output,
            'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
            'apiKey': key,
          }
        ],
        'taskDefaults': {
          'memory': {'id': 'test', 'model': memory}
        }
      }
    });
  }

  Future<String> ask(
      {_Map? saved, String question = 'current question', bool tools = false}) {
    final q = {'role': 'user', 'id': 'q-now', 'content': question};
    return call('POST', 'ai/chat/stream', {
      'sessionId': sid,
      'submissionId': attempt,
      'scope': 'general',
      'cloudMaintenance': true,
      if (saved != null) 'revision': saved['revision'],
      if (tools) 'grants': ['calculator'],
      'sessionWrite': {
        'id': sid,
        if (saved != null) 'revision': saved['revision'],
        'messages': [...?saved?['messages'] as List?, q]
      },
      'messages': [q],
    });
  }

  const public = '可核对的公开回复';
  _Map text(String value) => {
        'type': 'message',
        'role': 'assistant',
        'content': [
          {'type': 'output_text', 'text': value}
        ]
      };
  _Map calculate() => {
        'type': 'function_call',
        'call_id': 'fixture-call',
        'name': 'calculator',
        'arguments': jsonEncode({'expression': '6*7'})
      };
  _Map response({List? items, bool cutoff = false}) => {
        'status': cutoff ? 'incomplete' : 'completed',
        if (cutoff) 'incomplete_details': {'reason': 'max_output_tokens'},
        'output': items ?? [text(public)],
        'temperature': 1,
        'prompt_cache_key': 'PRIVATE-KEY',
        'usage': {
          'input_tokens': 480,
          'input_tokens_details': {'cached_tokens': 0},
          'output_tokens': 29
        }
      };

  setUp(() async {
    final directory =
        await Directory.systemTemp.createTemp('public-generation-');
    final app = AnxCloudApp(dataDir: directory.path);
    cloud = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    upstream = await HttpServer.bind('127.0.0.1', 0);
    client = http.Client();
    addTearDown(() async {
      client.close();
      await cloud.close(force: true);
      await upstream.close(force: true);
      await app.close();
      await directory.delete(recursive: true);
    });
    final session = await app.auth
        .createWebSession(deviceName: 'fixture', userAgent: 'test');
    headers = {
      'cookie': app.auth
          .buildSetCookieHeader(session.sessionToken, isHttps: false)
          .split(';')
          .first,
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json'
    };
    requests = [];
    respond = (_) async => response();
    upstream.listen((req) async {
      final request = jsonDecode(await utf8.decoder.bind(req).join()) as _Map;
      requests.add(request);
      final reply = await respond(request);
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(reply));
      await req.response.close();
    });
    await json('PATCH', 'web/state', {
      'updates': [
        {
          'key': 'tool-defaults-v1',
          'previous': null,
          'value': jsonEncode({'calculator': true})
        }
      ]
    });
  });

  for (final (output, window) in <(int?, int)>[
    (null, 4096),
    (3000, 4096),
    (3000001, 10000001)
  ]) {
    test('actual Responses request and saved metrics for $output/$window',
        () async {
      await configure(output: output, window: window);
      final sse = await ask();
      expect(sse, contains('event: done'), reason: sse);
      final request = requests.single;
      expect(request.containsKey('max_output_tokens'), output != null);
      expect(request['max_output_tokens'], output);
      expect(request['temperature'], 0);
      final saved = (await lastSession())['messages'].last;
      final usage = saved['usage'];
      expect(usage['inputTokens'], 480);
      expect(usage['cacheReadTokens'], 0);
      expect(usage['outputTokens'], 29);
      final options = usage['requests'].single['generation'];
      expect(options, {
        'protocol': 'responses',
        'temperature': 0,
        'reportedTemperature': 1,
        'window': window,
        'cacheKeySent': true,
        if (output == null) 'automatic': true,
        if (output != null) 'maxOutputTokens': output
      });
      expect(jsonEncode(saved), isNot(contains('PRIVATE-KEY')));
      expect(sse, isNot(contains('PRIVATE-KEY')));
    });
  }

  for (final revoke in [false, true]) {
    test(
        'changing ${revoke ? "main key" : "memory task"} during tools checks only active permissions',
        () async {
      await configure();
      respond = (_) async {
        if (requests.length > 1) return response();
        await configure(
            key: revoke ? 'changed-key' : 'fixture-only-key',
            memory: 'extract-b');
        return response(items: [calculate()]);
      };
      final sse = await ask(tools: true);
      final status = await receipt();
      if (revoke) {
        expect(requests, hasLength(1));
        expect(status['status'], 'failed', reason: sse);
        expect(status['error']['code'], 'settings_changed');
        expect(status['usage']['requestCount'], 1);
      } else {
        expect(status['status'], 'done', reason: sse);
        expect(requests, hasLength(2));
        expect(jsonEncode(requests.last['input']), contains('42'));
        expect(requests.last['prompt_cache_key'],
            requests.first['prompt_cache_key']);
        expect(requests.last['tools'], requests.first['tools']);
        final saved = (await lastSession())['messages'].last;
        expect(saved['content'], public);
        expect(saved['usage']['requestCount'], 2);
      }
    });
  }

  for (final mode in ['final', 'progress', 'empty']) {
    test('length stop persists public $mode and reported usage', () async {
      final partial = mode == 'final';
      await configure(output: 128);
      respond = (_) async => response(cutoff: true, items: [
            if (mode != 'empty') text(public),
            if (!partial) calculate()
          ]);
      final sse = await ask(tools: true);
      expect(requests, hasLength(1));
      final status = await receipt();
      expect(status['status'], partial ? 'interrupted' : 'failed', reason: sse);
      expect(status['error']['code'], 'model_length');
      if (mode == 'progress') {
        // Public commentary before a function call is progress, never a
        // final answer. The unfinished function itself must not run.
        expect(status['toolSteps'].single['name'], 'assistant_progress');
        expect(status['toolSteps'].single['text'], public);
      } else {
        expect(status['toolSteps'], isNull);
      }
      final messages = (await lastSession())['messages'];
      expect(messages, hasLength(partial ? 2 : 1));
      if (partial) {
        expect(messages.last['content'], public);
        expect(messages.last['interruption'], 'interrupted');
      } else {
        expect(messages.last['role'], 'user');
      }
      final usage = partial ? messages.last['usage'] : status['usage'];
      expect(usage['outputLimited'], isTrue);
      expect(usage['outputTokens'], 29);
      expect(usage['requests'].single['generation']['maxOutputTokens'], 128);
      expect(sse, contains('"outputLimited":true'));
      expect(jsonEncode(status), isNot(contains('PRIVATE-KEY')));
    });
  }

  test(
      'context termination after public text persists partial answer and accurate reason',
      () async {
    await configure(protocol: 'anthropic');
    respond = (_) async => {
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': public}
          ],
          'stop_reason': 'model_context_window_exceeded',
          'usage': {
            'input_tokens': 10,
            'cache_read_input_tokens': 80,
            'cache_creation_input_tokens': 4,
            'output_tokens': 21
          }
        };
    final sse = await ask();
    final status = await receipt();
    expect(status['status'], 'interrupted', reason: sse);
    expect(status['error']['code'], 'model_context_limit');
    final saved = (await lastSession())['messages'].last;
    expect(saved['content'], public);
    expect(saved['usage']['contextLimited'], isTrue);
    expect(saved['usage']['inputTokens'], 94);
    expect(saved['usage']['cacheReadTokens'], 80);
    expect(saved['usage']['outputTokens'], 21);
    expect(requests, hasLength(1));
  });

  test(
      'retained checkpoint survives whole-turn eviction without replacing the original transcript',
      () async {
    await configure(window: 4096);
    final saved = (await json('PUT', 'ai/sessions/$sid', {
      'messages': [
        {'id': 'old', 'role': 'user', 'content': 'ORIGINAL-NEVER-SENT'},
        {'id': 'oa', 'role': 'assistant', 'content': 'answer original'},
        {'id': 'long', 'role': 'user', 'content': 'EVICT-PAIR${"长" * 17000}'},
        {'id': 'la', 'role': 'assistant', 'content': 'EVICT-REPLY'},
        {'id': 'near', 'role': 'user', 'content': 'RETAIN-QUESTION'},
        {'id': 'na', 'role': 'assistant', 'content': 'RETAIN-REPLY'}
      ],
      'contextSummary': {'throughId': 'oa', 'text': 'SAVED-CHECKPOINT'}
    }))['session'];
    expect(saved['contextSummary']['text'], 'SAVED-CHECKPOINT');
    final sse = await ask(saved: saved);
    expect(sse, contains('event: done'), reason: sse);
    final prompt = jsonEncode(requests.single['input']);
    expect('SAVED-CHECKPOINT'.allMatches(prompt), hasLength(1));
    expect(prompt, isNot(contains('EVICT-')));
    expect(prompt, isNot(contains('ORIGINAL-NEVER-SENT')));
    expect(
        prompt,
        allOf(contains('RETAIN-QUESTION'), contains('RETAIN-REPLY'),
            contains('current question')));
    final session = await lastSession();
    expect(session['contextSummary']['text'], 'SAVED-CHECKPOINT');
    expect(session['messages'], hasLength(8));
    expect(session['messages'][2]['content'], saved['messages'][2]['content']);
    expect(session['messages'].last['usage']['trimmedMessages'], 2);
  });

  test(
      'oversized current input leaves the question and a durable failure without dispatch',
      () async {
    await configure(window: 4096);
    await ask(question: '问' * 18000);
    final result = await receipt();
    expect(result['status'], 'failed');
    expect(result['error']['code'], 'model_context_limit');
    expect(requests, isEmpty);
    expect((await lastSession())['messages'].single['content'], '问' * 18000);
  });

  test(
      'counter snapshots distinguish unavailable cache, zero, invalid counters and Gemini thoughts',
      () {
    final usage = ModelUsage();
    usage.observe({
      'usage': {
        'input_tokens': 150,
        'input_tokens_details': {'cached_tokens': 0},
        'output_tokens': 15
      }
    });
    usage.finish();
    usage.observe({
      'usage': {
        'input_tokens': -1,
        'input_tokens_details': 'invalid',
        'output_tokens': 0
      }
    });
    usage.finish();
    usage.observe({
      'usage': {
        'input_tokens': 1,
        'input_tokens_details': {'cached_tokens': 2},
        'output_tokens': 'invalid'
      }
    });
    usage.finish();
    usage.observe({
      'usageMetadata': {
        'promptTokenCount': 101,
        'cachedContentTokenCount': 20,
        'candidatesTokenCount': 20,
        'thoughtsTokenCount': 17
      }
    });
    usage.finish();
    final calls = usage.totals['requests'] as List;
    expect(calls[0]['cacheReadTokens'], 0);
    expect(calls[1], {'request': 2, 'outputTokens': 0});
    expect(calls[2], {'request': 3, 'inputTokens': 1});
    expect(calls[3], {
      'request': 4,
      'inputTokens': 101,
      'cacheReadTokens': 20,
      'outputTokens': 37
    });
    expect(usage.totals['lastCacheReadTokens'], 20);
    expect(usage.totals['cacheReadTokens'], isNull);
  });

  test(
      'fixed quote, memory, saved checkpoint and current question each survive exactly once',
      () async {
    await streamModel(client,
        provider: {
          'model': 'alias',
          'protocol': 'responses',
          'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
          'contextLimit': 2048
        },
        systemPrompt: 'fixture',
        messages: [
          {'role': 'user', 'content': 'saved-frontier moved-pin ${"长" * 8000}'},
          {'role': 'assistant', 'content': 'old-reply'},
          {'role': 'user', 'content': 'now-question'}
        ],
        memoryReferences: {0: 'remember-user'},
        pinnedReferences: {'moved-pin': 0},
        retainedSummary: 'saved-frontier',
        onDelta: (_) {});
    final prompt = jsonEncode(requests.single['input']);
    for (final value in [
      'saved-frontier',
      'moved-pin',
      'remember-user',
      'now-question'
    ]) {
      expect(value.allMatches(prompt), hasLength(1), reason: prompt);
    }
    expect(prompt, isNot(contains('old-reply')));
  });
}
