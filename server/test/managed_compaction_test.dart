import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  const sid = 'managed-compaction';
  const policyKey = 'autoCompact-v1';
  const statusKey = 'autoCompact-session-v1.$sid';
  const reportKey = 'autoCompact-result-v1.$sid';
  const summary = 'SYNTHETIC-CHECKPOINT';
  const answer = 'SYNTHETIC-READING-ANSWER';
  const currentQuestion = 'CURRENT-QUESTION-928';
  const marker = 'ORIGINAL-CHAPTER-204';
  const image = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIW2P4'
      'z8DwHwAFgAI/ScL6UAAAAABJRU5ErkJggg==';
  const policy = {
    'enabled': true,
    'stamp': 'policy-one',
    'route': 'default',
    'target': '',
    'useConversation': false,
    'output': 512,
    'retries': 0,
    'recent': 1,
    'trigger': 90,
    'release': 37.5,
    'material': 60000,
  };
  const timeout = Duration(seconds: 5);
  late Directory root;
  late AnxCloudApp app;
  late HttpServer server, model;
  late http.Client client;
  late Map<String, String> headers;
  late Completer<void> started, release;
  late List<Map> requests;
  late int inputTokens;
  late String summaryText;
  int? cacheRead;
  bool calculate = false;
  late bool hold, failSummary;
  Future<Map<String, String>> visit() async {
    final session = await app.auth
        .createWebSession(deviceName: 'browser', userAgent: 'test');
    return {
      'cookie': 'anx_session=${session.sessionToken}',
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  }

  Future<http.StreamedResponse> open(String method, String path,
      [Object? data]) {
    final request = http.Request(
        method, Uri.parse('http://127.0.0.1:${server.port}/api/$path'))
      ..headers.addAll(headers);
    if (data != null) request.body = jsonEncode(data);
    return client.send(request);
  }

  Future<String> call(String method, String path, [Object? data]) async {
    final res = await http.Response.fromStream(await open(method, path, data));
    final body = utf8.decode(res.bodyBytes);
    expect(res.statusCode, 200, reason: body);
    return body;
  }

  Future<Map> json(String method, String path, [Object? data]) async =>
      jsonDecode(await call(method, path, data));
  Future<Map> session() async =>
      (await json('GET', 'ai/sessions'))['sessions'].single;
  Future<Map> receipt(String submission) async =>
      (await json('GET', 'ai/turns?submissionId=$submission'))['turns'].single;
  Future<Map> state() async => (await json('GET', 'web/state'))['entries'];
  Future<Map> report({String? messageId}) async {
    for (var i = 0; i < 200; i++) {
      final value = (await state())[reportKey];
      if (value != null) {
        final result = jsonDecode(value);
        if (messageId == null || result['messageId'] == messageId)
          return result;
      }
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    fail('Background maintenance did not publish a result for $sid');
  }

  Future<void> put(String key, Object value) async {
    final previous = (await state())[key];
    await json('PATCH', 'web/state', {
      'updates': [
        {
          'key': key,
          'previous': previous,
          'value': value is String ? value : jsonEncode(value)
        }
      ]
    });
  }

  // Set times on the historical answers, not the current edit time. Each
  // request still uses the real Web cookie and the current library revision.
  Future<Map> seed({bool cold = false, int length = 40}) async {
    final stamp = DateTime.now()
        .subtract(Duration(minutes: cold ? 45 : 1))
        .millisecondsSinceEpoch;
    final saved = await json('PUT', 'ai/sessions/$sid', {
      'messages': [
        {
          'role': 'user',
          'id': 'old-question',
          'content': '$marker ${'章' * length}'
        },
        {
          'role': 'assistant',
          'id': 'old-answer',
          'content': 'Previous explanation.',
          'timestampMs': stamp - 1000
        },
        {
          'role': 'user',
          'id': 'recent-question',
          'content': 'A recent question'
        },
        {
          'role': 'assistant',
          'id': 'recent-answer',
          'content': 'A recent answer',
          'timestampMs': stamp
        },
      ]
    });
    expect(saved['session']['messages'].last['timestampMs'], stamp);
    return saved['session'];
  }

  Map submission(Map saved,
      {String id = 'maintenance-submit-01',
      bool picture = false,
      bool managed = true,
      String question = currentQuestion}) {
    final q = {'role': 'user', 'id': 'question-$id', 'content': question};
    return {
      'sessionId': sid,
      'submissionId': id,
      'revision': saved['revision'],
      'sessionWrite': {
        'id': sid,
        'revision': saved['revision'],
        'messages': [
          ...saved['messages'],
          {...q, if (picture) 'upload': image}
        ],
      },
      'scope': 'general',
      'messages': [q],
      if (managed) 'cloudMaintenance': true,
      if (picture) ...{
        'sendImage': true,
        'selectedText': 'CURRENT-ONLY-PASSAGE'
      },
    };
  }

  Future<Map> ask(Map payload) async {
    final sse = await call('POST', 'ai/chat/stream', payload).timeout(timeout);
    expect(sse, contains('event: started'));
    expect(sse, contains('event: done'),
        reason: sse.length < 1500 ? sse : sse.substring(sse.length - 1500));
    return jsonDecode(sse.split('event: done\ndata: ').last.split('\n').first);
  }

  List models() => requests.map((r) => r['model']).toList();

  setUp(() async {
    root = await Directory.systemTemp.createTemp('managed-compaction-');
    app = AnxCloudApp(dataDir: root.path);
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    model = await HttpServer.bind('127.0.0.1', 0);
    client = http.Client();
    headers = await visit();
    requests = [];
    started = Completer<void>();
    release = Completer<void>();
    inputTokens = 250;
    summaryText = summary;
    cacheRead = null;
    calculate = false;
    hold = failSummary = false;
    model.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      requests.add(body);
      final compress = body['model'] == 'compact';
      if (compress) {
        if (!started.isCompleted) started.complete();
        if (hold) await release.future;
      }
      req.response.headers.contentType = ContentType.json;
      if (!compress && calculate) {
        calculate = false;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'tool_calls': [
                  {
                    'id': 'private-call-42',
                    'type': 'function',
                    'function': {
                      'name': 'calculator',
                      'arguments': '{"expression":"6*7"}'
                    }
                  }
                ]
              },
              'finish_reason': 'tool_calls'
            }
          ]
        }));
      } else if (compress && failSummary) {
        req.response.statusCode = 503;
        req.response.write('{"error":"private upstream text"}');
      } else {
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': compress ? summaryText : answer
              }
            }
          ],
          'usage': {
            'prompt_tokens': compress ? 120 : inputTokens,
            if (!compress && cacheRead != null)
              'prompt_tokens_details': {'cached_tokens': cacheRead},
            'completion_tokens': 11
          },
        }));
      }
      await req.response.close();
    });
    await json('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'fixture',
        'providers': [
          {
            'id': 'fixture',
            'name': 'Local model',
            'apiKey': 'synthetic',
            'model': 'reader',
            'models': ['reader', 'second', 'compact'],
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${model.port}/v1',
            'contextLimit': 16384,
            'maxTokens': 512,
          }
        ],
        'taskDefaults': {
          'compression': {'id': 'fixture', 'model': 'compact'}
        },
      }
    });
    await put(policyKey, policy);
  });
  tearDown(() async {
    if (!release.isCompleted) release.complete();
    client.close();
    await server.close(force: true);
    await app.close();
    await model.close(force: true);
    await root.delete(recursive: true);
  });

  // The manual endpoint shares the session's compressor lock. A successful
  // probe proves the released background job has drained. It never writes
  // a summary. This avoids an arbitrary sleep before checking for late writes.
  Future<void> waitForIdle() async {
    final current = await session();
    for (var i = 0; i < 150; i++) {
      final reply =
          await http.Response.fromStream(await open('POST', 'ai/compress', {
        'sessionId': sid,
        'revision': current['revision'],
        'tip': current['activeTip'] ?? current['messages'].length - 1,
        'settings': {...policy, 'template': 'MANUAL_IDLE_PROBE'},
        'job': 'manual-idle-probe',
      }));
      if (reply.statusCode == 409 &&
          jsonDecode(reply.body)['error'] == 'compression_busy') {
        await Future<void>.delayed(const Duration(milliseconds: 15));
        continue;
      }
      expect(reply.statusCode, 200, reason: reply.body);
      expect(jsonEncode(requests.last), contains('MANUAL_IDLE_PROBE'));
      return;
    }
    fail('Background compressor did not drain');
  }

  for (final cold in [false, true]) {
    test(
        '${cold ? "cold" : "warm"} Web turn uses the previous answer time and keeps current material private',
        () async {
      final old = await seed(cold: cold, length: 8100);
      final done = await ask(submission(old, picture: true));
      final row = await receipt('maintenance-submit-01');
      expect(row['status'], 'done');
      expect(row['messageId'], done['messageId']);
      final saved = row['session'];
      expect(saved['revision'], done['revision']);
      expect(saved['messages'].last['content'], answer);
      expect(
          saved['messages'].first['content'], old['messages'].first['content']);
      expect(models(), cold ? ['compact', 'reader'] : ['reader']);
      final main = jsonEncode(requests.last);
      expect(main, contains(currentQuestion));
      expect(main, contains('CURRENT-ONLY-PASSAGE'));
      expect(main, contains(image));
      if (cold) {
        final material = jsonEncode(requests.first);
        expect(material, contains(marker));
        expect(material, isNot(contains(currentQuestion)));
        expect(material, isNot(contains('CURRENT-ONLY-PASSAGE')));
        expect(material, isNot(contains(image)));
        expect(main, contains(summary));
        expect(main, isNot(contains(marker)));
        expect(saved['contextSummary']['throughId'], 'old-answer');
        expect(saved['contextSummary']['text'], summary);
        final result = await report();
        expect(result['managed'], true);
        expect(result['applied'], 'cold');
        expect(result['messageId'], done['messageId']);
        expect(result['revision'], done['revision']);
      } else {
        expect(main, contains(marker));
        expect(main, isNot(contains(summary)));
        expect(saved['contextSummary'], isNull);
      }
    });
  }

  for (final incomplete in ['unanswered', 'interrupted']) {
    test('cold history before an $incomplete tail keeps that tail uncompressed',
        () async {
      // The interrupted case only reaches the cold threshold if the
      // retained tail is charged to the budget, without entering the summary.
      final old = await seed(
          cold: true, length: incomplete == 'interrupted' ? 2000 : 8100);
      final previous = (await json('PUT', 'ai/sessions/$sid', {
        ...old,
        'messages': [
          ...old['messages'],
          {'id': 'pending-user', 'role': 'user', 'content': 'TAIL-QUESTION'},
          if (incomplete == 'interrupted')
            {
              'id': 'stopped-answer',
              'role': 'assistant',
              'content': 'TAIL-PARTIAL${'尾' * 6200}',
              'interruption': 'stopped',
              'timestampMs': DateTime.now().millisecondsSinceEpoch,
            }
        ]
      }))['session'];
      await ask(submission(previous));
      expect(models(), ['compact', 'reader']);
      expect(jsonEncode(requests.first), contains(marker));
      expect(jsonEncode(requests.first), isNot(contains('TAIL-')));
      expect(jsonEncode(requests.first), isNot(contains(currentQuestion)));
      final main = jsonEncode(requests.last);
      expect(main, contains(summary));
      expect(main, contains('TAIL-QUESTION'));
      if (incomplete == 'interrupted') expect(main, contains('TAIL-PARTIAL'));
      expect(main, contains(currentQuestion));
      expect((await session())['contextSummary']['throughId'], 'old-answer');
      expect((await report())['applied'], 'cold');
    });
  }

  test('warm turn above the normal trigger compresses before calling chat',
      () async {
    final old = await seed(length: 14900);
    final done = await ask(submission(old));
    expect(models(), ['compact', 'reader']);
    expect(jsonEncode(requests.first), isNot(contains(currentQuestion)));
    expect(jsonEncode(requests.last), contains(summary));
    final result = await report();
    expect(result['applied'], 'before');
    expect(result['revision'], done['revision']);
    expect((await session())['contextSummary']['text'], summary);
  });

  test('selected cold branch excludes a newer sibling and its summary',
      () async {
    final old = await seed(cold: true, length: 8100);
    final edit = (await json('PUT', 'ai/sessions/$sid', {
      ...old,
      'editMessageId': 'recent-question',
      'continueFrom': 3,
      'messages': [
        ...old['messages'],
        {'id': 'other-q', 'role': 'user', 'content': 'SIBLING-QUESTION'}
      ],
    }))['session'];
    final branched = (await json('PUT', 'ai/sessions/$sid', {
      ...edit,
      'continueFrom': 4,
      'messages': [
        ...edit['messages'],
        {
          'id': 'other-a',
          'role': 'assistant',
          'content': 'SIBLING-ANSWER',
          'timestampMs': DateTime.now().millisecondsSinceEpoch,
        }
      ],
      'contextSummary': {'throughId': 'other-a', 'text': 'SIBLING-RECAP'}
    }))['session'];
    expect(branched['leaves'], [3, 5]);
    expect(branched['activeTip'], 5);
    final payload = submission(branched);
    payload['sessionWrite']['continueFrom'] = 3;
    await ask(payload);
    expect(models(), ['compact', 'reader']);
    expect(jsonEncode(requests), isNot(contains('SIBLING-')));
    expect(jsonEncode(requests.first), contains(marker));
    expect(jsonEncode(requests.last), contains(summary));
    final saved = await session();
    expect(saved['messages'][6]['parent'], 3);
    expect(saved['messages'][5]['content'], 'SIBLING-ANSWER');
    expect(saved['contextSummary']['throughId'], 'old-answer');
    expect((await report())['applied'], 'cold');
  });

  test('invalid policy or a stopped shared task never borrows the chat model',
      () async {
    final old = await seed(cold: true, length: 8100);
    await put(policyKey, {...policy, 'trigger': 12, 'release': 45});
    await ask(submission(old));
    expect(models(), ['reader']);
    final next = await session();
    await put(policyKey,
        {...policy, 'stamp': 'policy-two', 'trigger': 20, 'release': 10});
    await json('PUT', 'services/config', {
      'ai': {
        'taskDefaults': {'compression': null}
      }
    });
    await ask(submission(next, id: 'shared-task-stopped'));
    expect(models(), ['reader', 'reader']);
    expect((await session())['contextSummary'], isNull);
  });

  test('a failed cold summary leaves raw history available to chat', () async {
    failSummary = true;
    final old = await seed(cold: true, length: 8100);
    final done = await ask(submission(old));
    expect(models(), ['compact', 'reader']);
    expect(jsonEncode(requests.last), contains(marker));
    expect(jsonEncode(requests.last), isNot(contains('private upstream text')));
    final saved = await session();
    expect(saved['messages'].last['content'], answer);
    expect(saved['revision'], done['revision']);
    expect(saved['contextSummary'], isNull);
    final result = await report();
    expect(result['failed'], true);
    expect(result['checkpoint'], isNull);
  });

  for (final mode in ['off', 'paused', 'legacy', 'cold-disabled']) {
    test('$mode does not call the summarizer even for old history', () async {
      final old = await seed(cold: true, length: 8100);
      if (mode == 'off') await put(policyKey, {...policy, 'enabled': false});
      if (mode == 'paused') await put(statusKey, 'paused.toggle.test');
      if (mode == 'cold-disabled')
        await put(policyKey, {...policy, 'coldAfter': 0});
      if (mode != 'cold-disabled') inputTokens = 15300;
      await ask(submission(old, managed: mode != 'legacy'));
      expect((await session())['contextSummary'], isNull);
      if (mode == 'cold-disabled') {
        final status = await report();
        expect(status['decisions'].first['reason'], 'below');
        expect(status['decisions'].first.containsKey('cacheReadTokens'), false);
      } else {
        expect((await state())[reportKey], isNull);
        expect((await receipt('maintenance-submit-01'))['compaction'], isNull);
      }
      expect(models(), ['reader']);
      expect(jsonEncode(requests.single), contains(marker));
    });
  }
  test(
      'a held after-turn summary cannot delay done, replay or a second browser',
      () async {
    hold = true;
    inputTokens = 15300;
    final old = await seed();
    await put(statusKey, 'active.toggle.first');
    final payload = submission(old);
    final done = await ask(payload);
    expect(done['managedCompression'], true);
    await started.future.timeout(timeout);
    expect(models(), ['reader', 'compact']);
    expect(jsonEncode(requests.last), contains(marker));
    expect(release.isCompleted, false);
    final saved = await session();
    expect(saved['messages'].last['id'], done['messageId']);
    expect(saved['messages'].last['content'], answer);
    expect(saved['revision'], done['revision']);
    expect(saved['contextSummary'], isNull);
    final replay =
        await call('POST', 'ai/chat/stream', payload).timeout(timeout);
    expect(replay, contains('"status":"done"'));
    expect(models(), ['reader', 'compact']);
    headers = await visit();
    final cursor = (await json('GET', 'web/state'))['revision'];
    release.complete();
    final result = await report();
    expect(result['managed'], true);
    expect(result['reason'], 'after');
    expect(result['policyStamp'], 'policy-one');
    expect(result['sessionStamp'], 'active.toggle.first');
    expect(result['revision'], done['revision']);
    expect(result['messageId'], done['messageId']);
    expect(result['checkpoint']['text'], summary);
    expect(
        saved['messages'].any((m) =>
            m['role'] == 'assistant' &&
            m['id'] == result['checkpoint']['throughId']),
        true);
    final delta = await json('GET', 'web/state?since=$cursor');
    expect(delta['revision'], greaterThan(cursor));
    expect(jsonDecode(delta['entries'][reportKey]), result);
    expect(await session(), saved);
    expect(models(), ['reader', 'compact']);
  });

  for (final batches in [1, 2]) {
    test(
        'after-turn usage survives the next report without retaining temporary data ($batches batches)',
        () async {
      if (batches == 2) await put(policyKey, {...policy, 'batch': 1});
      hold = true;
      inputTokens = 15300;
      const firstId = 'maintenance-submit-01';
      final done = await ask(submission(await seed()));
      await started.future.timeout(timeout);
      final initial = await receipt(firstId);
      expect(initial['compaction'], isNull);
      expect(initial['unread'], isTrue);
      await json('POST', 'ai/turns/read', {
        'submissionId': firstId,
        'seq': initial['seq'],
      });
      final refresh = app.eventBus
          .subscribe(currentSeq: app.db.latestSeq)
          .map(utf8.decode)
          .firstWhere((frame) => frame.startsWith('event: ai-turns'))
          .timeout(timeout);
      release.complete();
      final ready = await report(messageId: done['messageId']);
      expect(await refresh, 'event: ai-turns\ndata: read\n\n');
      expect(ready['checkpoint']['text'], summary);
      final after = ready['decisions'].last;
      expect(after['stage'], 'after');
      expect(after['action'], 'prepared');
      expect(after['usage']['inputTokens'], batches * 120);
      expect(after['usage']['outputTokens'], batches * 11);
      expect(after['usage']['requestCount'], batches);
      expect(after['usage']['requests'], hasLength(batches));
      for (var index = 0; index < batches; index++) {
        final item = after['usage']['requests'][index];
        expect(item['request'], index + 1);
        expect(item['inputTokens'], 120);
        expect(item['outputTokens'], 11);
      }
      final fresh = await receipt(firstId);
      expect(fresh['compaction'], {
        'decisions': [after]
      });
      expect(fresh['revision'], done['revision']);
      expect(fresh['unread'], isFalse);
      expect(fresh['seq'], initial['seq']);
      expect(fresh['updatedAtMs'], initial['updatedAtMs']);
      final data = jsonEncode(fresh['compaction']);
      for (final text in [
        summary,
        marker,
        currentQuestion,
        'checkpoint',
        'recalled',
        'handoff',
        'policyStamp',
        'sessionStamp'
      ]) {
        expect(data, isNot(contains(text)));
      }

      headers = await visit();
      inputTokens = 120;
      const secondId = 'maintenance-submit-02';
      final next = await ask(submission(await session(), id: secondId));
      final updated = await report(messageId: next['messageId']);
      expect(updated['messageId'], isNot(done['messageId']));
      final turns =
          (await json('GET', 'ai/turns?sessionId=$sid'))['turns'] as List;
      expect(turns.first['submissionId'], secondId);
      expect(turns.first['compaction']['decisions'].single,
          updated['decisions'].last);
      expect(turns.last['submissionId'], firstId);
      expect(turns.last['compaction'], fresh['compaction']);
      expect((await receipt(firstId))['compaction'], fresh['compaction']);
      expect((await receipt(firstId))['unread'], isFalse);
    });
  }

  test('a fresh checkpoint does not turn removed text into fixed overhead',
      () async {
    final old = await seed(length: 12000);
    inputTokens = 14800;
    await ask(submission(old));
    final ready = await report();
    expect(ready['checkpoint']['throughId'], 'old-answer');
    final saved = await session();
    expect(models(), ['reader', 'compact']);
    final payload =
        submission(saved, id: 'after-long-history', question: 'Continue');
    payload['sessionWrite']['contextSummary'] = ready['checkpoint'];
    inputTokens = 3000;
    await ask(payload);
    expect(models(), ['reader', 'compact', 'reader']);
    expect(jsonEncode(requests.last), contains('A recent answer'));
    expect(jsonEncode(requests.last), contains(summary));
    expect(jsonEncode(requests.last), isNot(contains(marker)));
    expect(saved['messages'].last['usage']['historyInputTokens'],
        inInclusiveRange(12000, 12500));
  });

  for (final paused in [true, false]) {
    test(
        'recall remains visible when automatic summaries are ${paused ? "paused" : "off"}',
        () async {
      final old = await seed();
      await put(policyKey, {...policy, 'enabled': paused, 'recall': true});
      if (paused) await put(statusKey, 'paused.keep-recall');
      final saved = (await json('PUT', 'ai/sessions/$sid', {
        ...old,
        'contextSummary': {'throughId': 'old-answer', 'text': summary}
      }))['session'];
      final payload = submission(saved, question: 'Tell me about ORIGINAL');
      payload['recall'] = {'material': 60000, 'release': 37.5};
      inputTokens = 15300;
      final done = await ask(payload);
      expect(done['recalled'], [
        ['old-question', 'old-answer']
      ]);
      expect((await report())['recalled'], done['recalled']);
      expect(models(), ['reader']);
    });
  }

  test(
      'another browser can commit a finished checkpoint with its next question',
      () async {
    inputTokens = 15300;
    await ask(submission(await seed()));
    headers = await visit();
    final ready = await report();
    final old = await session();
    expect(ready['revision'], old['revision']);
    expect(ready['messageId'], old['messages'].last['id']);
    expect(old['contextSummary'], isNull);
    final payload =
        submission(old, id: 'next-managed-submit', question: 'FOLLOW-UP');
    payload['sessionWrite']['contextSummary'] = ready['checkpoint'];
    inputTokens = 250;
    await ask(payload);
    expect(models(), ['reader', 'compact', 'reader']);
    final main = jsonEncode(requests.last);
    expect(main, contains('FOLLOW-UP'));
    expect(main, contains(summary));
    expect(main, isNot(contains(marker)));
    final saved = await session();
    expect(saved['contextSummary'], ready['checkpoint']);
    expect(
        saved['messages'].first['content'], old['messages'].first['content']);
    expect(saved['messages'].length, old['messages'].length + 2);
  });

  test(
      'a recent tool receipt travels to chat for two turns without entering a checkpoint or making a paid handoff request',
      () async {
    await put(policyKey, {...policy, 'handoffTurns': 2});
    await put('tool-defaults-v1', {'calculator': true});
    final initial = submission(await seed(), question: 'Please calculate');
    initial['grants'] = ['calculator'];
    calculate = true;
    final original = await ask(initial);
    expect(models(), ['reader', 'reader']);
    expect(jsonEncode(requests.last), contains('6*7'));
    final saved = await session();
    expect(saved['messages'].last['toolSteps'].single['result'], 42);
    headers = await visit();
    for (var age = 1; age <= 3; age++) {
      final previous = await session();
      inputTokens = age == 2 ? 15200 : 250;
      final done = await ask(submission(previous,
          id: 'handoff-submit-0$age', question: 'Continue $age'));
      final stored = await session();
      final message = stored['messages'].last;
      final model =
          jsonEncode(requests.lastWhere((req) => req['model'] == 'reader'));
      final handoff = message['usage']['compaction']['handoff'];
      if (age <= 2) {
        expect(handoff, {
          'throughId': original['messageId'],
          'remaining': 2 - age,
          'used': true
        });
        expect(model, contains('近期工具交接'));
        expect(model, contains('6*7'));
        expect(model, isNot(contains('private-call-42')));
      } else {
        expect(handoff, isNull);
        expect(model, isNot(contains('近期工具交接')));
        expect(model, isNot(contains('6*7')));
      }
      expect(jsonEncode(stored), isNot(contains('近期工具交接')));
      if (age == 2) {
        for (var i = 0; i < 200; i++) {
          final latest = await report();
          if (latest['messageId'] == done['messageId']) {
            expect(latest['decisions'].last['usage']['inputTokens'], 120);
            expect(latest['handoff'], handoff);
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(models().where((name) => name == 'compact'), hasLength(1));
        final batch =
            jsonEncode(requests.lastWhere((req) => req['model'] == 'compact'));
        expect(batch, isNot(contains('6*7')));
        expect(batch, isNot(contains('近期工具交接')));
      }
    }
    expect(models().where((name) => name == 'reader'), hasLength(5));
  });

  for (final overWindow in [false, true]) {
    test(
        'a rapid continuation cancels an older outlet and ${overWindow ? "reclaims its slot before overflow" : "does not wait on a warm prefix"}',
        () async {
      hold = true;
      inputTokens = 15300;
      cacheRead = 12000;
      final initial = await ask(submission(await seed()));
      await started.future.timeout(timeout);
      final previous = await session();
      expect(previous['messages'].last['id'], initial['messageId']);
      expect(models(), ['reader', 'compact']);
      expect(release.isCompleted, false);
      headers = await visit();
      // The first HTTP stub remains parked. Any new summary can complete.
      hold = false;
      inputTokens = 120;
      cacheRead = null;
      final payload = submission(previous,
          id: 'rapid-second-question',
          question: overWindow ? 'next ${"章" * 1400}' : 'next');
      final next = await ask(payload);
      expect(release.isCompleted, false,
          reason: 'stale request must not block chat');
      final latest = await session();
      final decision =
          latest['messages'].last['usage']['compaction']['decisions'].first;
      if (overWindow) {
        expect(decision['reason'], 'window');
        expect(models(), ['reader', 'compact', 'compact', 'reader']);
        expect(jsonEncode(requests.last), contains(summary));
        expect(latest['contextSummary'], isNotNull);
      } else {
        expect(decision['reason'], 'warm');
        expect(models(), ['reader', 'compact', 'reader']);
        expect(jsonEncode(requests.last), contains(marker));
        expect(latest['contextSummary'], isNull);
      }
      release.complete();
      final status = await report();
      expect(status['messageId'], next['messageId']);
      expect(status['revision'], next['revision']);
      expect(status['checkpoint'], isNull);
      expect((await receipt('maintenance-submit-01'))['compaction'], isNull);
      final current = await receipt('rapid-second-question');
      expect(
          current['compaction']['decisions'].single, status['decisions'].last);
      expect((await session())['messages'], latest['messages']);
    });
  }

  test(
      'equal-length siblings cannot exchange a prepared checkpoint even when a stale browser echoes it',
      () async {
    final old = await seed();
    final branch = (await json('PUT', 'ai/sessions/$sid', {
      ...old,
      'editMessageId': 'recent-question',
      'continueFrom': 3,
      'messages': [
        ...old['messages'],
        {'id': 'branch-q', 'role': 'user', 'content': 'A recent question'},
      ]
    }))['session'];
    final branched = (await json('PUT', 'ai/sessions/$sid', {
      ...branch,
      'continueFrom': 4,
      'messages': [
        ...branch['messages'],
        {'id': 'branch-a', 'role': 'assistant', 'content': 'A recent answer'}
      ]
    }))['session'];
    expect(branched['leaves'], [3, 5]);
    final first = submission(branched);
    first['sessionWrite']['continueFrom'] = 5;
    inputTokens = 15300;
    await ask(first);
    final ready = await report();
    final checkpoint = ready['checkpoint'];
    expect(checkpoint, isNotNull);
    final before = await session();
    final second = submission(before, id: 'other-branch-continued');
    second['sessionWrite']['continueFrom'] = 3;
    second['sessionWrite']['contextSummary'] = checkpoint;
    inputTokens = 120;
    await ask(second);
    final next = await session();
    expect(next['messages'][8]['parent'], 3);
    expect(jsonEncode(requests.last), contains(marker));
    expect(jsonEncode(requests.last), isNot(contains(summary)));
    expect(next['contextSummary'], isNull);
    expect(next['contextSummaries'], isNull,
        reason: 'stale result must never become an archived checkpoint');
  });

  for (final option in ['pause-ui', 'clear-ui', 'pause-recall']) {
    test('a stale browser cannot reinstate a discarded checkpoint ($option)',
        () async {
      inputTokens = 15300;
      await ask(submission(await seed()));
      final ready = await report();
      expect(ready['checkpoint'], isNotNull);
      final previous = await session();
      final payload =
          submission(previous, id: 'ui-race-$option', question: 'Continue');
      payload['sessionWrite']['contextSummary'] = ready['checkpoint'];
      final original = headers;
      headers = await visit();
      final entries = await state();
      final stamp = option == 'clear-ui'
          ? 'active.clear.other-tab'
          : 'paused.toggle.other-tab';
      final replacement = Map.from(ready)
        ..remove('checkpoint')
        ..remove('failed')
        ..['sessionStamp'] = stamp;
      // The Web client changes the stamp and removes either the whole
      // report or its pending checkpoint in a single transaction.
      await json('PATCH', 'web/state', {
        'updates': [
          {'key': statusKey, 'previous': entries[statusKey], 'value': stamp},
          {
            'key': reportKey,
            'previous': entries[reportKey],
            'value': option == 'pause-recall' ? jsonEncode(replacement) : null
          }
        ]
      });
      expect((await state())[statusKey], stamp);
      if (option != 'pause-recall') expect((await state())[reportKey], isNull);
      headers = original;
      inputTokens = 120;
      summaryText = 'FRESH-CHECKPOINT';
      await ask(payload);
      final record = await session();
      final chat =
          jsonEncode(requests.lastWhere((req) => req['model'] == 'reader'));
      if (option == 'clear-ui') {
        // Clearing discards the old checkpoint without disabling the
        // threshold. The next preflight must rebuild from the originals.
        expect(models(), ['reader', 'compact', 'compact', 'reader']);
        expect(jsonEncode(requests[2]), contains(marker));
        expect(jsonEncode(requests[2]), isNot(contains(summary)));
        expect(record['contextSummary']['text'], summaryText);
        expect(chat, contains(summaryText));
      } else {
        expect(models(), ['reader', 'compact', 'reader']);
        expect(record['contextSummary'], isNull);
        expect(record['contextSummaries'], isNull);
        expect(chat, contains(marker));
      }
      expect(jsonEncode(record), isNot(contains(summary)));
      expect(chat, isNot(contains(summary)));
    });
  }

  for (final echo in ['stale', 'null', 'forged-archive']) {
    test(
        'managed appends keep the verified manual checkpoint despite a browser $echo',
        () async {
      final original = await seed();
      const checkpoint = {
        'throughId': 'old-answer',
        'text': 'REBUILT-SERVER-SUMMARY'
      };
      final saved = (await json('PUT', 'ai/sessions/$sid', {
        ...original,
        'contextSummary': checkpoint,
      }))['session'];
      await put(statusKey, 'paused.keep-committed');
      final payload = submission(saved);
      const unverified = {
        'throughId': 'recent-answer',
        'text': 'BROWSER-SUMMARY'
      };
      if (echo == 'forged-archive') {
        payload['sessionWrite']['contextSummaries'] = [unverified];
      } else {
        payload['sessionWrite']['contextSummary'] =
            echo == 'null' ? null : unverified;
      }
      await ask(payload);
      final latest = await session();
      expect(latest['contextSummary'], checkpoint);
      expect(jsonEncode(latest), isNot(contains('BROWSER-SUMMARY')));
      final chat = jsonEncode(requests.single);
      expect(chat, contains('REBUILT-SERVER-SUMMARY'));
      expect(chat, contains('A recent answer'));
      expect(chat, isNot(contains('BROWSER-SUMMARY')));
      expect(chat, isNot(contains(marker)));
      final cleared = (await json('PUT', 'ai/sessions/$sid', {
        ...latest,
        'contextSummary': null,
      }))['session'];
      expect(cleared['contextSummary'], isNull);
      expect(cleared['messages'], latest['messages']);
    });
  }

  for (final option in ['adopt', 'clear', 'pause', 'changed-policy']) {
    test(
        'a background checkpoint is validated before a second browser appends ($option)',
        () async {
      inputTokens = 15300;
      await ask(submission(await seed()));
      final ready = await report();
      expect(ready['checkpoint'], isNotNull);
      final previous = await session();
      headers = await visit();
      final payload = submission(previous,
          id: 'other-device-$option', question: 'Continue');
      switch (option) {
        case 'clear':
          payload['sessionWrite']['contextSummary'] = null;
          await put(statusKey, 'active.clear.other-tab');
          await put(policyKey, {...policy, 'enabled': false});
        case 'pause':
          payload['sessionWrite']['contextSummary'] = ready['checkpoint'];
          await put(statusKey, 'paused.toggle.other-tab');
        case 'changed-policy':
          payload['sessionWrite']['contextSummary'] = ready['checkpoint'];
          await put(
              policyKey, {...policy, 'stamp': 'new-policy', 'trigger': 100});
      }
      inputTokens = 120;
      await ask(payload);
      final record = await session();
      final chat =
          jsonEncode(requests.lastWhere((req) => req['model'] == 'reader'));
      if (option == 'adopt') {
        expect(record['contextSummary'], ready['checkpoint']);
        expect(chat, contains(summary));
        expect(chat, isNot(contains(marker)));
        expect(models(), ['reader', 'compact', 'reader']);
      } else {
        expect(record['contextSummary'], isNull);
        expect(chat, contains(marker));
        expect(chat, isNot(contains(summary)));
      }
    });
  }

  for (final option in [
    'hit',
    'unknown',
    'miss',
    'at-limit',
    'role-change',
    'model-change'
  ]) {
    test(
        'an actual previous cache hit defers work only below the hard window ($option)',
        () async {
      inputTokens = 12000;
      cacheRead = option == 'unknown'
          ? null
          : option == 'miss'
              ? 0
              : 9500;
      await ask(submission(await seed()));
      final previous = await session();
      final first = await report();
      expect(first['checkpoint'], isNull);
      expect(models(), ['reader']);
      final usage = previous['messages'].last['usage'];
      expect(usage['compaction']['cacheScope'], isA<String>());
      expect(usage['firstCacheReadTokens'], cacheRead);
      final payload = submission(previous,
          id: 'cache-sample-$option',
          question: 'Follow up ${'章' * (option == 'at-limit' ? 4600 : 2600)}');
      if (option == 'role-change') payload['rolePrompt'] = 'another role';
      if (option == 'model-change') {
        payload['providerId'] = 'fixture';
        payload['model'] = 'second';
      }
      final changed = option == 'role-change' || option == 'model-change';
      inputTokens = changed ? 3050 : 14900;
      cacheRead = null;
      final done = await ask(payload);
      final saved = await session();
      final decision =
          saved['messages'].last['usage']['compaction']['decisions'].first;
      expect(decision['stage'], 'before');
      expect(
          decision['cacheReadTokens'],
          option == 'unknown' || changed
              ? null
              : option == 'miss'
                  ? 0
                  : 9500);
      if (changed) {
        expect(decision['inputTokens'], isNull);
        expect(decision['reason'], 'below', reason: decision.toString());
        expect(decision['action'], 'skipped');
        expect(models(),
            ['reader', option == 'model-change' ? 'second' : 'reader']);
        expect(jsonEncode(requests.last), contains(marker));
        expect(saved['contextSummary'], isNull);
      } else if (option == 'hit') {
        expect(decision['reason'], 'warm', reason: decision.toString());
        expect(decision['action'], 'deferred');
        expect(models().take(2), ['reader', 'reader']);
        expect(jsonEncode(requests[1]), contains(marker));
        expect(saved['contextSummary'], isNull);
      } else {
        expect(decision['reason'], option == 'at-limit' ? 'window' : 'trigger',
            reason: decision.toString());
        expect(models().take(3), ['reader', 'compact', 'reader']);
        expect(jsonEncode(requests[2]), contains(summary));
        expect(saved['contextSummary'], isNotNull);
      }
      Map details = first;
      for (var i = 0;
          i < 200 && details['messageId'] != done['messageId'];
          i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        details = await report();
      }
      expect(details['messageId'], done['messageId']);
      expect(details['decisions'].first, decision);
      if (option == 'hit') {
        expect(details['decisions'].last['stage'], 'after');
        expect(details['checkpoint'], isNotNull);
        expect(models(), ['reader', 'reader', 'compact']);
      }
    });
  }

  test(
      'pausing cold preparation cancels only compression, keeping the chat usable',
      () async {
    hold = true;
    final old = await seed(cold: true, length: 8100);
    final pending = ask(submission(old));
    await started.future.timeout(timeout);
    headers = await visit();
    await put(statusKey, 'paused.toggle.peer');
    release.complete();
    final done = await pending;
    expect(models(), ['compact', 'reader']);
    final main = jsonEncode(requests.last);
    expect(main, contains(marker));
    expect(main, isNot(contains(summary)));
    final saved = await session();
    expect(saved['revision'], done['revision']);
    expect(saved['messages'].last['content'], answer);
    expect(saved['contextSummary'], isNull);
    expect((await state())[reportKey], isNull);
  });

  test('after-turn work survives detaching the original event stream',
      () async {
    hold = true;
    inputTokens = 15300;
    final payload = submission(await seed());
    final stream = await open('POST', 'ai/chat/stream', payload);
    expect(stream.statusCode, 200);
    final first = await stream.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    expect(first, 'event: started');
    await started.future.timeout(timeout);
    headers = await visit();
    final row = await receipt(payload['submissionId']);
    expect(row['status'], 'done');
    expect(row['session']['messages'].last['content'], answer);
    release.complete();
    final result = await report();
    expect(result['messageId'], row['messageId']);
    expect(result['checkpoint']['text'], summary);
    expect(models(), ['reader', 'compact']);
  });

  test(
      'a failed after-turn summary publishes a safe failure and leaves the answer intact',
      () async {
    inputTokens = 15300;
    failSummary = true;
    final done = await ask(submission(await seed()));
    final result = await report();
    expect(result['managed'], true);
    expect(result['failed'], true);
    expect(result['revision'], done['revision']);
    expect(result['messageId'], done['messageId']);
    expect(result['checkpoint'], isNull);
    expect(jsonEncode(result), isNot(contains('private upstream text')));
    expect(jsonEncode(result), isNot(contains(marker)));
    final row = await receipt('maintenance-submit-01');
    expect(row['status'], 'done');
    final decision = row['compaction']['decisions'].single;
    expect(decision['stage'], 'after');
    expect(decision['action'], 'failed');
    expect(decision, result['decisions'].last);
    expect(jsonEncode(row['compaction']),
        isNot(contains('private upstream text')));
    expect(row['session']['messages'].last['content'], answer);
    expect(row['session']['contextSummary'], isNull);
    expect(models(), ['reader', 'compact']);
  });

  test('stop during cold preflight prevents a late summary and chat dispatch',
      () async {
    hold = true;
    final payload = submission(await seed(cold: true, length: 8100));
    final reply = call('POST', 'ai/chat/stream', payload);
    await started.future.timeout(timeout);
    final row = await receipt(payload['submissionId']);
    expect(row['status'], 'running');
    expect(row['canStop'], true);
    await json('POST', 'ai/chat/stop', {'requestId': row['requestId']});
    final sse = await reply.timeout(timeout);
    expect(sse, contains('event: stopped'));
    release.complete();
    expect(models(), ['compact']);
    final end = await receipt(payload['submissionId']);
    expect(end['status'], 'stopped');
    expect(end['session']['messages'].last['content'], currentQuestion);
    expect(end['session']['contextSummary'], isNull);
    expect((await state())[reportKey], isNull);
  });

  for (final change in [
    'off',
    'pause',
    'clear',
    'manual',
    'branch',
    'logout',
    'config'
  ]) {
    test(
        '$change during a late after-turn request prevents stale checkpoint publication',
        () async {
      hold = true;
      inputTokens = 15300;
      final done = await ask(submission(await seed()));
      await started.future.timeout(timeout);
      expect(models(), ['reader', 'compact']);
      if (change == 'logout') await json('POST', 'auth/logout');
      headers = await visit();
      final saved = await session();
      expect(saved['revision'], done['revision']);
      switch (change) {
        case 'config':
          await json('PUT', 'services/config', {
            'ai': {'rpm': 50}
          });
        case 'off':
          await put(
              policyKey, {...policy, 'stamp': 'policy-two', 'enabled': false});
        case 'pause':
          await put(statusKey, 'paused.toggle.second');
        case 'clear':
          await put(statusKey, 'active.clear.second');
        case 'manual':
          await json('PUT', 'ai/sessions/$sid', {
            ...saved,
            'contextSummary': {
              'throughId': 'old-answer',
              'text': 'reader summary'
            }
          });
        case 'branch':
          final edited = await json('PUT', 'ai/sessions/$sid', {
            ...saved,
            'editMessageId': 'recent-question',
            'continueFrom': saved['messages'].length - 1,
            'messages': [
              ...saved['messages'],
              {'role': 'user', 'id': 'branch-question', 'content': 'New branch'}
            ]
          });
          expect(edited['session']['leaves'], hasLength(2));
          expect(edited['session']['activeTip'], saved['messages'].length);
      }
      final before = await session();
      final previousReport = (await state())[reportKey];
      release.complete();
      await waitForIdle();
      expect(await session(), before);
      expect((await state())[reportKey], previousReport);
      expect((await receipt('maintenance-submit-01'))['compaction'], isNull);
      expect(
          before['messages'].any(
              (m) => m['id'] == done['messageId'] && m['content'] == answer),
          true);
      expect(models(), ['reader', 'compact', 'compact']);
    });
  }
}
