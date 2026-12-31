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
    {bool latest = false,
    List<({String name, Json args})> replay = const [],
    void Function(String, Json, AiFailure)? onFailure,
    bool Function()? allowed,
    Future<void>? abort}) async {
  final answer = StringBuffer();
  final client = MockClient((req) async {
    requests.add(jsonDecode(utf8.decode(req.bodyBytes)));
    return http.Response(jsonEncode(modelFrame(protocol, frames.removeAt(0))), 200);
  });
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
      webEvidenceRequired: latest,
      replayQueries: replay,
      allowed: allowed,
      abort: abort,
      onQueryFailure: onFailure);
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
      final invocations = <int>[];
      final tools = {
        'search_notes': ReaderTool.structured('search', {}, (args) async {
          final page = args['offset'] as int;
          invocations.add(page);
          if (page == 5 && invocations.length == 2) {
            (args['filters'] as List).clear();
            throw AiFailure('agent_429');
          }
          return {
            'notes': [
              {'excerpt': page == 5 ? 'fresh evidence' : 'old evidence'}
            ]
          };
        }, maxUses: 2),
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
          replay: failed, onFailure: record);
      expect(answer, 'done');
      expect(invocations, [0, 5, 5]);
      expect(failed, hasLength(1));
      expect(receipts.first.single['status'], 'pending');
      expect(receipts.last.single['status'], 'success');
      final summary = requests.single;
      expect(summary['tools'], isNull);
      final history =
          summary['input'] ?? summary['messages'] ?? summary['contents'];
      final String content = protocol == 'gemini'
          ? history.single['parts'].single['text']
          : history.single['content'];
      expect(content, startsWith('question'));
      expect(content, contains('仅作参考'));
      expect(content, contains('fresh evidence'));
      expect(
          content,
          isNot(
              matches(RegExp('old evidence|synthetic-term|create_book_note'))));
    });
    test(
        '$protocol rejects out-of-scope skills before dispatch but recovers from malformed field values',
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
      await expectLater(
          _run(protocol, tools, [frame('terms'), []], requests, receipts),
          throwsA(
              isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
      expect(skills, 0);
      expect(clocks, 0);
      expect(requests, hasLength(1));
      expect(receipts, hasLength(1));
      expect(receipts.single.map((s) => s['status']), ['skipped', 'skipped']);
      expect(receipts.single.map((s) => s['code']), everyElement('tool_scope'));
      expect(jsonEncode([receipts, requests]),
          isNot(matches(RegExp('PRIVATE|terms'))));
      requests.clear();
      receipts.clear();
      final reply =
          await _run(protocol, tools, [frame(42), []], requests, receipts);
      expect(reply, 'done');
      expect(skills, 0);
      expect(clocks, 1);
      expect(requests, hasLength(2));
      expect(jsonEncode(requests.last), contains('tool_input'));
      expect(jsonEncode(requests.last), contains('date-fixture'));
      expect(jsonEncode([receipts, requests]), isNot(contains('PRIVATE')));
      expect(receipts.last.map((s) => s['status']), ['success', 'failed']);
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
        '$protocol rejects a batch above the remaining budget then asks for a tool-free summary',
        () async {
      final requests = <Json>[], receipts = <List<Json>>[];
      int actual = 0;
      final text = await _run(
          protocol,
          {
            'calculator': ReaderTool.structured(
                'calc', {}, (_) async => {'result': ++actual},
                maxUses: 14),
          },
          [
            [for (var i = 0; i < 11; i++) toolCall('n$i', 'calculator')],
            [toolCall('over1', 'calculator'), toolCall('over2', 'calculator')],
            []
          ],
          requests,
          receipts);
      expect(text, 'done');
      expect(actual, 11);
      expect(requests, hasLength(3));
      expect(jsonEncode(requests[1]), contains('remainingToolCalls'));
      expect(requests.last.containsKey('tools'), false);
      expect(jsonEncode(requests.last), isNot(contains('over1')));
      expect(jsonEncode(requests.last), contains('n10'));
      expect(jsonEncode(requests.last), contains('未完成项'));
      expect(receipts.last.skip(11).map((s) => s['code']),
          ['tool_budget', 'tool_budget']);
    });
  }

  test('replay preflights every grant, object and limit before dispatch',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    var called = 0;
    final tools = {
      for (final name in [
        'calculator',
        'search_book',
        'discover_tools',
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
      ([clock, clock], 'tool_denied'),
      (List.filled(13, clock), 'tool_budget'),
      (
        [
          clock,
          (name: 'search_book', args: <String, dynamic>{'bookKey': 'other'})
        ],
        'tool_scope'
      ),
      for (final name in [
        'search_web',
        'discover_tools',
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
      }, maxUses: 2)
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
      expect(input, hasLength(2));
      expect(input.first['content'], 'fixed-memory');
      final question = input.last['content'] as String;
      expect(question, startsWith('fixed-pin\n\ncurrent question'));
      expect('fresh-evidence'.allMatches(question), hasLength(1));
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
      'an unsuccessful replay remains retryable and latest news is never synthesized',
      () async {
    final requests = <Json>[], receipts = <List<Json>>[];
    final failures = <String>[];
    final tools = {
      'search_web': ReaderTool(
          'web', 'query', (_) async => throw AiFailure('search_429')),
    };
    await expectLater(
        _run('responses', tools, [], requests, receipts,
            latest: true,
            replay: [
              (name: 'search_web', args: <String, dynamic>{'query': 'original'})
            ],
            onFailure: (name, args, e) =>
                failures.add('$name/${args["query"]}/${e.code}')),
        throwsA(isA<AiFailure>()
            .having((e) => e.message, 'message', contains('没查到可核实'))));
    expect(failures, ['search_web/original/search_429']);
    expect(requests, isEmpty);
    expect(receipts.last.single['status'], 'failed');
    expect(jsonEncode(receipts), isNot(contains('original')));
  });

  test('a successful independent calculation never implies web evidence',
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
        receipts,
        latest: true);
    expect(text, startsWith('本次没查到可核实的最新消息'));
    expect(text, endsWith('done'));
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
                  'fixture', {}, (_) async => {'result': ++count},
                  maxUses: 3),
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

  test('never dispatch malformed or replayed batches or unadvertised tools',
      () async {
    for (final (second, code) in [
      (toolCall('one', 'calculator'), 'tool_id'),
      (toolCall('two', 'unknown'), 'tool_denied'),
      (
        {...toolCall('two', 'calculator'), 'arguments': 'invalid PRIVATE'},
        'tool_arguments'
      ),
      ({...toolCall('two', 'calculator')}..remove('call_id'), 'tool_id')
    ]) {
      var invoked = false;
      await expectLater(
          _run('responses', {
            'calculator': ReaderTool.structured('calc', {}, (_) async {
              invoked = true;
              return {};
            }, maxUses: 3)
          }, [
            [toolCall('one', 'calculator'), second]
          ], [], []),
          throwsA(isA<AiFailure>().having((e) => e.code, 'code', code)));
      expect(invoked, isFalse);
    }
  });

  test('a skipped dependent read never becomes a failed replay item', () async {
    final failed = <String>[];
    final receipts = <List<Json>>[];
    final tools = {
      'current_book_toc': ReaderTool.structured(
          'toc', {}, (_) async => throw AiFailure('tool_failed')),
      'read_chapter': ReaderTool.structured(
          'read',
          {
            'properties': {
              'href': {'type': 'string'}
            }
          },
          (_) async => fail('dependent read must be skipped')),
    };
    final batch = [
      toolCall('one', 'current_book_toc'),
      {...toolCall('two', 'read_chapter'), 'arguments': '{"href":"guess"}'}
    ];
    await _run('responses', tools, [batch, []], [], receipts,
        onFailure: (name, args, error) => failed.add(name));
    expect(failed, ['current_book_toc']);
    expect(receipts.last.last['status'], 'skipped');
    expect(receipts.last.last['code'], 'tool_dependency');
  });

  test('dependent proposal skipped, no re-execution after edition conflict',
      () async {
    var drafted = false;
    final receipts = <List<Json>>[];
    final tools = {
      'query_tags': ReaderTool.structured(
          'tag', {}, (_) async => throw const FormatException('PRIVATE')),
      'apply_book_tags': ReaderTool.structured('proposal', {}, (_) async {
        drafted = true;
        return {};
      }),
    };
    final batch = [toolCall('a', 'query_tags'), toolCall('b', 'apply_book_tags')];
    await _run('responses', tools, [batch, []], [], receipts);
    expect(receipts.last.last['status'], 'skipped');
    expect(receipts.last.last['code'], 'tool_dependency');
    expect(drafted, isFalse);
    tools['query_tags'] = ReaderTool.structured(
        'tag', {}, (_) async => throw const ConversationConflict());
    await expectLater(_run('responses', tools, [batch], [], []),
        throwsA(isA<ConversationConflict>()));
    expect(drafted, isFalse);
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

  test('latest news cannot be invented after its only search failed', () async {
    final requests = <Json>[];
    await expectLater(
        _run(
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
            [],
            latest: true),
        throwsA(isA<AiFailure>()
            .having((e) => e.message, 'message', contains('没查到可核实'))));
    expect(requests, hasLength(1));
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

  test('Tavily resolves only bare origins and sends once, with no redirects', () async {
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
          Completer<void>().future, count: 1);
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
