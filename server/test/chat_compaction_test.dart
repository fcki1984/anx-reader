import 'fixtures/shelf_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  const match = {'release': 37.5, 'material': 60000};
  final turns = [
    for (int i = 0; i < 5; i++) ...[
      {'role': 'user', 'id': 'q$i', 'content': '河流文明 localkeyword question$i'},
      {'role': 'assistant', 'id': 'a$i', 'content': 'archive$i'},
    ],
  ];
  test(
      'recall ranks complete pairs from the exact compressed path only and stays inside the budget',
      () {
    final record = <String, dynamic>{
      'contextSummary': {'throughId': 'a4', 'text': 'summary'},
      'messages': [
        ...turns,
        {'role': 'user', 'id': 'sibling', 'content': 'localkeyword unrelated'},
        {
          'role': 'assistant',
          'id': 'wrong',
          'content': 'localkeyword unrelated'
        },
        {
          'role': 'user',
          'id': 'current',
          'content': '河流 localkeyword',
          'parent': 9
        },
      ]
    };
    (record['messages'] as List)[9] = {...turns[9], 'interruption': 'stopped'};
    final original = jsonEncode(record);
    final prompt = ConversationCodec.prompt(record, tip: 12);
    final result = recallTurns(record, 12, '河流 localkeyword', prompt,
        inputBudget: 8192, overhead: 128, options: match);
    expect(result, [
      ['q3', 'a3'],
      ['q2', 'a2'],
      ['q1', 'a1']
    ]);
    expect(jsonEncode(prompt), isNot(contains('unrelated')));
    expect(jsonEncode(prompt), isNot(contains('archive4')));
    expect(jsonEncode(prompt), contains('archive3'));
    expect(jsonEncode(record), original);
    expect(
        recallTurns(record, 12, '河流', prompt,
            inputBudget: 80, overhead: 128, options: match),
        isEmpty);
    expect(
        recallTurns(record, 12, '???', prompt,
            inputBudget: 8192, overhead: 128, options: match),
        isEmpty);
    record['contextSummary'] = {'throughId': 'wrong', 'text': 'private'};
    expect(
        recallTurns(record, 12, 'localkeyword', prompt,
            inputBudget: 8192, overhead: 128, options: match),
        isEmpty);
  });
  test(
      'quota is per device, duplicate session and unauthorized cancellation are rejected',
      () {
    final tasks = CompressionTasks();
    final plan = CompactPlan({'concurrency': 2}, automatic: true);
    expect(() => CompactPlan({'concurrency': 11}), throwsFormatException);
    final first = tasks.start('s1', 'a', 'job', plan)!;
    expect(tasks.start('s1', 'b', 'other', plan), isNull);
    expect(tasks.start('s2', 'a', 'second', plan), isNotNull);
    expect(tasks.start('s3', 'a', 'third', plan), isNull);
    expect(tasks.start('s3', 'b', 'third', plan), isNotNull);
    tasks.cancel('b', 'job');
    expect(first.isCompleted, isFalse);
    tasks.cancel('a', 'job');
    expect(first.isCompleted, isTrue);
    tasks.finish('s1');
    expect(tasks.start('s1', 'a', 'again', plan), isNotNull);
  });
  test(
      'reported input triggers a small transcript, keeps the newest complete turn',
      () async {
    final session = <String, dynamic>{
      'messages': [
        ...turns.take(3),
        {
          ...turns[3],
          'usage': {
            'firstInputTokens': 3900,
            'lastInputTokens': 3900,
            'lastOutputTokens': 16,
            'requests': [
              {'request': 1, 'inputTokens': 3900, 'outputTokens': 16}
            ]
          }
        }
      ]
    };
    final result = await compactBranch(session, 3, (batch) async {
      expect(batch, contains('archive0'));
      expect(batch, isNot(contains('archive1')));
      return 'new recap';
    }, limit: 4096, settings: CompactPlan({'recent': 1}, automatic: true));
    expect(result['throughId'], 'a0');
  });
  test('memory budget is replaced on revision and does not enter the summary', () async {
    final session = <String, dynamic>{
      'messages': [
        ...turns.take(3),
        {
          ...turns[3],
          'usage': {
            'firstInputTokens': 3900,
            'memoryInputTokens': 3700,
            'cacheReadTokens': 3700,
          }
        }
      ]
    };
    var calls = 0;
    Future<Map> compact(int tokens) => compactBranch(session, 3, (batch) async {
      calls++;
      expect(batch, contains('archive0'));
      expect(batch, isNot(contains('memoryInputTokens')));
      return 'new recap';
    }, limit: 4096, memoryTokens: tokens,
        settings: CompactPlan({'recent': 1}, automatic: true));
    expect((await compact(0))['skipped'], true);
    expect((await compact(3700))['throughId'], 'a0');
    expect(calls, 1);
  });

  test(
      'one multi-request turn uses a single request sample, not cumulative cost',
      () async {
    final longTurns = [
      for (int i = 1; i <= 12; i++) ...[
        {'role': 'user', 'id': 'u$i', 'content': 'Question $i'},
        {'role': 'assistant', 'id': 'a$i', 'content': 'Answer $i'},
      ]
    ];
    Future<int> compactCalls({
      required int firstInput,
      required int lastInput,
      required int cumulativeInput,
      int output = 200,
      int cacheRead = 0,
      int reserve = 2048,
      List<Map<String, Object?>>? requests,
    }) async {
      final session = <String, dynamic>{
        'messages': [
          ...longTurns.take(longTurns.length - 1),
          {
            ...longTurns.last,
            'usage': {
              'inputTokens': cumulativeInput,
              'firstInputTokens': firstInput,
              'lastInputTokens': lastInput,
              'lastOutputTokens': output,
              'cacheReadTokens': cacheRead,
              'requests': requests ??
                  [
                    {'request': 1, 'inputTokens': firstInput},
                    {'request': 2, 'inputTokens': lastInput},
                  ],
            }
          }
        ]
      };
      var calls = 0;
      await compactBranch(session, 23, (data) async {
        calls++;
        return 'synthetic compact';
      },
          limit: 256000,
          outputReserve: reserve,
          settings: CompactPlan({}, automatic: true));
      return calls;
    }

    expect(
        await compactCalls(
            firstInput: 80000,
            lastInput: 84000,
            cumulativeInput: 246000,
            requests: [
              {'request': 1, 'inputTokens': 80000, 'outputTokens': 200},
              {'request': 2, 'inputTokens': 82000, 'outputTokens': 200},
              {'request': 3, 'inputTokens': 84000, 'outputTokens': 200},
            ]),
        0,
        reason: '80k/82k/84k request samples must not be added together');
    expect(
        await compactCalls(
            firstInput: 84000,
            lastInput: 84000,
            cumulativeInput: 84000,
            requests: [
              {'request': 1, 'inputTokens': 84000, 'outputTokens': 200}
            ]),
        0);
    expect(
        await compactCalls(
            firstInput: 235000,
            lastInput: 235000,
            cumulativeInput: 235000,
            output: 100,
            reserve: 2048,
            requests: [
              {'request': 1, 'inputTokens': 235000, 'outputTokens': 100}
            ]),
        1,
        reason: 'a real single request near the model window still compresses');
  });

  test('next output reserve and actual response output are each counted once',
      () async {
    final session = <String, dynamic>{
      'messages': [
        ...turns.take(8),
        {
          'role': 'assistant',
          'id': 'latest',
          'content': 'ok',
          'usage': {
            'firstInputTokens': 84000,
            'lastInputTokens': 84000,
            'lastOutputTokens': 5000,
            'requests': [
              {'request': 1, 'inputTokens': 84000, 'outputTokens': 5000}
            ]
          }
        }
      ]
    };
    var calls = 0;
    await compactBranch(session, 8, (data) async {
      calls++;
      return 'new recap';
    },
        limit: 100000,
        outputReserve: 2000,
        settings: CompactPlan({'trigger': 90.0, 'recent': 1}, automatic: true));
    expect(calls, 1,
        reason:
            '84k input + 5k actual output + 2k next output reserve reaches 90%');
  });

  test(
      'cache reads do not reduce the window and later tool output is not carried',
      () async {
    final session = <String, dynamic>{
      'messages': [
        ...turns.take(8),
        {
          'role': 'assistant',
          'id': 'latest',
          'content': 'ok',
          'usage': {
            'inputTokens': 246000,
            'cacheReadTokens': 4900,
            'firstInputTokens': 5000,
            'lastInputTokens': 84000,
            'lastOutputTokens': 200,
            'requests': [
              {'request': 1, 'inputTokens': 5000, 'cacheReadTokens': 4900},
              {'request': 2, 'inputTokens': 82000, 'cacheReadTokens': 81000},
              {'request': 3, 'inputTokens': 84000, 'cacheReadTokens': 83000},
            ]
          }
        }
      ]
    };
    var calls = 0;
    await compactBranch(session, 8, (data) async {
      calls++;
      return 'new recap';
    },
        limit: 100000,
        outputReserve: 0,
        settings: CompactPlan({'trigger': 10.0, 'release': 5.0, 'recent': 1},
            automatic: true));
    expect(calls, 0,
        reason:
            'later input growth from ephemeral tool results is not persisted');
    session['messages'].last['usage'] = {
      'inputTokens': 88000,
      'cacheReadTokens': 87000,
      'firstInputTokens': 88000,
      'lastInputTokens': 88000,
      'lastOutputTokens': 100,
      'requests': [
        {'request': 1, 'inputTokens': 88000, 'cacheReadTokens': 87000}
      ]
    };
    calls = 0;
    await compactBranch(session, 8, (data) async {
      calls++;
      return 'new recap';
    },
        limit: 100000,
        outputReserve: 0,
        settings: CompactPlan({'trigger': 80.0, 'recent': 1}, automatic: true));
    expect(calls, 1,
        reason: 'cached tokens still occupy the model context window');
  });

  test('one-off images and citations do not become reusable overhead',
      () async {
    final citation = '引用材料 ' * 6000;
    final session = <String, dynamic>{
      'messages': [
        ...turns.take(8),
        {
          'role': 'user',
          'id': 'question-with-image',
          'content': 'question',
          'images': [
            {'part': 0}
          ]
        },
        {
          'role': 'assistant',
          'id': 'latest',
          'content': 'answer',
          'citations': [
            {
              'excerpt': citation,
              'bookTitle': 'long title',
              'chapter': 'chapter'
            }
          ],
          'usage': {
            'firstInputTokens': 20000,
            'lastInputTokens': 20000,
            'lastOutputTokens': 20,
            'requests': [
              {'request': 1, 'inputTokens': 20000}
            ]
          }
        }
      ]
    };
    var calls = 0;
    await compactBranch(session, 9, (data) async {
      calls++;
      return 'new recap';
    },
        limit: 100000,
        outputReserve: 0,
        settings: CompactPlan({'trigger': 10.0, 'release': 5.0, 'recent': 1},
            automatic: true));
    expect(calls, 0,
        reason:
            'temporary attachment and current-turn evidence are not reused');

    (session['messages'] as List)[8]['content'] = 'question\n$citation';
    session['messages'].last['usage']['firstInputTokens'] = 15000;
    session['messages'].last['usage']['lastInputTokens'] = 15000;
    calls = 0;
    await compactBranch(session, 9, (data) async {
      calls++;
      return 'new recap';
    },
        limit: 100000,
        outputReserve: 0,
        settings: CompactPlan({'trigger': 10.0, 'release': 5.0, 'recent': 1},
            automatic: true));
    expect(calls, 1,
        reason:
            'evidence retained in the current branch remains part of its next context');
  });
  group('loopback compression', () {
    late Directory dir;
    late AnxCloudApp app;
    late HttpServer server, model;
    late Map<String, String> headers;
    final requests = <Map>[];
    late Completer<void> started, release;
    bool hold = false, fail = false;
    Future<http.Response> call(String path,
        {Object? data, String method = 'POST'}) async {
      final req = http.Request(
          method, Uri.parse('http://127.0.0.1:${server.port}/api/$path'))
        ..headers.addAll(headers);
      if (data != null) req.body = jsonEncode(data);
      return http.Response.fromStream(await req.send());
    }

    Future<Map> ok(String path, {Object? data, String method = 'POST'}) async {
      final res = await call(path, data: data, method: method);
      expect(res.statusCode, 200, reason: res.body);
      return jsonDecode(utf8.decode(res.bodyBytes));
    }

    Future<Map<String, dynamic>> seed(String id) async {
      final saved =
          await ok('ai/sessions/$id', method: 'PUT', data: {'messages': turns});
      return {
        'sessionId': id,
        'revision': saved['seq'],
        'tip': -1,
        'job': 'job-$id',
        'automatic': true,
        'messageId': 'a4',
        'settings': {
          'enabled': true,
          'trigger': 10.0,
          'release': 5.0,
          'recent': 1,
          'retries': 0,
          'route': '["fixture","compact"]'
        }
      };
    }

    setUp(() async {
      requests.clear();
      hold = false;
      fail = false;
      started = Completer<void>();
      release = Completer<void>();
      dir = await Directory.systemTemp.createTemp('reading-compact-');
      app = AnxCloudApp(dataDir: dir.path);
      server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
      final user =
          await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
      headers = {
        'authorization': 'Bearer ${user.token}',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json'
      };
      model = await HttpServer.bind('127.0.0.1', 0);
      model.listen((req) async {
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        requests.add(body);
        if (hold && !started.isCompleted) {
          started.complete();
          await release.future;
        }
        if (fail) req.response.statusCode = 500;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'content':
                    body['model'] == 'compact' ? 'saved summary' : 'new answer'
              }
            }
          ],
          'usage': {'prompt_tokens': 3900, 'completion_tokens': 2}
        }));
        await req.response.close();
      });
      await ok('services/config', method: 'PUT', data: {
        'ai': {
          'activeProviderId': 'fixture',
          'providers': [
            {
              'id': 'fixture',
              'model': 'main',
              'models': ['main', 'compact'],
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${model.port}/v1',
              'contextLimit': 4096,
              'maxTokens': 300,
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
    Future<Map> chat(String id) async {
      final record = await seed(id);
      final saved = await ok('ai/sessions/$id', method: 'PUT', data: {
        'revision': record['revision'],
        'messages': [
          ...turns,
          {'role': 'user', 'id': 'next', 'content': 'localkeyword follow-up'}
        ],
        'contextSummary': {'throughId': 'a3', 'text': 'checkpoint'}
      });
      final res = await call('ai/chat/stream', data: {
        'sessionId': id,
        'revision': saved['seq'],
        'messages': [
          {'role': 'user', 'content': 'forged private context'}
        ],
        'recall': {'release': 80.0, 'material': 60000}
      });
      expect(res.statusCode, 200, reason: res.body);
      final lines = utf8.decode(res.bodyBytes).split('event: done\ndata: ');
      expect(lines, hasLength(2), reason: res.body);
      return jsonDecode(lines.last);
    }

    Future<Map> snapshot(String id) async =>
        ((await ok('ai/sessions', method: 'GET'))['sessions'] as List)
            .firstWhere((s) => s['id'] == id);
    Future<Map> streamed(Map data) async {
      final result = await call('ai/chat/stream', data: data);
      expect(result.statusCode, 200, reason: result.body);
      final parts = utf8.decode(result.bodyBytes).split('event: done\ndata: ');
      expect(parts, hasLength(2), reason: result.body);
      return jsonDecode(parts.last);
    }

    test(
        'only IDs in receipt, no extra recall call, closed turn and configuration required',
        () async {
      final response = await chat('review');
      expect(response['recalled'], isNotEmpty);
      expect(jsonEncode(response), isNot(contains('archive3')));
      expect(requests, hasLength(1));
      expect(jsonEncode(requests.first), contains('archive3'));
      expect(jsonEncode(requests.first),
          isNot(contains('forged private context')));
      final saved = await snapshot('review');
      expect(saved['messages'], hasLength(12));
      expect(saved['contextSummary']['text'], 'checkpoint');
      final args = {
        'sessionId': 'review',
        'job': 'once',
        'automatic': true,
        'tip': -1,
        'revision': response['revision'],
        'messageId': response['messageId'],
        'settings': {
          'enabled': true,
          'recent': 1,
          'route': '["fixture","compact"]'
        }
      };
      for (final mismatch in [
        {'configRevision': -1},
        {'messageId': 'a0'},
        {'revision': 0}
      ]) {
        expect(
            (await call('ai/compress', data: {...args, ...mismatch}))
                .statusCode,
            409);
      }
      expect(requests, hasLength(1));
      final wrongTarget = await call('ai/compress', data: {
        ...args,
        'settings': {
          ...args['settings'] as Map,
          'target': '["wrong","responses"]'
        }
      });
      expect(wrongTarget.statusCode, 409);
      expect(requests, hasLength(1));
      final result = await ok('ai/compress', data: args);
      expect(result['throughId'], 'a4');
      expect(requests.last['model'], 'compact');
      expect(requests.first['max_tokens'], 300);
      expect(requests.last['max_tokens'], 1024);
      expect(jsonEncode(requests.last), isNot(contains('follow-up')));
      expect(jsonEncode(requests.last), isNot(contains('archive3')));
      expect(await snapshot('review'), saved);
    });
    test('turn-only selected material is sent once, never saved or replayed',
        () async {
      const selected = 'EPHEMERAL_SELECTED_SOURCE_9fc07';
      const chapter = 'EPHEMERAL_AUTHORIZED_CHAPTER_3b2a1';
      requests.clear();
      final first = await streamed({
        'sessionId': 'fresh-ephemeral',
        'revision': 0,
        'messages': [
          {'role': 'user', 'content': 'Question about this passage'}
        ],
        'persistMessages': [
          {'role': 'user', 'content': 'UNTRUSTED_PERSISTED_TRANSIENT'}
        ],
        'selectedText': selected,
        'selectedCfi': 'epubcfi(/6/2)',
        'scope': 'current_chapter',
        'chapterTitle': 'Fixture chapter',
        'chapterText': chapter,
      });
      expect(requests, hasLength(1));
      expect(jsonEncode(requests.single), contains(selected));
      expect(jsonEncode(requests.single), contains(chapter));
      expect(first['revision'], isA<int>());
      var saved = await snapshot('fresh-ephemeral');
      final contents = (saved['messages'] as List)
          .map((message) => message['content']?.toString() ?? '')
          .join('\n');
      expect(contents, isNot(contains(selected)));
      expect(contents, isNot(contains(chapter)));
      expect(contents, isNot(contains('UNTRUSTED_PERSISTED_TRANSIENT')));
      final usage = (saved['messages'] as List).last['usage'] as Map;
      expect(usage['transientInputTokens'], greaterThan(0));

      final extended =
          await ok('ai/sessions/fresh-ephemeral', method: 'PUT', data: {
        'revision': first['revision'],
        'messages': [
          for (final message in saved['messages'])
            {
              'id': message['id'],
              'role': message['role'],
              'content': message['content'],
            },
          {'id': 'followup', 'role': 'user', 'content': 'A new question'}
        ]
      });
      final next = await streamed({
        'sessionId': 'fresh-ephemeral',
        'revision': extended['seq'],
        'messages': [
          {'role': 'user', 'content': 'untrusted browser text'}
        ],
      });
      expect(next['revision'], isA<int>());
      expect(requests, hasLength(2));
      expect(jsonEncode(requests.last), isNot(contains(selected)));
      expect(jsonEncode(requests.last), isNot(contains(chapter)));
      saved = await snapshot('fresh-ephemeral');
      expect(
          (saved['messages'] as List)
              .map((message) => message['content']?.toString() ?? '')
              .join('\n'),
          isNot(contains(selected)));
      expect(
          (saved['messages'] as List)
              .map((message) => message['content']?.toString() ?? '')
              .join('\n'),
          isNot(contains(chapter)));
    });
    test(
        'rebuild uses originals, clear is conditional and restores raw context',
        () async {
      await chat('correction');
      final saved = await snapshot('correction');
      final args = {
        'sessionId': 'correction',
        'job': 'rebuild',
        'tip': (saved['messages'] as List).length - 1,
        'revision': saved['revision'],
        'settings': {'route': '["fixture","compact"]', 'retries': 0},
        'rebuild': true,
      };
      final before = requests.length;
      final mismatch = await call('ai/compress', data: {
        ...args,
        'configRevision': -1,
      });
      expect(mismatch.statusCode, 409);
      expect(requests, hasLength(before));
      fail = true;
      final failed = await call('ai/compress', data: args);
      expect(failed.statusCode, isNot(200), reason: failed.body);
      expect(requests, hasLength(before + 1), reason: failed.body);
      expect(await snapshot('correction'), saved);
      fail = false;
      expect((await ok('ai/compress', data: args))['throughId'], 'a4');
      expect(requests.last['model'], 'compact');
      expect(jsonEncode(requests.last), contains('archive0'));
      expect(jsonEncode(requests.last), isNot(contains('checkpoint')));
      expect(jsonEncode(requests.last), isNot(contains('follow-up')));
      expect(await snapshot('correction'), saved);
      final cleared = (await ok('ai/sessions/correction',
          method: 'PUT', data: {...saved, 'contextSummary': null}))['session'];
      expect(cleared['contextSummary'], isNull);
      expect(cleared['messages'], saved['messages']);
      expect(
          (await call('ai/sessions/correction', method: 'PUT', data: saved))
              .statusCode,
          409);
      expect((await snapshot('correction'))['contextSummary'], isNull);
      final question = await ok('ai/sessions/correction', method: 'PUT', data: {
        ...cleared as Map,
        'messages': [
          ...cleared['messages'] as List,
          {'id': 'after-clear', 'role': 'user', 'content': 'Question'}
        ]
      });
      final chatResult = await call('ai/chat/stream', data: {
        'sessionId': 'correction',
        'revision': question['seq'],
        'messages': [
          {'role': 'user', 'content': 'Question'}
        ],
        'recall': {'release': 80, 'material': 60000}
      });
      expect(chatResult.statusCode, 200, reason: chatResult.body);
      expect(jsonEncode(requests.last), contains('archive0'));
      expect(jsonEncode(requests.last), isNot(contains('checkpoint')));
      expect(jsonEncode(requests.last), isNot(contains('早期对话片段')));
    });
    test(
        'pending duplicates and excess sessions skipped, explicit stop aborts and does not commit',
        () async {
      final record = await seed('active'), other = await seed('other');
      for (final args in [record, other]) args['pending'] = 2000;
      final before = await snapshot('active');
      hold = true;
      final pending = call('ai/compress', data: record);
      await started.future.timeout(const Duration(seconds: 5));
      for (final args in [record, other])
        expect((await ok('ai/compress', data: args))['skipped'], true);
      expect(requests, hasLength(1));
      await ok('ai/compress/stop', data: {'job': 'job-active'});
      release.complete();
      expect((await pending).statusCode, isNot(200));
      expect(await snapshot('active'), before);
    });
    test(
        'a newer session rejects a delayed summary, a failed request cannot erase the answer',
        () async {
      final record = await seed('old');
      record['pending'] = 2000;
      hold = true;
      final pending = call('ai/compress', data: record);
      await started.future.timeout(const Duration(seconds: 5));
      final updated = await ok('ai/sessions/old', method: 'PUT', data: {
        'revision': record['revision'],
        'messages': [
          ...turns,
          {'id': 'more', 'role': 'user', 'content': 'further'}
        ]
      });
      release.complete();
      expect((await pending).statusCode, 409);
      final saved = await snapshot('old');
      expect(saved['revision'], updated['seq']);
      expect(saved['messages'].last['content'], 'further');
      fail = true;
      final another = await seed('later');
      another['pending'] = 2000;
      final initial = await snapshot('later');
      expect((await call('ai/compress', data: another)).statusCode, isNot(200));
      expect(await snapshot('later'), initial);
    });
    test(
        'logout revokes the outstanding model request even if the browser did not send stop',
        () async {
      final record = await seed('revoked');
      record['pending'] = 2000;
      hold = true;
      final pending = call('ai/compress', data: record);
      await started.future.timeout(const Duration(seconds: 5));
      await ok('auth/logout');
      final reply = await pending.timeout(const Duration(seconds: 5));
      expect(reply.statusCode, isNot(200));
      expect(requests, hasLength(1));
      release.complete();
    });
    if (Platform.environment['ANX_COMPACTION_CHECK'] case final String script) {
      test('browser compaction and recall with a disposable hub', () async {
        final latest = await seed('split');
        final retry = await call('ai/chat/stream', data: {
          'sessionId': 'split',
          'revision': latest['revision'],
          'retryMessageId': 'a4',
          'messages': [
            {'role': 'user', 'content': 'Retry the final question'}
          ],
        });
        expect(retry.statusCode, 200, reason: retry.body);
        final split = await snapshot('split');
        expect(split['leaves'], [9, 10]);
        await ok('ai/sessions/split', method: 'PUT', data: {
          ...split,
          'contextSummary': {'throughId': 'a4', 'text': 'split answer only'}
        });
        requests.clear();
        await seed('global');
        await seedShelf(app, count: 1);
        await ok('ai/sessions/book', method: 'PUT', data: {
          'bookKey': comicKey(1),
          'scope': 'current_chapter',
          'messages': turns
        });
        await ok('services/config', method: 'PUT', data: {
          'ai': {
            'taskDefaults': {
              'compression': {'id': 'fixture', 'model': 'compact'}
            }
          }
        });
        final browser = await app.auth.createWebSession(
            deviceName: 'Compaction test', userAgent: 'synthetic browser');
        final result = await Process.run('node', [
          script
        ], environment: {
          'COMPACT_TEST_ORIGIN': 'http://127.0.0.1:${server.port}',
          'COMPACT_TEST_SESSION': browser.sessionToken,
        });
        print(result.stdout);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        final splitAfter = await snapshot('split');
        expect(splitAfter['leaves'], split['leaves']);
        expect(splitAfter['messages'], split['messages']);
        expect(splitAfter['contextSummary'], isNull);
        final chats = requests.where((b) => b['model'] == 'main').toList();
        expect(chats, hasLength(8));
        for (final index in [2, 6]) {
          final sent = jsonEncode(chats[index]);
          expect(sent, contains('archive4'));
          expect(sent, isNot(contains('archive0')));
          expect(sent, contains('saved summary'));
          final afterClear = jsonEncode(chats[index + 1]);
          expect(afterClear, contains('archive0'));
          expect(afterClear, isNot(contains('saved summary')));
          expect(afterClear, isNot(contains('早期对话片段')));
        }
        for (final entry in ['global', 'book']) {
          final saved = await snapshot(entry);
          expect(saved['messages'], hasLength(18));
          expect(saved['contextSummary'], isNull);
          expect(jsonEncode(saved), isNot(contains('早期对话片段')));
        }
      }, timeout: const Timeout(Duration(minutes: 2)));
    }
  });
}
