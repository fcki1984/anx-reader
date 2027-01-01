import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer server;
  late HttpServer provider;
  late http.Client client;
  late String base;
  late Map<String, String> headers;
  var providerCalls = 0;
  Future<http.Response> Function(HttpRequest request, Map body)? onProvider;
  Future<void> Function(HttpRequest request, Map body)? onProviderStream;

  Future<void> configure() async {
    final response = await client.put(Uri.parse('$base/api/services/config'),
        headers: headers,
        body: jsonEncode({
          'ai': {
            'activeProviderId': 'fixture',
            'providers': [
              {
                'id': 'fixture',
                'name': 'Local test model',
                'protocol': 'responses',
                'baseUrl': 'http://127.0.0.1:${provider.port}/v1',
                'model': 'synthetic',
              }
            ]
          }
        }));
    expect(response.statusCode, 200, reason: response.body);
  }

  Future<http.Response> request(
    String method,
    String path, [
    Object? body,
    Map<String, String>? query,
  ]) async {
    final parsed = Uri.parse('$base/api/$path');
    final uri =
        parsed.replace(queryParameters: query ?? parsed.queryParameters);
    final req = http.Request(method, uri)..headers.addAll(headers);
    if (body != null) req.body = jsonEncode(body);
    return http.Response.fromStream(await client.send(req));
  }

  Map<String, dynamic> sessionPayload({
    String sessionId = 'turn-session',
    String questionId = 'question-1',
    String question = '合成问题：这轮应保存到云库吗？',
    String submissionId = '0123456789abcdef0123456789abcdef',
  }) =>
      {
        'submissionId': submissionId,
        'sessionId': sessionId,
        'revision': 0,
        'sessionWrite': {
          'id': sessionId,
          'messages': [
            {'role': 'user', 'id': questionId, 'content': question}
          ],
          'revision': 0,
        },
        'messages': [
          {'role': 'user', 'id': questionId, 'content': question}
        ],
        'scope': 'general',
      };

  Map<String, dynamic> completed(String text) => {
        'type': 'response.completed',
        'response': {
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': text}
              ]
            }
          ]
        }
      };

  String event(Map<String, dynamic> value) => 'data: ${jsonEncode(value)}\n\n';

  http.Response eventResponse(Map<String, dynamic> value) =>
      http.Response.bytes(
        utf8.encode(event(value)),
        200,
        headers: {'content-type': 'text/event-stream; charset=utf-8'},
      );

  Future<void> waitForTurn(
    String submissionId,
    bool Function(Map<String, dynamic>) predicate,
  ) async {
    for (var i = 0; i < 100; i++) {
      final response = await request(
          'GET', 'ai/turns', null, {'submissionId': submissionId});
      expect(response.statusCode, 200, reason: response.body);
      final rows = (jsonDecode(response.body)['turns'] as List)
          .cast<Map<String, dynamic>>();
      if (rows.isNotEmpty && predicate(rows.single)) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('turn $submissionId did not reach expected state');
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('anx-ai-turns-test-');
    app = AnxCloudApp(dataDir: '${root.path}/cloud');
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    provider = await HttpServer.bind('127.0.0.1', 0);
    client = http.Client();
    base = 'http://127.0.0.1:${server.port}';
    final device = await app.auth
        .issueDeviceToken(deviceName: 'synthetic test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
    providerCalls = 0;
    onProvider = null;
    onProviderStream = null;
    provider.listen((request) async {
      providerCalls++;
      final raw = await utf8.decoder.bind(request).join();
      final body = jsonDecode(raw) as Map<String, dynamic>;
      final streamHandler = onProviderStream;
      if (streamHandler != null) {
        await streamHandler(request, body);
        return;
      }
      final handler = onProvider;
      final response = handler == null
          ? eventResponse(completed('合成完成：已保存。'))
          : await handler(request, body);
      request.response.statusCode = response.statusCode;
      response.headers.forEach((key, value) {
        request.response.headers.set(key, value);
      });
      request.response.write(response.body);
      await request.response.close();
    });
    await configure();
  });

  tearDown(() async {
    await provider.close(force: true);
    await server.close(force: true);
    client.close();
    await app.close();
    if (root.existsSync()) await root.delete(recursive: true);
  });

  test('accepts a durable session turn, filters and marks its receipt read',
      () async {
    final submissionId = '0123456789abcdef0123456789abcdef';
    final response = await request(
        'POST', 'ai/chat/stream', sessionPayload(submissionId: submissionId));
    expect(response.statusCode, 200, reason: response.body);
    expect(response.body, contains('event: started'));
    final acceptedLine = response.body.split('\n').firstWhere((line) =>
        line.startsWith('data: ') &&
        line.contains('"submissionId":"$submissionId"'));
    final accepted = jsonDecode(acceptedLine.substring(6)) as Map;
    expect(accepted['requestId'], isA<String>());
    expect(accepted['session'], isA<Map>());
    expect(accepted['revision'], greaterThan(0));
    expect(providerCalls, 1);

    final defaultList =
        jsonDecode((await request('GET', 'ai/turns')).body)['turns'] as List;
    expect(defaultList, hasLength(1));
    final summaryRow = defaultList.single as Map;
    final detailRows = jsonDecode(
        (await request('GET', 'ai/turns', null, {'submissionId': submissionId}))
            .body)['turns'] as List;
    final row = detailRows.single as Map;
    expect(summaryRow['status'], 'done');
    expect(row['submissionId'], submissionId);
    expect(row['sessionId'], 'turn-session');
    expect(row['questionId'], 'question-1');
    expect(row['status'], 'done');
    expect(row['unread'], isTrue);
    expect(row['messageId'], isA<String>());
    final savedMessages = (row['session'] as Map)['messages'] as List;
    expect((savedMessages.last as Map)['content'], '合成完成：已保存。');
    expect(row['canStop'], isFalse);

    for (final query in [
      {'sessionId': 'turn-session'},
      {'submissionId': submissionId},
    ]) {
      final scoped = await request('GET', 'ai/turns', null, query);
      expect(scoped.statusCode, 200, reason: scoped.body);
      expect((jsonDecode(scoped.body)['turns'] as List), hasLength(1));
    }
    final marked = await request('POST', 'ai/turns/read', {
      'submissionId': submissionId,
      'seq': row['seq'],
    });
    expect(marked.statusCode, 200, reason: marked.body);
    final readAgain = jsonDecode(
        (await request('GET', 'ai/turns', null, {'submissionId': submissionId}))
            .body)['turns'] as List;
    expect((readAgain.single as Map)['unread'], isFalse);
    expect(
        (jsonDecode((await request('GET', 'ai/turns')).body)['turns'] as List),
        isEmpty);

    final removed = await request(
        'DELETE', 'ai/sessions/turn-session?revision=${row['revision']}');
    expect(removed.statusCode, 200, reason: removed.body);
    final afterDelete = jsonDecode(
        (await request('GET', 'ai/turns', null, {'submissionId': submissionId}))
            .body)['turns'] as List;
    expect(afterDelete, isEmpty);
  });

  test('a failed retry stays on the selected answer without replacing it',
      () async {
    final original = sessionPayload();
    final started = await request('POST', 'ai/chat/stream', original);
    expect(started.statusCode, 200);
    Future<Map> getReceipt(String id) async => jsonDecode(
            (await request('GET', 'ai/turns', null, {'submissionId': id}))
                .body)['turns']
        .single;
    final first = await getReceipt(original['submissionId']);
    final question = first['questionId'], answer = first['messageId'];
    expect(answer, isA<String>());
    const failed = 'repeat-answer-failed';
    final retry = {
      ...({...original}..remove('sessionWrite')),
      'revision': first['revision'],
      'retryMessageId': answer,
      'submissionId': failed,
    };
    onProvider = (request, body) async => http.Response('private', 503);
    final response = await request('POST', 'ai/chat/stream', retry);
    expect(response.statusCode, 200, reason: response.body);
    expect(response.body, contains('"retryMessageId":"$answer"'));
    final receipt = await getReceipt(failed);
    expect(receipt['status'], 'failed');
    expect(receipt['questionId'], question);
    expect(receipt['messageId'], isNull);
    expect(receipt['retryMessageId'], answer);
    expect(receipt['revision'], first['revision']);
    expect(receipt['session'], first['session']);
    final alerts =
        jsonDecode((await request('GET', 'ai/turns')).body)['turns'] as List;
    expect(
        alerts
            .singleWhere((t) => t['submissionId'] == failed)['retryMessageId'],
        answer);
    onProvider = null;
    const completedId = 'repeat-answer-success';
    final resolved = await request('POST', 'ai/chat/stream', {
      ...retry,
      'submissionId': completedId,
      'retryMessageId': receipt['retryMessageId'],
    });
    expect(resolved.statusCode, 200, reason: resolved.body);
    final recovered = await getReceipt(completedId);
    expect(recovered['status'], 'done');
    expect(recovered['retryMessageId'], answer);
    expect(recovered['messageId'], isNot(answer));
    expect(recovered['session']['messages'], hasLength(3));
    expect(providerCalls, 3);
  });

  test('submission id is idempotent and rejects a conflicting payload',
      () async {
    final release = Completer<void>();
    final seen = Completer<void>();
    onProvider = (request, body) async {
      if (!seen.isCompleted) seen.complete();
      await release.future;
      return eventResponse(completed('唯一一次合成回答。'));
    };
    final payload = sessionPayload();
    final firstFuture = request('POST', 'ai/chat/stream', payload);
    await seen.future.timeout(const Duration(seconds: 5));
    final duplicate = await request('POST', 'ai/chat/stream', payload);
    expect(duplicate.statusCode, 200, reason: duplicate.body);
    final conflict = await request('POST', 'ai/chat/stream', {
      ...payload,
      'messages': [
        {'role': 'user', 'id': 'question-1', 'content': 'different content'}
      ],
    });
    expect(conflict.statusCode, 409, reason: conflict.body);
    expect(providerCalls, 1);
    release.complete();
    expect((await firstFuture).body, contains('event: done'));
    await waitForTurn(
        payload['submissionId'] as String, (turn) => turn['status'] == 'done');
    expect(providerCalls, 1);
  });

  test(
      'a detached response continues and exposes a partial then completed turn',
      () async {
    final release = Completer<void>();
    final emitted = Completer<void>();
    onProviderStream = (request, body) async {
      request.response.bufferOutput = false;
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write(event({
        'type': 'response.output_text.delta',
        'delta': '第一段断流前已生成的正文。',
      }));
      await request.response.flush();
      emitted.complete();
      await release.future;
      request.response.write(event(completed('第一段断流前已生成的正文。第二段合成正文。')));
      await request.response.close();
    };
    final outgoing = http.Request('POST', Uri.parse('$base/api/ai/chat/stream'))
      ..headers.addAll(headers)
      ..body = jsonEncode(sessionPayload());
    final response = await client.send(outgoing);
    final subscription = response.stream.listen((_) {});
    await emitted.future.timeout(const Duration(seconds: 5));
    await subscription.cancel();
    final running = await request('GET', 'ai/turns', null,
        {'submissionId': '0123456789abcdef0123456789abcdef'});
    final visible = (jsonDecode(running.body)['turns'] as List).single as Map;
    expect(visible['status'], 'running');
    expect(visible['text'], contains('第一段断流前已生成的正文。'));
    release.complete();
    await waitForTurn(
        '0123456789abcdef0123456789abcdef', (turn) => turn['status'] == 'done');
    final saved = (jsonDecode((await request('GET', 'ai/turns', null,
                {'submissionId': '0123456789abcdef0123456789abcdef'}))
            .body)['turns'] as List)
        .single as Map;
    expect(saved['messageId'], isA<String>());
    expect(((saved['session'] as Map)['messages'] as List).last['content'],
        '第一段断流前已生成的正文。第二段合成正文。');
  });

  test(
      'a detached turn moves streamed progress to the timeline before its answer',
      () async {
    const intro = '正在核对两项结果。';
    const id = 'detached-tools-progress';
    final release = Completer<void>();
    final sent = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final seen = <Map>[];
    onProviderStream = (req, body) async {
      seen.add(body);
      final stream = req.response;
      stream.bufferOutput = false;
      stream.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      if (seen.length == 1) {
        stream.write(event({
          'type': 'response.output_text.delta',
          'delta': '$intro<think>内部过程</think>',
        }));
        await stream.flush();
        final step = completed('$intro<think>内部过程</think>');
        step['response']['output'].add({
          'type': 'function_call',
          'name': 'calculator',
          'arguments': jsonEncode({'expression': '6*7'}),
          'call_id': 'calc-prog',
          'id': 'fc-calc-prog',
          'status': 'completed',
        });
        stream.write(event(step));
      } else {
        sent.complete();
        await release.future;
        stream.write(event(completed('最终结果为 42。')));
      }
      await stream.close();
    };
    final outgoing = http.Request('POST', Uri.parse('$base/api/ai/chat/stream'))
      ..headers.addAll(headers)
      ..body = jsonEncode({
        ...sessionPayload(submissionId: id),
        'grants': ['calculator'],
      });
    final response = await client.send(outgoing);
    final events = <String>[];
    final reset = Completer<void>();
    final subscription = response.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      events.add(line);
      if (line.contains('"resetText":true') && !reset.isCompleted) {
        reset.complete();
      }
    });
    await sent.future.timeout(const Duration(seconds: 5));
    await reset.future.timeout(const Duration(seconds: 5));
    expect(events.join(), isNot(contains('内部过程')));
    await subscription.cancel();
    Future<Map> receipt() async => jsonDecode(
            (await request('GET', 'ai/turns', null, {'submissionId': id}))
                .body)['turns']
        .single;
    final running = await receipt();
    expect(running['status'], 'running');
    expect(running['text'] ?? '', isEmpty);
    final steps = running['toolSteps'] as List;
    expect(steps, hasLength(2));
    expect(steps.first,
        {'name': 'assistant_progress', 'status': 'success', 'text': intro});
    expect(steps.last['result'], 42);
    release.complete();
    await waitForTurn(id, (turn) => turn['status'] == 'done');
    final saved = await receipt();
    final answer = saved['session']['messages'].last;
    expect(answer['content'], '最终结果为 42。');
    expect(answer['toolSteps'], steps);
    expect(jsonEncode(saved), isNot(contains('内部过程')));
    expect(seen, hasLength(2));
    expect(seen.last['tools'], seen.first['tools']);
  });

  test('server failure and an empty model reply persist distinct failed states',
      () async {
    onProvider = (request, body) async => http.Response(
        jsonEncode({
          'error': {'message': 'synthetic upstream unavailable'}
        }),
        503,
        headers: {'content-type': 'application/json'});
    final failedId = '11111111111111111111111111111111';
    final failed = await request('POST', 'ai/chat/stream',
        sessionPayload(submissionId: failedId, sessionId: 'failed-session'));
    expect(failed.statusCode, 200, reason: failed.body);
    await waitForTurn(failedId, (turn) => turn['status'] == 'failed');
    var failedRow = (jsonDecode(
            (await request('GET', 'ai/turns', null, {'submissionId': failedId}))
                .body)['turns'] as List)
        .single as Map;
    expect(failedRow['error'], isA<Map>());
    expect((failedRow['error'] as Map)['stage'], isNotEmpty);
    expect((failedRow['error'] as Map)['code'], 'model_5xx');
    expect((failedRow['error'] as Map)['traceId'], isNotEmpty);

    onProvider = (request, body) async => http.Response(
        event({
          'type': 'response.completed',
          'response': {'status': 'completed', 'output': []}
        }),
        200,
        headers: {'content-type': 'text/event-stream'});
    final emptyId = '22222222222222222222222222222222';
    final empty = await request('POST', 'ai/chat/stream',
        sessionPayload(submissionId: emptyId, sessionId: 'empty-session'));
    expect(empty.statusCode, 200, reason: empty.body);
    await waitForTurn(emptyId, (turn) => turn['status'] == 'failed');
    failedRow = (jsonDecode(
            (await request('GET', 'ai/turns', null, {'submissionId': emptyId}))
                .body)['turns'] as List)
        .single as Map;
    expect(failedRow['text'] ?? '', isEmpty);
    expect(failedRow['error']['code'], 'model_empty');
  });

  test('eleven completed tools survive the next model request failing with 503',
      () async {
    onProvider = (request, body) async {
      if (providerCalls == 1) {
        final calls = <Map<String, dynamic>>[
          for (var i = 0; i < 3; i++)
            {
              'type': 'function_call',
              'name': 'calculator',
              'arguments': jsonEncode({'expression': '${i + 1}+1'}),
              'call_id': 'calc-$i',
              'id': 'fc-calc-$i',
              'status': 'completed',
            },
          for (var i = 0; i < 8; i++)
            {
              'type': 'function_call',
              'name': 'search_chat_metadata',
              'arguments': jsonEncode({'currentOnly': true}),
              'call_id': 'chat-meta-$i',
              'id': 'fc-chat-meta-$i',
              'status': 'completed',
            },
        ];
        return http.Response(
            event({
              'type': 'response.completed',
              'response': {'status': 'completed', 'output': calls},
            }),
            200,
            headers: {'content-type': 'text/event-stream'});
      }
      return http.Response(
          jsonEncode({
            'error': {'message': 'synthetic second request failure'}
          }),
          503,
          headers: {'content-type': 'application/json'});
    };
    const submissionId = '33333333333333333333333333333333';
    final payload = {
      ...sessionPayload(
        submissionId: submissionId,
        sessionId: 'eleven-tools',
        question: '搜索本对话标题并计算三个算式。',
      ),
      'grants': ['calculator', 'search_chat_metadata'],
    };
    final result = await request('POST', 'ai/chat/stream', payload);
    expect(result.statusCode, 200, reason: result.body);
    await waitForTurn(submissionId, (turn) => turn['status'] == 'failed');
    final row = (jsonDecode((await request(
                'GET', 'ai/turns', null, {'submissionId': submissionId}))
            .body)['turns'] as List)
        .single as Map;
    final steps = row['toolSteps'] as List? ?? const [];
    expect(providerCalls, 2, reason: jsonEncode(row));
    expect(steps, hasLength(11));
    expect(steps,
        everyElement(predicate<Map>((step) => step['status'] == 'success')));
    expect(row['error'], isA<Map>());
    expect((row['error'] as Map)['stage'], isNotEmpty);
  });

  test(
      'read request requires the current sequence and running state is stoppable',
      () async {
    final release = Completer<void>();
    final started = Completer<void>();
    onProvider = (request, body) async {
      started.complete();
      await release.future;
      return eventResponse(completed('不会覆盖停止状态。'));
    };
    final payload = sessionPayload();
    final future = request('POST', 'ai/chat/stream', payload);
    await started.future.timeout(const Duration(seconds: 5));
    final running = (jsonDecode((await request('GET', 'ai/turns', null,
                {'submissionId': payload['submissionId'] as String}))
            .body)['turns'] as List)
        .single as Map;
    expect(running['status'], 'running');
    expect(running['canStop'], isTrue);
    final staleRead = await request('POST', 'ai/turns/read', {
      'submissionId': payload['submissionId'],
      'seq': (running['seq'] as int) - 1,
    });
    expect(staleRead.statusCode, 409, reason: staleRead.body);
    final stopped = await request('POST', 'ai/chat/stop', {
      'requestId': running['requestId'],
    });
    expect(stopped.statusCode, 200, reason: stopped.body);
    release.complete();
    await future;
    await waitForTurn(payload['submissionId'] as String,
        (turn) => turn['status'] == 'stopped');
  });

  test(
      'shutdown after disconnect preserves trailing text without resubmitting on reopen',
      () async {
    final release = Completer<void>();
    final sent = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    onProviderStream = (request, body) async {
      final stream = request.response;
      stream.bufferOutput = false;
      stream.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      for (final text in ['第一包', '停顿前的末包']) {
        stream.write(
            event({'type': 'response.output_text.delta', 'delta': text}));
      }
      await stream.flush();
      sent.complete();
      await release.future;
      await stream.close();
    };
    final payload = sessionPayload();
    final id = payload['submissionId'] as String;
    final outgoing = http.Request('POST', Uri.parse('$base/api/ai/chat/stream'))
      ..headers.addAll(headers)
      ..body = jsonEncode(payload);
    final stream = await client.send(outgoing);
    final reader = stream.stream.listen((_) {});
    await sent.future.timeout(const Duration(seconds: 5));
    await reader.cancel();
    await waitForTurn(id, (turn) => turn['text'] == '第一包停顿前的末包');
    // No new packet will trigger another write. The periodic flush must.
    for (var i = 0; i < 50; i++) {
      final snapshot =
          app.db.db.select('SELECT snapshot FROM ai_turns').single['snapshot'];
      if (jsonDecode(snapshot)['text'] == '第一包停顿前的末包') break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    final row =
        app.db.db.select('SELECT status, snapshot FROM ai_turns').single;
    expect(row['status'], 'running');
    expect(jsonDecode(row['snapshot'])['text'], '第一包停顿前的末包');
    await server.close(force: true);
    await app.close().timeout(const Duration(seconds: 5));
    release.complete();
    app = AnxCloudApp(dataDir: '${root.path}/cloud');
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    final turn = jsonDecode(
            (await request('GET', 'ai/turns', null, {'submissionId': id}))
                .body)['turns']
        .single;
    expect(turn['status'], 'interrupted');
    expect(turn['error']['code'], 'server_interrupted');
    expect(turn['text'], '第一包停顿前的末包');
    expect(turn['unread'], true);
    expect(providerCalls, 1);
  });

  test(
      'opening a pre-turn library leaves unanswered questions untouched until explicit retry',
      () async {
    final old = sessionPayload()..remove('sessionWrite');
    final save = await request(
        'PUT', 'ai/sessions/turn-session', {'messages': old['messages']});
    expect(save.statusCode, 200, reason: save.body);
    final seq = jsonDecode(save.body)['seq'];
    final before = (await request('GET', 'ai/sessions')).body;
    final previous = app.db.libraryId;
    await server.close(force: true);
    // Both tables are additive in this release. Recreate the previous layout
    // in the disposable fixture, leaving its sessions and configuration intact.
    app.db.db.execute('DROP TABLE web_sent_drafts');
    app.db.db.execute('DROP TABLE ai_turns');
    await app.close();
    app = AnxCloudApp(dataDir: '${root.path}/cloud');
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    expect(app.db.libraryId, previous);
    expect(jsonDecode((await request('GET', 'ai/sessions')).body),
        jsonDecode(before));
    expect(
        jsonDecode((await request('GET', 'ai/turns')).body)['turns'], isEmpty);
    expect(providerCalls, 0);
    final saved = (jsonDecode(before)['sessions'] as List).single;
    final questionId = saved['messages'].single['id'];
    final retry = await request('POST', 'ai/chat/stream', {
      ...old,
      'revision': seq,
      'retryMessageId': questionId,
    });
    expect(retry.statusCode, 200, reason: retry.body);
    expect(providerCalls, 1);
    final after =
        jsonDecode((await request('GET', 'ai/sessions')).body)['sessions'];
    expect(after.single['messages'], hasLength(2));
    expect(after.single['messages'].first['id'], questionId);
    expect(after.single['messages'].last['role'], 'assistant');
  });

  test('a running receipt is recovered as interrupted after server restart',
      () async {
    const submissionId = '44444444444444444444444444444444';
    app.db.db.execute('''
      INSERT INTO ai_turns(submission_id,request_id,fingerprint,session_id,
        question_id,status,seq,unread,updated_at_ms,snapshot)
      VALUES (?,?,'synthetic-fingerprint','restart-session','question-1',
        'running',1,0,?,'{"text":"重启前保留的部分正文。"}')
    ''', [
      submissionId,
      'request-restart-fixture',
      DateTime.now().millisecondsSinceEpoch
    ]);
    // A CLI-only open, as used for init-auth, must not take over a live turn.
    final other = AnxCloudApp(dataDir: '${root.path}/cloud');
    expect(other.db.db.select('SELECT status FROM ai_turns').single['status'],
        'running');
    await other.close();
    await server.close(force: true);
    await app.close();
    app = AnxCloudApp(dataDir: '${root.path}/cloud');
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    base = 'http://127.0.0.1:${server.port}';
    final recovered =
        await request('GET', 'ai/turns', null, {'submissionId': submissionId});
    expect(recovered.statusCode, 200, reason: recovered.body);
    final turn = (jsonDecode(recovered.body)['turns'] as List).single as Map;
    expect(turn['status'], 'interrupted');
    expect(turn['questionId'], 'question-1');
    expect(turn['text'], '重启前保留的部分正文。');
    expect(turn['unread'], isTrue);
  });
}
