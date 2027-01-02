import 'fixtures/shelf_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/chat_compaction.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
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
    expect(
        recallTurns(record, 12, 'localkeyword',
            ConversationCodec.prompt(record, tip: 12),
            inputBudget: 8192, overhead: 128, options: match),
        isEmpty,
        reason: 'an interrupted answer can never anchor a checkpoint');
    record['contextSummary'] = {'throughId': 'a3', 'text': 'summary'};
    final original = jsonEncode(record);
    final prompt = ConversationCodec.prompt(record, tip: 12);
    final result = recallTurns(record, 12, '河流 localkeyword', prompt,
        inputBudget: 8192, overhead: 128, options: match);
    expect(result, [
      ['q3', 'a3'],
      ['q2', 'a2'],
      ['q1', 'a1'],
      ['q0', 'a0']
    ]);
    expect(jsonEncode(prompt), isNot(contains('unrelated')));
    expect(prompt.first['content'], isNot(contains('archive4')));
    expect(prompt[1]['content'], 'archive4',
        reason:
            'the later interrupted reply is retained verbatim, not recalled');
    expect(jsonEncode(prompt), contains('archive3'));
    expect(jsonEncode(record), original);
    final intact = ConversationCodec.prompt(record, tip: 12);
    final beforeRecall = jsonEncode(intact);
    String? context;
    expect(
        recallTurns(record, 12, '河流 localkeyword', intact,
            inputBudget: 8192,
            overhead: 128,
            options: match,
            onExcerpt: (excerpt) => context = excerpt),
        result);
    expect(jsonEncode(intact), beforeRecall);
    expect(context, contains('archive3'));
    expect(context, isNot(contains('archive4')));
    expect(context, isNot(contains('unrelated')));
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
    expect(CompactPlan({'concurrency': 11}).concurrency, 11);
    expect(() => CompactPlan({'concurrency': 0}), throwsFormatException);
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
  test('memory budget is replaced on revision and does not enter the summary',
      () async {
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
        },
            limit: 4096,
            memoryTokens: tokens,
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
  group('adaptive budget', () {
    CompactPlan automatic([Document options = const {}]) =>
        CompactPlan(options, automatic: true);
    test(
        'cold boundary includes equality, respects disable and incompatible old plans',
        () async {
      final defaults = automatic();
      expect([
        defaults.trigger,
        defaults.release,
        defaults.recent,
        defaults.coldAfter,
        defaults.coldTrigger
      ], [
        90,
        37.5,
        6,
        30,
        45
      ]);
      expect(() => automatic({'coldAfter': -1}), throwsFormatException);
      expect(() => automatic({'coldAfter': 0.5}), throwsFormatException);
      expect(automatic({'trigger': 32, 'release': 16}).coldTrigger, 32);
      expect(automatic({'coldTrigger': 37.5}).coldTrigger, 90);
      expect(automatic({'coldTrigger': 90}).coldTrigger, 90);
      expect(automatic({'release': 60}).coldTrigger, 90);
      Future<Map> run(int input,
              {bool cold = true, Document plan = const {}}) =>
          compactBranch({
            'messages': [
              ...turns.take(3),
              {
                ...turns[3],
                'content': '答',
                'usage': {
                  'firstInputTokens': input,
                  'lastOutputTokens': 1,
                  'cacheReadTokens': input,
                  'inputTokens': 10000,
                  'lastInputTokens': 8900,
                  'requests': [
                    {'request': 1, 'inputTokens': input},
                    {'request': 2, 'inputTokens': 8900}
                  ],
                }
              }
            ]
          }, 3, (data) async => 'ok',
              cold: cold,
              limit: 1000,
              settings: automatic({'recent': 1, ...plan}));
      expect((await run(448))['skipped'], true);
      expect((await run(449))['throughId'], 'a0');
      expect((await run(449, cold: false))['skipped'], true);
      expect((await run(449, plan: {'coldAfter': 0}))['skipped'], true);
      expect((await run(449, plan: {'coldTrigger': 37.5}))['skipped'], true);
      expect((await run(499, plan: {'coldTrigger': 50}))['throughId'], 'a0');
      expect((await run(899, cold: false))['throughId'], 'a0');
    });

    test(
        'cumulative, last-tool or truncated usage cannot trigger cold compression',
        () async {
      for (final sample in [
        {'requestCount': 3},
        {
          'requests': [
            {'request': 2, 'inputTokens': 7500}
          ]
        },
        {
          'requests': [
            {'request': 1},
            {'request': 2, 'inputTokens': 7500}
          ]
        },
        {
          'requests': [
            {'request': 1, 'inputTokens': 1100},
            {'request': 2, 'inputTokens': 7500}
          ]
        },
        {
          'firstInputTokens': 6500,
          'memoryInputTokens': 2200,
          'transientInputTokens': 1800
        },
      ]) {
        final session = {
          'messages': [
            ...turns.take(2),
            {
              ...turns[2],
              'images': [
                {'data': 'private'}
              ]
            },
            {
              ...turns[3],
              'usage': {
                'inputTokens': 32000,
                'lastInputTokens': 7500,
                'cacheReadTokens': 6400,
                ...sample,
              }
            }
          ]
        };
        final result = await compactBranch(
            session, 3, (body) async => fail(body),
            limit: 8000,
            settings: automatic({'recent': 1}),
            cold: true,
            adaptive: true);
        expect(result, {'skipped': true});
      }
    });
    test(
        'fixed prompt overhead alone never consumes the only short recent answer',
        () async {
      final session = <String, dynamic>{
        'messages': [
          ...turns.take(3),
          {
            ...turns[3],
            'usage': {'firstInputTokens': 980, 'historyInputTokens': 52},
          },
        ],
      };
      final prepared = await compactBranch(session, 3, (body) async {
        expect(body, isNot(contains('archive1')));
        return 'first';
      }, adaptive: true, settings: automatic({'recent': 1}), limit: 1000);
      expect(prepared['throughId'], 'a0');
      session['contextSummary'] = {'throughId': 'a0', 'text': 'first'};
      final followup = await compactBranch(
          session, 3, (body) async => fail(body),
          adaptive: true, settings: automatic({'recent': 1}), limit: 1000);
      expect(followup, {'skipped': true});
    });

    test(
        'keeps six recent turns when they fit and relaxes only for the necessary prefix',
        () async {
      final session = {
        'messages': [
          {'role': 'user', 'id': 'large', 'content': '长' * 950},
          {'role': 'assistant', 'id': 'largeAnswer', 'content': '开头'},
          ...turns,
          {'role': 'user', 'id': 'last', 'content': '最新问题'},
          {'role': 'assistant', 'id': 'reply', 'content': '最新回答'},
        ]
      };
      final result = await compactBranch(session, 13, (body) async {
        expect(body, isNot(contains('archive')));
        return '短摘要';
      }, limit: 1000, adaptive: true, settings: automatic());
      expect(result['throughId'], 'largeAnswer');
      final shorter = {
        'messages': (session['messages'] as List).take(6).toList()
      };
      expect(
          await compactBranch(shorter, 5, (body) async => fail(body),
              limit: 1000, settings: automatic()),
          {'skipped': true});
      final reduced = await compactBranch(shorter, 5, (body) async {
        expect(body, isNot(contains('archive')));
        return '短摘要';
      }, limit: 1000, adaptive: true, settings: automatic());
      expect(reduced['throughId'], 'largeAnswer');
    });

    test(
        'a single oversized turn fits escaped JSON, preserves Unicode and leaves the pending question alone',
        () async {
      final question = '段\n"\\😀\u0000' * 220;
      final answer = '🌟答\t\r"\\\b' * 360;
      final prior = '旧摘要"\\\n' * 40;
      final session = {
        'contextSummary': {'throughId': 'a0', 'text': prior},
        'messages': [
          ...turns.take(2),
          {
            'role': 'user',
            'id': 'long',
            'content': question,
            'images': [
              {'data': 'private image'}
            ]
          },
          {'role': 'assistant', 'id': 'answer', 'content': answer},
          {'role': 'user', 'id': 'current', 'content': 'do not summarize this'},
        ]
      };
      final raw = jsonEncode(session);
      final received = {'user': '', 'assistant': ''};
      final fragments = <Map>[];
      final result = await compactBranch(session, 4, (data) async {
        expect(data.length, lessThanOrEqualTo(1024));
        expect(data, isNot(contains('archive0')));
        expect(data, isNot(contains('private image')));
        expect(data, isNot(contains('do not summarize this')));
        final body = jsonDecode(data);
        expect(
            body['prior'], fragments.isEmpty ? prior : '摘要${fragments.length}');
        fragments.add(body['fragment']);
        expect(fragments.last['index'], fragments.length);
        for (final row in body['turns'].single) {
          final text = row['content'] as String;
          expect(utf8.decode(utf8.encode(text)), text);
          if (row['role'] == 'user') expect(row['imageOmitted'], true);
          received[row['role']] = received[row['role']]! + text;
        }
        return '摘要${fragments.length}';
      }, limit: 1000, adaptive: true, settings: automatic({'material': 1024}));
      expect(fragments.length, greaterThan(3));
      expect(fragments.where((f) => f['last'] == true).single, fragments.last);
      expect(received, {'user': question, 'assistant': answer});
      expect(
          result, {'summary': '摘要${fragments.length}', 'throughId': 'answer'});
      expect(jsonEncode(session), raw);
    });

    test(
        'bounded retries shrink the rejected fragment without replaying successful ones',
        () async {
      final content = '示' * 3300;
      final session = {
        'messages': [
          {'role': 'user', 'id': 'u', 'content': content},
          {'role': 'assistant', 'id': 'a', 'content': '答'},
        ]
      };
      int failures = 0, accepted = 0;
      var received = '';
      final result = await compactBranch(session, 1, (data) async {
        if (data.length > 2000 || (accepted == 1 && failures == 1)) {
          failures++;
          throw const ModelInputTooLarge();
        }
        final body = jsonDecode(data);
        expect(body['fragment']['index'], ++accepted);
        for (final row in body['turns'].single) {
          if (row['role'] == 'user') received += row['content'] as String;
        }
        return '简述';
      }, limit: 1000, adaptive: true, settings: automatic());
      expect(result['throughId'], 'a');
      expect(failures, 2);
      expect(received, content);
    });

    test(
        'a failed last fragment never advances past a previous complete checkpoint',
        () async {
      final session = {
        'messages': [
          ...turns.take(2),
          {'role': 'user', 'id': 'u', 'content': '字' * 2800},
          {'role': 'assistant', 'id': 'a', 'content': '结束'},
        ]
      };
      final original = jsonEncode(session);
      int partialCalls = 0;
      Future<String> reply(String data) async {
        final body = jsonDecode(data);
        if (body['fragment'] == null) return 'first checkpoint';
        if (body['fragment']['last'] == true)
          throw const FormatException('last fragment');
        partialCalls++;
        return 'temporary';
      }

      final plan = automatic({'batch': 1, 'material': 1024});
      final result = await compactBranch(session, 3, reply,
          limit: 1000, adaptive: true, settings: plan);
      expect(result,
          {'summary': 'first checkpoint', 'throughId': 'a0', 'partial': true});
      expect(partialCalls, greaterThan(0));
      expect(jsonEncode(session), original);
      final withSaved = {
        ...session,
        'contextSummary': {'throughId': 'a0', 'text': 'existing'}
      };
      await expectLater(
          compactBranch(withSaved, 3, reply,
              limit: 1000, adaptive: true, settings: plan),
          throwsFormatException);
      expect(
          withSaved['contextSummary'], {'throughId': 'a0', 'text': 'existing'});
    });

    test(
        'authorization, cancellation and conflicts always propagate even after a good batch',
        () async {
      final session = {
        'messages': [
          for (int i = 0; i < 4; i++) ...[
            {'role': 'user', 'id': 'u$i', 'content': '字' * 1100},
            {'role': 'assistant', 'id': 'a$i', 'content': '答'},
          ]
        ]
      };
      for (final error in [
        const ConversationConflict(),
        const ServicesChanged(),
        http.RequestAbortedException(),
        AiFailure('model_403')
      ]) {
        int calls = 0;
        await expectLater(
            compactBranch(session, 7, (body) async {
              if (++calls > 1) throw error;
              return 'summary';
            }, limit: 1000, adaptive: true, settings: automatic({'batch': 2})),
            throwsA(same(error)));
        expect(calls, 2);
      }
    });

    test(
        'incomplete history has explicit status and cannot become the checkpoint',
        () async {
      final session = {
        'messages': [
          ...turns.take(2),
          {...turns[2], 'id': 'unanswered'},
          ...turns.skip(4).take(1),
          {...turns[5], 'interruption': 'stopped'},
          ...turns.skip(6).take(3),
          {...turns[9], 'interruption': 'interrupted'},
          {'role': 'user', 'id': 'next', 'content': 'PENDING'},
        ]
      };
      final result = await compactBranch(session, 9, (data) async {
        final sent = jsonDecode(data)['turns'];
        expect(sent[1].single['unanswered'], true);
        expect(sent[2].last['interruption'], 'stopped');
        expect(data, isNot(contains('PENDING')));
        expect(data, isNot(contains('archive4')));
        return 'earlier only';
      }, pending: 1000, limit: 1000, adaptive: true, settings: automatic());
      expect(result['throughId'], 'a3');
      expect(
          await compactBranch({
            'messages': [
              turns[0],
              {...turns[1], 'interruption': 'stopped'},
            ]
          }, 1, (data) async => fail(data),
              pending: 1000,
              limit: 1000,
              adaptive: true,
              settings: automatic()),
          {'skipped': true});
    });

    test(
        'a large interrupted answer can be covered only through a later complete answer',
        () async {
      final session = {
        'messages': [
          turns[0],
          {...turns[1], 'content': '字' * 920, 'interruption': 'stopped'},
          ...turns.skip(2).take(4),
        ]
      };
      final result = await compactBranch(session, 5, (data) async {
        final batch = jsonDecode(data)['turns'];
        expect(batch.first.last['interruption'], 'stopped');
        expect(batch.last.last['content'], 'archive1');
        expect(data, isNot(contains('archive2')));
        return 'stopped then answered';
      }, limit: 1000, adaptive: true, settings: automatic());
      expect(result['throughId'], 'a1');
    });

    test(
        'new summaries may grow with new material but never exceed everything they replace',
        () async {
      final session = {
        'messages': turns,
        'contextSummary': {'throughId': 'a0', 'text': 'old'}
      };
      final result = await compactBranch(session, 9, (data) async {
        expect(jsonDecode(data)['prior'], 'old');
        expect(data, isNot(contains('archive0')));
        return 'a longer but still compact summary';
      });
      expect(result['throughId'], 'a3');
      await expectLater(compactBranch(session, 9, (data) async => '超长摘要' * 100),
          throwsFormatException);
      expect(session['contextSummary'], {'throughId': 'a0', 'text': 'old'});
    });

    test('an existing summary on a sibling is never reused', () async {
      final session = {
        'messages': [
          ...turns.take(2),
          {
            'role': 'assistant',
            'id': 'sibling',
            'content': 'secret answer',
            'parent': 0
          },
          {...turns[2], 'parent': 1},
          turns[3],
        ],
        'contextSummary': {'throughId': 'sibling', 'text': 'secret recap'}
      };
      final result = await compactBranch(session, 4, (data) async {
        expect(jsonDecode(data)['prior'], '');
        expect(data, contains('archive0'));
        expect(data, isNot(contains('secret')));
        return 'updated';
      });
      expect(result['throughId'], 'a0');
    });
  });
  group('loopback compression', () {
    late Directory dir;
    late AnxCloudApp app;
    late HttpServer server, model;
    late Map<String, String> headers;
    final requests = <Map>[];
    late Completer<void> started, release;
    bool hold = false, fail = false, browserScenario = false;
    final firstAttempt = <int>{};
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
      firstAttempt.clear();
      browserScenario = false;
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
        final chatCount = browserScenario
            ? requests.where((data) => data['model'] == 'main').length
            : 0;
        // Only the first automatic attempt for each of the two test chats
        // fails. The browser has no request to intercept in managed mode.
        if (fail ||
            (browserScenario &&
                body['model'] == 'compact' &&
                chatCount % 4 == 1 &&
                firstAttempt.add(chatCount))) req.response.statusCode = 500;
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
          'usage': {
            // The third question recalls original pairs within the budget.
            // Include their temporary cost in the upstream sample
            // so this scenario still tests discarding an unused preview.
            // The book fixture follows four global questions. Its metadata
            // and unavailable-chapter notice cost 58 extra temporary tokens.
            // Report them so both fixtures model the same reusable overhead.
            'prompt_tokens': !browserScenario
                ? 3900
                : chatCount % 4 == 3
                    ? 3750
                    : chatCount > 4 && body['model'] == 'main'
                        ? 3588
                        : 3530,
            'completion_tokens': 2
          }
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
      expect(requests.last['max_tokens'], 300);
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
        browserScenario = true;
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
        print('Provider order: ${requests.map((r) => r['model']).join(' ')}');
        expect(result.exitCode, 0, reason: result.stderr.toString());
        // Per session: answer, failed after-turn summary, preflight retry,
        // answer without a duplicate summary, recall answer, next preview,
        // explicit manual rebuild, and finally the post-clear answer.
        expect(requests.map((b) => b['model']).toList(), [
          for (int i = 0; i < 2; i++) ...[
            'main',
            'compact',
            'compact',
            'main',
            'main',
            'compact',
            'compact',
            'main',
          ]
        ]);
        final splitAfter = await snapshot('split');
        expect(splitAfter['leaves'], split['leaves']);
        expect(splitAfter['messages'], split['messages']);
        expect(splitAfter['contextSummary'], isNull);
        final chats = requests.where((b) => b['model'] == 'main').toList();
        expect(chats, hasLength(8));
        expect(firstAttempt, {1, 5});
        for (final index in [2, 6]) {
          final sent = jsonEncode(chats[index]);
          // All five original pairs fit and must survive the former three-pair
          // cut. Each appears once, through recall, not duplicated in history.
          expect(sent, contains('早期对话片段'));
          for (int n = 0; n < 5; n++) {
            expect('archive$n'.allMatches(sent), hasLength(1));
          }
          expect(sent, isNot(contains('split answer only')));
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
