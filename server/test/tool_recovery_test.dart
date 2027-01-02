import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:anx_cloud_server/services/web_lookup.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

Future<String> _run(String protocol, Map<String, ReaderTool> tools,
    List<List<Json>> frames, List<Json> requests, List<List<Json>> receipts,
    {bool chatTurn = true,
    List<({String name, Json args})> replay = const [],
    void Function(String, Json, AiFailure)? onFailure,
    void Function(String, Json)? onRecovered,
    bool Function()? allowed,
    Future<void>? abort}) async {
  final answer = StringBuffer();
  final client = MockClient((req) async {
    requests.add(jsonDecode(utf8.decode(req.bodyBytes)));
    return http.Response(
        jsonEncode(modelFrame(protocol, frames.removeAt(0))), 200);
  });
  addTearDown(client.close);
  await streamModel(client,
      provider: {
        'protocol': protocol,
        'model': 'test',
        'baseUrl': 'http://localhost'
      },
      systemPrompt: '',
      messages: const [
        {'role': 'user', 'content': 'question'}
      ],
      tools: tools,
      onDelta: answer.write,
      onToolSteps: receipts.add,
      chatTurn: chatTurn,
      replayQueries: replay,
      allowed: allowed,
      abort: abort,
      onQueryFailure: onFailure,
      onQueryRecovered: onRecovered);
  return answer.toString();
}

void main() {
  for (final protocol in ['responses', 'openai', 'gemini', 'anthropic']) {
    test('$protocol distinguishes an empty answer from a malformed envelope',
        () async {
      final empty =
          jsonEncode(modelFrame(protocol, [])).replaceFirst('"done"', '""');
      for (final (body, code) in [(empty, 'empty'), ('{}', 'format')]) {
        final client = MockClient((req) async => http.Response(body, 200));
        await expectLater(
            streamModel(client,
                provider: {
                  'protocol': protocol,
                  'model': 'test',
                  'baseUrl': 'http://localhost'
                },
                systemPrompt: '',
                messages: const [
                  {'role': 'user', 'content': 'question'}
                ],
                onDelta: (_) => fail('no public answer')),
            throwsA(isA<AiFailure>()
                .having((e) => e.code, 'code', 'model_$code')
                .having((e) => AiFailure.upstream('agent', e).code,
                    'agent code', 'agent_$code')));
      }
    });
    test(
        '$protocol repeats only the failed invocation with its original arguments, then summarizes once',
        () async {
      final requests = <Json>[], receipts = <List<Json>>[];
      final failed = <({String name, Json args})>[];
      final recovered = <({String name, Json args})>[];
      final invocations = <int>[];
      final tools = {
        'search_notes': ReaderTool.structured('search', {}, (args) async {
          final page = args['offset'] as int;
          invocations.add(page);
          if (page == 5) {
            (args['filters'] as List).clear();
            if (invocations.length == 2) throw AiFailure('agent_429');
          }
          return {
            'notes': [
              {'excerpt': page == 5 ? 'fresh evidence' : 'old evidence'}
            ]
          };
        }),
        'create_book_note': ReaderTool.structured(
            'must never run', {}, (_) async => fail('write')),
      };
      void record(String name, Json args, AiFailure error) {
        expect(error.code, 'agent_429');
        failed.add((name: name, args: args));
      }

      final arguments = {
        'offset': 5,
        'filters': ['synthetic-term']
      };
      await _run(
          protocol,
          tools,
          [
            [
              {...toolCall('one', 'search_notes'), 'arguments': '{"offset":0}'},
              {
                ...toolCall('two', 'search_notes'),
                'arguments': jsonEncode(arguments)
              },
            ],
            []
          ],
          requests,
          receipts,
          onFailure: record);
      expect(requests, hasLength(2));
      expect(failed, hasLength(1));
      expect(failed.single.name, 'search_notes');
      expect(failed.single.args, arguments);
      requests.clear();
      receipts.clear();
      final answer = await _run(protocol, tools, [[]], requests, receipts,
          replay: failed,
          onFailure: record,
          onRecovered: (name, args) => recovered.add((name: name, args: args)));
      expect(answer, 'done');
      expect(invocations, [0, 5, 5]);
      expect(failed, hasLength(1));
      expect(failed.single.args, arguments);
      expect(recovered.single.name, 'search_notes');
      expect(recovered.single.args, arguments);
      expect(receipts.first.single['status'], 'pending');
      expect(receipts.last.single['status'], 'success');
      final summary = requests.single;
      expect(summary['tools'], isNull);
      final history =
          summary['input'] ?? summary['messages'] ?? summary['contents'];
      if (protocol == 'responses') {
        expect(history, hasLength(2));
        expect(history.first['content'], 'question');
        expect(history.last['content'], startsWith('【本轮附加信息】'));
      }
      final String content = protocol == 'gemini'
          ? history.single['parts'].single['text']
          : (history as List).map((m) => m['content']).join('\n');
      expect(content, startsWith('question'));
      expect(content, contains('仅作参考'));
      expect(content, contains('读者随后主动选择'));
      expect(content, contains('"status":"success"'));
      expect(content, contains('只根据本次结果'));
      expect(content, contains('fresh evidence'));
      expect(
          content,
          isNot(
              matches(RegExp('old evidence|synthetic-term|create_book_note'))));
    });
    test(
        '$protocol distinguishes denied skill targets from malformed fields and runs the clock',
        () async {
      final requests = <Json>[], receipts = <List<Json>>[];
      var skills = 0, clocks = 0;
      final tools = {
        'current_time': ReaderTool.structured('clock', {}, (_) async {
          clocks++;
          return {'utcIso': 'date-fixture'};
        }),
        'load_reading_skill': ReaderTool('skill', 'skill', (id) async {
          skills++;
          return {'method': 'PRIVATE'};
        }, allowed: ['inspection']),
      };
      List<Json> frame(Object skill) => [
            toolCall('clock', 'current_time'),
            {
              ...toolCall('skill', 'load_reading_skill'),
              'arguments': jsonEncode({'skill': skill})
            },
          ];
      for (final (skill, code) in [
        ('terms', 'tool_scope'),
        (42, 'tool_input')
      ]) {
        requests.clear();
        receipts.clear();
        final before = clocks;
        final reply = await _run(
            protocol, tools, [frame(skill), []], requests, receipts,
            onFailure: (_, __, ___) =>
                fail('no refused skill may be replayed'));
        expect(reply, 'done');
        expect(skills, 0);
        expect(clocks, before + 1);
        expect(requests, hasLength(2));
        expect(requests.last['tools'], requests.first['tools']);
        expect(jsonEncode(requests.last), contains(code));
        expect(jsonEncode(requests.last), contains('date-fixture'));
        expect(jsonEncode([receipts, requests]), isNot(contains('PRIVATE')));
        expect(jsonEncode(receipts), isNot(contains('terms')));
        expect(receipts.last.map((s) => s['status']), ['success', 'skipped']);
        expect(receipts.last.last['code'], code);
      }
    });
    test(
        '$protocol preserves success, error and independent later result with paired IDs',
        () async {
      final requests = <Json>[], receipts = <List<Json>>[];
      final text = await _run(
          protocol,
          {
            'current_time': ReaderTool.structured(
                'time', {}, (_) async => {'utcIso': 'date-fixture'}),
            'search_web': ReaderTool.structured(
                'web', {}, (_) async => throw AiFailure('search_429')),
            'calculator': ReaderTool.structured(
                'calculator', {}, (_) async => {'result': 42}),
          },
          [
            [
              toolCall('one', 'current_time'),
              toolCall('two', 'search_web'),
              toolCall('three', 'calculator')
            ],
            [],
          ],
          requests,
          receipts);
      expect(text, 'done');
      expect(receipts.last.map((e) => e['status']),
          ['success', 'failed', 'success']);
      final saved = messageToolReceipts({'type': 'ai'}, receipts.last,
          allowLegacy: false);
      expect(saved, receipts.last);
      expect(saved[1]['message'], contains('限流'));
      final body = requests.last;
      final List history =
          body['input'] ?? body['contents'] ?? body['messages'];
      final List output = switch (protocol) {
        'gemini' =>
          history.last['parts'].map((p) => p['functionResponse']).toList(),
        'anthropic' => history.last['content'],
        _ => history.sublist(history.length - 3)
      };
      expect(
          output.map((o) =>
              o['call_id'] ?? o['id'] ?? o['tool_call_id'] ?? o['tool_use_id']),
          ['one', 'two', 'three']);
      expect(jsonEncode(output[0]), contains('date-fixture'));
      expect(jsonEncode(output[1]), contains('search_429'));
      expect(jsonEncode(output[2]), contains('42'));
      if (protocol == 'anthropic') expect(output[1]['is_error'], isTrue);
    });
    test(
        '$protocol parallel reads may finish in reverse while receipts stay in request order',
        () async {
      final requests = <Json>[], receipts = <List<Json>>[];
      final finished = <String>[];
      final second = Completer<void>();
      final reply = await _run(
          protocol,
          {
            'current_time': ReaderTool.structured('clock', {}, (_) async {
              await second.future.timeout(const Duration(seconds: 2));
              finished.add('first');
              return {'utcIso': 'first-time'};
            }),
            'search_web': ReaderTool.structured('web', {}, (_) async {
              finished.add('second');
              second.complete();
              throw AiFailure('search_429');
            }),
          },
          [
            [
              toolCall('first', 'current_time'),
              toolCall('second', 'search_web')
            ],
            []
          ],
          requests,
          receipts);
      expect(reply, 'done');
      expect(finished, ['second', 'first']);
      expect(
          receipts.last.map((r) => r['name']), ['current_time', 'search_web']);
      expect(receipts.last.map((r) => r['status']), ['success', 'failed']);
      expect(receipts.last.last['code'], 'search_429');
      expect(receipts.first.first['status'], 'pending');
      for (final snapshot in receipts) {
        expect(snapshot.map((r) => r['name']),
            ['current_time', 'search_web'].take(snapshot.length));
      }
      final data = jsonEncode(requests.last);
      expect(data.indexOf('first-time'), greaterThanOrEqualTo(0));
      expect(
          data.indexOf('search_429'), greaterThan(data.indexOf('first-time')));
    });
  }

  test(
      'the 1024-round guard counts exchanges and allows exactly one tool-free finish',
      () async {
    expect(maxToolIterations, 1024);
    var requests = 0, executions = 0;
    final client = MockClient((req) async {
      final round = ++requests;
      // Do not retain the growing 1,024-request history in the fixture.
      if (round == 1 || round >= maxToolIterations) {
        final body = jsonDecode(utf8.decode(req.bodyBytes));
        if (round <= maxToolIterations) {
          expect(body['tools'], isNotEmpty);
        } else {
          expect(round, maxToolIterations + 1);
          expect(body['tools'], isNull);
          final List history = body['input'];
          final outputs =
              history.where((item) => item['type'] == 'function_call_output');
          expect(outputs.map((item) => item['call_id']), [
            'extra',
            for (var i = 1; i <= maxToolIterations; i++) 'round-$i'
          ]);
        }
      }
      return http.Response(
          jsonEncode(modelFrame('responses', [
            if (round == 1) toolCall('extra', 'calculator'),
            toolCall('round-$round', 'calculator'),
          ])),
          200);
    });
    addTearDown(client.close);
    await expectLater(
      streamModel(
        client,
        provider: {
          'protocol': 'responses',
          'model': 'test',
          'baseUrl': 'http://localhost',
        },
        systemPrompt: '',
        messages: const [
          {'role': 'user', 'content': 'question'}
        ],
        chatTurn: true,
        tools: {
          'calculator': ReaderTool.structured(
              'calc', {}, (_) async => {'result': ++executions})
        },
        onDelta: (_) => fail('the provider never sent reply text'),
      ),
      throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_summary')),
    );
    expect(requests, maxToolIterations + 1);
    expect(executions, maxToolIterations + 1);
  });

  test('single-field tools preserve long queries and reject empty inputs',
      () async {
    final values = <String>[];
    final search = ReaderTool('search', 'query', (value) async {
      values.add(value);
      return {};
    });
    final longQuery = '长' * 4096;
    expect(search.schema['properties']['query'], isNot(contains('maxLength')));
    await search.invoke({'query': longQuery});
    await expectLater(search.invoke({'query': '  '}), throwsFormatException);
    expect(values, [longQuery]);
  });

  test('replay preflights every grant and object before dispatch', () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    var called = 0;
    final tools = {
      for (final name in [
        'calculator',
        'search_book',
        'create_book_note',
        'render_visualization'
      ])
        name: ReaderTool.structured('fixture', {}, (_) async {
          called++;
          return {};
        })
    };
    final clock = (name: 'calculator', args: <String, dynamic>{});
    for (final (list, code) in [
      (
        [
          clock,
          (name: 'search_book', args: <String, dynamic>{'bookKey': 'other'})
        ],
        'tool_scope'
      ),
      for (final name in [
        'search_web',
        'create_book_note',
        'render_visualization'
      ])
        ([clock, (name: name, args: <String, dynamic>{})], 'tool_denied'),
    ]) {
      await expectLater(
          _run('responses', tools, [], requests, receipts,
              replay: list,
              onFailure: (_, __, ___) =>
                  fail('preflight is not a failed execution')),
          throwsA(isA<AiFailure>().having((e) => e.code, 'code', code)));
    }
    expect(called, 0);
    expect(receipts, isEmpty);
    expect(requests, isEmpty);
  });

  test(
      'manual replay preserves all authorized calls even above the former limit',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final invoked = <int>[];
    final pages = [for (var i = 0; i < 13; i++) i, 0];
    final answer = await _run(
        'responses',
        {
          'search_notes': ReaderTool.structured('notes', {}, (args) async {
            final page = args['offset'] as int;
            invoked.add(page);
            return {'offset': page, 'notes': []};
          })
        },
        [[]],
        requests,
        receipts,
        replay: [
          for (final page in pages)
            (name: 'search_notes', args: <String, dynamic>{'offset': page}),
        ]);
    expect(answer, 'done');
    expect(invoked, pages);
    expect(receipts.last.map((s) => s['offset']), pages);
    expect(receipts.last.map((s) => s['status']), everyElement('success'));
    expect(requests.single['tools'], isNull);
  });

  test(
      'later replay targets stay within their preflight grant while awaiting the first one',
      () async {
    final second = <String, dynamic>{'bookKey': 'permitted'};
    final read = <String>[];
    final tools = {
      'current_time': ReaderTool.structured('clock', {}, (_) async {
        second['bookKey'] = 'other';
        return {'utcIso': 'date-fixture'};
      }),
      'search_book': ReaderTool.structured('fixture', {
        'properties': {
          'bookKey': {
            'enum': ['permitted']
          }
        },
      }, (args) async {
        read.add(args['bookKey']);
        return {};
      }),
    };
    final requests = <Json>[], receipts = <List<Json>>[];
    await _run('responses', tools, [[]], requests, receipts,
        replay: [
          (name: 'current_time', args: <String, dynamic>{}),
          (name: 'search_book', args: second)
        ]);
    expect(read, ['permitted']);
    expect(requests, hasLength(1));
    expect(receipts.last.map((s) => s['status']), ['success', 'success']);
  });

  test(
      'replay stops on cancellation and revocation without reporting stale evidence',
      () async {
    var permitted = true, count = 0;
    final requests = <Json>[], receipts = <List<Json>>[];
    final tools = {
      'calculator': ReaderTool.structured('fixture', {}, (_) async {
        count++;
        permitted = false;
        return {'result': 42, 'expression': '6*7'};
      })
    };
    final list =
        List.filled(2, (name: 'calculator', args: <String, dynamic>{}));
    await expectLater(
        _run('responses', tools, [], requests, receipts,
            replay: list, abort: Future<void>.value()),
        throwsA(isA<ServicesChanged>()));
    expect(count, 0);
    await expectLater(
        _run('responses', tools, [], requests, receipts,
            replay: list, allowed: () => permitted),
        throwsA(isA<ServicesChanged>()));
    expect(count, 1);
    expect(requests, isEmpty);
    expect(jsonEncode(receipts), isNot(contains('42')));
  });

  test(
      'replay retains fresh data, fixed references and memory exactly once after trimming',
      () async {
    final original = [
      {'role': 'user', 'content': 'old ' * 6000},
      {'role': 'assistant', 'content': 'old reply'},
      {'role': 'user', 'content': 'current question'},
    ];
    var sent = 0, removed = 0;
    final client = MockClient((req) async {
      sent++;
      final payload = jsonDecode(utf8.decode(req.bodyBytes));
      final input = payload['input'] as List;
      expect(input, hasLength(3));
      expect(input.first['content'], 'fixed-memory');
      expect(input[1]['content'], 'fixed-pin\n\ncurrent question');
      expect('fresh-evidence'.allMatches(input.last['content']), hasLength(1));
      expect(payload['tools'], isNull);
      return http.Response(jsonEncode(modelFrame('responses', [])), 200);
    });
    Future<void> run(String evidence) => streamModel(client,
        provider: {
          'protocol': 'responses',
          'model': 'test',
          'baseUrl': 'http://localhost',
          'contextLimit': 2048,
          'maxTokens': 256
        },
        messages: original,
        chatTurn: true,
        systemPrompt: '',
        onDelta: (_) {},
        tools: {
          'search_notes': ReaderTool.structured(
              'fixture',
              {},
              (_) async => {
                    'notes': [
                      {'excerpt': evidence}
                    ]
                  })
        },
        replayQueries: [(name: 'search_notes', args: <String, dynamic>{})],
        pinnedReferences: {'fixed-pin': 0},
        memoryReferences: {0: 'fixed-memory'},
        onTrim: (n) => removed = n);
    await run('fresh-evidence');
    expect(sent, 1);
    expect(removed, 2);
    expect(original.last['content'], 'current question');
    await expectLater(
        run('too-large' * 6000), throwsA(isA<ModelInputTooLarge>()));
    expect(sent, 1);
  });

  test(
      'an unsuccessful replay remains retryable and reports its original service failure',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final failures = <String>[];
    final tools = {
      'search_web': ReaderTool(
          'web', 'query', (_) async => throw AiFailure('search_429')),
    };
    await expectLater(
        _run('responses', tools, [], requests, receipts,
            replay: [
              (name: 'search_web', args: <String, dynamic>{'query': 'original'})
            ],
            onFailure: (name, args, e) =>
                failures.add('$name/${args["query"]}/${e.code}')),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'search_429')));
    expect(failures, ['search_web/original/search_429']);
    expect(requests, isEmpty);
    expect(receipts.last.single['status'], 'failed');
    expect(jsonEncode(receipts), isNot(contains('original')));
  });

  test(
      'partial manual replay summarizes fresh evidence and retains only failed queries for retry',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final retry = <String>[];
    final seen = <String>[];
    final answer = await _run(
        'responses',
        {
          'search_web': ReaderTool('web', 'query', (query) async {
            seen.add(query);
            if (query == 'failed') throw AiFailure('search_429');
            return {
              'results': [
                {'title': 'fresh evidence'}
              ]
            };
          }),
          'calculator': ReaderTool.structured(
              'not selected', {}, (_) async => fail('unrequested calculation')),
        },
        [[]],
        requests,
        receipts,
        replay: [
          for (final query in ['failed', 'ok'])
            (name: 'search_web', args: <String, dynamic>{'query': query})
        ],
        onFailure: (name, args, e) =>
            retry.add('$name/${args["query"]}/${e.code}'));
    expect(answer, 'done');
    expect(seen, ['failed', 'ok']);
    expect(retry, ['search_web/failed/search_429']);
    expect(receipts.last.map((r) => r['status']), ['failed', 'success']);
    final summary = requests.single;
    expect(summary['tools'], isNull);
    expect(jsonEncode(summary['input']), contains('fresh evidence'));
    expect(jsonEncode(summary['input']), contains('search_429'));
    final message = summary['input'].last['content'] as String;
    final entries = jsonDecode(message.split('\n').last) as List;
    expect(entries.map((r) => r['status']), ['failed', 'success']);
    expect(entries.first['result']['code'], 'search_429');
    expect(entries.last['result']['results'].single['title'], 'fresh evidence');
  });

  test(
      'a failed search and successful calculation both reach the model without prefixed text',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final text = await _run(
        'responses',
        {
          'search_web': ReaderTool.structured(
              'web', {}, (_) async => throw AiFailure('search_429')),
          'calculator': ReaderTool.structured(
              'calculator', {}, (_) async => {'result': 42}),
        },
        [
          [toolCall('one', 'search_web'), toolCall('two', 'calculator')],
          [],
        ],
        requests,
        receipts);
    expect(text, 'done');
    expect(jsonEncode(requests.last), contains('search_429'));
    expect(jsonEncode(requests.last), contains('42'));
    expect(receipts.last.map((r) => r['status']), ['failed', 'success']);
  });

  test(
      'tool requests from a replay summary never execute or trigger a new call',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    var count = 0;
    await expectLater(
        _run(
            'responses',
            {
              'calculator': ReaderTool.structured(
                  'fixture', {}, (_) async => {'result': ++count}),
            },
            [
              [toolCall('again', 'calculator')]
            ],
            requests,
            receipts,
            replay: [(name: 'calculator', args: <String, dynamic>{})]),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_denied')));
    expect(count, 1);
    expect(requests, hasLength(1));
    expect(requests.single['tools'], isNull);
  });

  test(
      'missing or duplicate identities reject a complete batch before dispatch',
      () async {
    for (final second in [
      toolCall('one', 'calculator'),
      {...toolCall('two', 'calculator')}..remove('call_id')
    ]) {
      var invoked = false;
      final requests = <Json>[], receipts = <List<Json>>[];
      await expectLater(
          _run(
              'responses',
              {
                'calculator': ReaderTool.structured('calc', {}, (_) async {
                  invoked = true;
                  return {};
                })
              },
              [
                [toolCall('one', 'calculator'), second]
              ],
              requests,
              receipts),
          throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_id')));
      expect(invoked, isFalse);
      expect(requests, hasLength(1));
      expect(receipts, isEmpty);
    }
  });

  test('a prior call ID cannot be replayed under a new batch or another name',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    var called = 0;
    await expectLater(
        _run(
            'responses',
            {
              'calculator': ReaderTool.structured('calc', {}, (_) async {
                called++;
                return {'result': 42};
              })
            },
            [
              [toolCall('seen', 'calculator')],
              [toolCall('fresh', 'calculator'), toolCall('seen', 'unknown')],
            ],
            requests,
            receipts),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_id')));
    expect(called, 1);
    expect(requests, hasLength(2));
    expect(receipts.last.single['status'], 'success');
  });

  test('a utility request cannot use chat recovery for an unadvertised tool',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    var invoked = false;
    await expectLater(
      _run(
          'responses',
          {
            'calculator': ReaderTool.structured('calc', {}, (_) async {
              invoked = true;
              return {};
            })
          },
          [
            [toolCall('first', 'calculator'), toolCall('other', 'unknown')]
          ],
          requests,
          receipts,
          chatTurn: false),
      throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_denied')),
    );
    expect(invoked, isFalse);
    expect(requests, hasLength(1));
    expect(receipts, isEmpty);
  });

  test('a failed table of contents does not preempt an authorized chapter read',
      () async {
    final failed = <String>[];
    final receipts = <List<Json>>[];
    final requests = <Json>[];
    final reads = <String>[];
    final tools = {
      'current_book_toc': ReaderTool.structured(
          'toc', {}, (_) async => throw AiFailure('tool_failed')),
      'read_chapter': ReaderTool.structured('read', {
        'properties': {
          'href': {'type': 'string'}
        }
      }, (args) async {
        reads.add(args['href']);
        return {'content': 'known chapter'};
      }),
    };
    final batch = [
      toolCall('one', 'current_book_toc'),
      {
        ...toolCall('two', 'read_chapter'),
        'arguments': '{"href":"known.xhtml"}'
      }
    ];
    await _run('responses', tools, [batch, []], requests, receipts,
        onFailure: (name, args, error) => failed.add(name));
    expect(failed, ['current_book_toc']);
    expect(reads, ['known.xhtml']);
    expect(receipts.last.map((s) => s['status']), ['failed', 'success']);
    expect(jsonEncode(requests.last), contains('known chapter'));
  });

  test(
      'an authorized proposal may follow a failed lookup, but an edition conflict stops it',
      () async {
    var drafts = 0;
    final receipts = <List<Json>>[];
    final tools = {
      'query_tags': ReaderTool.structured(
          'tag', {}, (_) async => throw const FormatException('PRIVATE')),
      'apply_book_tags': ReaderTool.structured('proposal', {}, (_) async {
        drafts++;
        return {'requiresConfirmation': true};
      }),
    };
    final batch = [
      toolCall('a', 'query_tags'),
      toolCall('b', 'apply_book_tags')
    ];
    final requests = <Json>[];
    await _run('responses', tools, [batch, []], requests, receipts);
    expect(receipts.last.map((s) => s['status']), ['failed', 'success']);
    expect(receipts.last.first['code'], 'tool_input');
    expect(receipts.last.last['requiresConfirmation'], isTrue);
    expect(jsonEncode([requests, receipts]), isNot(contains('PRIVATE')));
    expect(drafts, 1);
    tools['query_tags'] = ReaderTool.structured(
        'tag', {}, (_) async => throw const ConversationConflict());
    await expectLater(_run('responses', tools, [batch], [], []),
        throwsA(isA<ConversationConflict>()));
    expect(drafts, 1);
  });

  test('drafts and visualizations still execute sequentially in model order',
      () async {
    final trace = <String>[];
    final requests = <Json>[], receipts = <List<Json>>[];
    ReaderTool action(String name) =>
        ReaderTool.structured(name, {}, (_) async {
          trace.add('$name-start');
          await Future<void>.delayed(Duration.zero);
          trace.add('$name-end');
          return name == 'draft'
              ? {'requiresConfirmation': true}
              : {'accepted': true, 'viewIndex': 0};
        });
    final answer = await _run(
        'responses',
        {
          'create_book_note': action('draft'),
          'render_visualization': action('view')
        },
        [
          [
            toolCall('one', 'create_book_note'),
            toolCall('two', 'render_visualization')
          ],
          []
        ],
        requests,
        receipts);
    expect(answer, 'done');
    expect(trace, ['draft-start', 'draft-end', 'view-start', 'view-end']);
    expect(receipts.last.first['requiresConfirmation'], isTrue);
    expect(receipts.last.last['viewIndex'], 0);
  });

  test('main and delegated failures have distinct safe diagnostics', () async {
    for (final (status, category) in [
      (401, '401'),
      (403, '403'),
      (429, '429'),
      (503, '5xx')
    ]) {
      final client =
          MockClient((req) async => http.Response('PRIVATE', status));
      try {
        await streamModel(client,
            provider: {
              'protocol': 'responses',
              'model': 'test',
              'baseUrl': 'http://localhost'
            },
            systemPrompt: '',
            messages: const [
              {'role': 'user', 'content': 'question'}
            ],
            onDelta: (_) => fail('no provider error may appear in the answer'));
        fail('expected a failed request');
      } on AiFailure catch (failure) {
        expect(failure.code, 'model_$category');
        expect(AiFailure.upstream('agent', failure).code, 'agent_$category');
        expect(jsonEncode(failure.details), isNot(contains('PRIVATE')));
      }
    }
  });

  test(
      'a failed search alone returns a paired failure and preserves the model answer',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final answer = await _run(
        'responses',
        {
          'search_web': ReaderTool.structured(
              'web', {}, (_) async => throw AiFailure('search_429'))
        },
        [
          [toolCall('a', 'search_web')],
          []
        ],
        requests,
        receipts);
    expect(answer, 'done');
    expect(requests, hasLength(2));
    expect(receipts.last.single['status'], 'failed');
    expect(receipts.last.single['code'], 'search_429');
    expect(requests.last['tools'], requests.first['tools']);
    final result = requests.last['input'].last;
    expect(result['call_id'], 'a');
    expect(jsonDecode(result['output']), containsPair('code', 'search_429'));
  });

  test('only whitelisted diagnostics survive reopening a stored failure', () {
    final steps = messageToolReceipts({
      'type': 'ai'
    }, [
      {
        'name': 'search_web',
        'status': 'failed',
        'code': 'search_401',
        'message': 'PRIVATE'
      },
      {
        'name': 'search_web',
        'status': 'failed',
        'code': 'PRIVATE',
        'message': 'PRIVATE'
      },
    ], allowLegacy: false);
    expect(steps.first['message'], contains('密钥'));
    expect(jsonEncode(steps), isNot(contains('PRIVATE')));
  });

  test('Tavily resolves only bare origins and sends once, with no redirects',
      () async {
    for (final (base, path) in [
      ('https://gateway.invalid', '/search'),
      ('https://gateway.invalid/', '/search'),
      ('https://gateway.invalid/search', '/search'),
      ('https://gateway.invalid/v1/custom/', '/v1/custom/'),
      ('https://gateway.invalid:8443/tavily/search', '/tavily/search'),
    ]) {
      var requests = 0;
      final client = MockClient((req) async {
        requests++;
        expect(req.url.origin, Uri.parse(base).origin);
        expect(req.url.path, path);
        expect(req.followRedirects, isFalse);
        expect(req.headers['authorization'], 'Bearer TEST');
        expect(jsonDecode(req.body), {'query': 'EPUB', 'max_results': 1});
        return http.Response('{"results":[]}', 200);
      });
      await webLookup(client, {'baseUrl': base, 'apiKey': 'TEST'}, 'EPUB',
          Completer<void>().future,
          count: 1);
      expect(requests, 1);
    }
    for (final suffix in ['?x=y', '#hash', '/bad path', r'\bad']) {
      expect(searchEndpoint('https://gateway.invalid$suffix'), isNull);
    }
  });

  test(
      'web failures are sanitized, statuses and incompatible payloads are distinct',
      () async {
    final config = {'baseUrl': 'http://localhost/search', 'apiKey': 'PRIVATE'};
    for (final (status, body, code) in [
      (401, '', 'search_401'),
      (403, 'PRIVATE', 'search_403'),
      (404, 'PRIVATE', 'search_404'),
      (405, 'PRIVATE', 'search_405'),
      (307, 'PRIVATE', 'search_redirect'),
      (429, 'PRIVATE', 'search_429'),
      (503, 'PRIVATE', 'search_5xx'),
      (200, 'PRIVATE', 'search_format'),
      (200, '{"results":{}}', 'search_format'),
      (200, '{"results":[{"unexpected":1}]}', 'search_format'),
      (200, '{"results":[],"error":"PRIVATE"}', 'search_format'),
    ]) {
      final client = MockClient((_) async => http.Response(body, status));
      await expectLater(
          webLookup(client, config, 'EPUB', Completer<void>().future),
          throwsA(isA<AiFailure>().having((e) => e.code, 'code', code).having(
              (e) => e.toString(), 'description', isNot(contains('PRIVATE')))));
    }
    await expectLater(
        webLookup(MockClient((_) => Completer<http.Response>().future), config,
            'EPUB', Completer<void>().future,
            timeout: const Duration(milliseconds: 10)),
        throwsA(
            isA<AiFailure>().having((e) => e.code, 'code', 'search_timeout')));
    final empty = await webLookup(
        MockClient((_) async => http.Response('{"results":[]}', 200)),
        config,
        'EPUB',
        Completer<void>().future);
    expect(empty, isEmpty);
  });
}
