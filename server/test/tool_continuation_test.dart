import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

class _Turn {
  _Turn(this.protocol);
  final String protocol;
  final requests = <Json>[];
  final summaries = <Json>[];
  final receipts = <List<Json>>[];
  final handoffs = <(int, int)>[];
  final completed = <(String, String?)>[];
  final answer = StringBuffer();

  // Verify the exact call IDs and payloads delivered to the model as well
  // as the safe receipts displayed to the reader.
  Map<String, Json> get outputs {
    final body = requests.last;
    final List history = body['input'] ?? body['contents'] ?? body['messages'];
    final results = <String, Json>{};
    void add(String id, dynamic value, {bool? isError}) {
      expect(results, isNot(contains(id)), reason: 'duplicate result for $id');
      final Json result = value is String ? jsonDecode(value) : value;
      if (isError != null) {
        expect(isError, const ['skipped', 'failed'].contains(result['status']));
      }
      results[id] = result;
    }

    for (final item in history) {
      switch (protocol) {
        case 'responses':
          if (item['type'] == 'function_call_output') {
            add(item['call_id'], item['output']);
          }
        case 'gemini':
          for (final part in item['parts'] ?? []) {
            final response = part['functionResponse'];
            if (response != null) add(response['id'], response['response']);
          }
        case 'anthropic':
          if (item['content'] is List) {
            for (final part in item['content']) {
              if (part['type'] == 'tool_result') {
                add(part['tool_use_id'], part['content'],
                    isError: part['is_error'] == true);
              }
            }
          }
        default:
          if (item['role'] == 'tool')
            add(item['tool_call_id'], item['content']);
      }
    }
    return results;
  }

  void checkContinuation(int count) {
    expect(requests, hasLength(count));
    final declarations = requests.first['tools'];
    expect(declarations, isNotEmpty);
    for (final request in requests.skip(1)) {
      expect(request['tools'], declarations);
    }
    expect(answer.toString(), 'done');
    expect(jsonEncode([receipts, outputs, answer.toString()]),
        isNot(contains('PRIVATE')));
  }

  Future<void> run(Map<String, ReaderTool> tools, List<Object> frames,
      {int? Function()? threshold,
      int limit = 50000,
      bool images = false,
      bool Function()? allowed,
      void Function(String, Json, AiFailure)? onFailure,
      Future<void>? abort,
      List<({String name, Json args})> replay = const [],
      double? temperature}) async {
    final client = MockClient((req) async {
      final data = utf8.decode(req.bodyBytes);
      final body = jsonDecode(data) as Json;
      if (data.contains(toolCompactionPrompt)) {
        summaries.add(body);
        final evidence = [
          for (final marker in [
            'evidence-1',
            'evidence-2',
            'search_429',
            'book label',
            'author name',
            'public evidence',
          ])
            if (data.contains(marker)) marker,
        ];
        return http.Response(
            jsonEncode(modelFrame(protocol, []))
                .replaceFirst('"done"', jsonEncode(evidence.join(' '))),
            200);
      }
      requests.add(body);
      final frame = frames.removeAt(0);
      if (frame is http.Response) return frame;
      if (frame == 'empty') {
        return http.Response(
            jsonEncode(modelFrame(protocol, [])).replaceFirst('"done"', '""'),
            200);
      }
      final obj = modelFrame(protocol, (frame as List).cast<Json>());
      if (frame.isNotEmpty) {
        final marker = 'signature-${frame.first["call_id"]}';
        switch (protocol) {
          case 'responses':
            (obj['output'] as List).insert(0, <String, dynamic>{
              'type': 'reasoning',
              'encrypted_content': marker
            });
          case 'anthropic':
            (obj['content'] as List).insert(
                0, <String, dynamic>{'type': 'thinking', 'signature': marker});
          case 'gemini':
            obj['candidates']
                .first['content']['parts']
                .first['thoughtSignature'] = marker;
          default:
            obj['choices'].first['message']['reasoning_content'] = marker;
        }
      }
      return http.Response(jsonEncode(obj), 200);
    });
    addTearDown(client.close);
    await streamModel(
      client,
      provider: {
        'protocol': protocol,
        'model': 'test',
        'baseUrl': 'http://localhost',
        'contextLimit': limit,
        'maxTokens': 256,
        if (temperature != null) 'temperature': temperature
      },
      systemPrompt: 'SYSTEM-FIXTURE',
      messages: const [
        {'role': 'user', 'content': 'ORIGINAL-QUESTION'}
      ],
      memoryReferences: const {0: 'MEMORY-FIXTURE'},
      pinnedReferences: const {'PIN-FIXTURE': -1},
      images: images ? [(mime: 'image/png', data: 'IMAGE-FIXTURE')] : [],
      tools: tools,
      onDelta: answer.write,
      onToolSteps: receipts.add,
      onQueryFailure: onFailure,
      onToolFinished: (name, code, ms, status) {
        expect(ms, greaterThanOrEqualTo(0));
        completed.add((name, code));
      },
      chatTurn: true,
      replayQueries: replay,
      abort: abort,
      allowed: allowed,
      toolCompactionPolicy: threshold == null
          ? null
          : () {
              final trigger = threshold();
              if (trigger == null) return null;
              return ToolCompactionPolicy(
                threshold: trigger,
                material: 0,
                question: 'ORIGINAL-QUESTION',
                report: (r) => handoffs.add((r['covered'], r['retained'])),
              );
            },
    );
  }
}

ReaderTool _web() => ReaderTool.structured(
    'web', {}, (_) async => throw AiFailure('search_429'));
ReaderTool _calc() => ReaderTool.structured(
    'calc', {}, (_) async => {'expression': '6*7', 'result': 42});
ReaderTool _notes({int size = 5200}) =>
    ReaderTool.structured('notes', {}, (args) async {
      final page = args['offset'];
      return {
        'notes': [
          {'author': '读者想法', 'index': page, 'excerpt': 'evidence-$page'}
        ],
        'nextOffset': page + 1,
        'raw': 'raw-$page-' + 'z' * size,
      };
    });
Json _page(int page) => {
      ...toolCall('page-$page', 'search_notes'),
      'arguments': jsonEncode({'offset': page})
    };
List<Object> _pages(int n) => [
      for (int i = 1; i <= n; i++) [_page(i)],
      []
    ];
Matcher _code(String code) =>
    throwsA(isA<AiFailure>().having((e) => e.code, 'code', code));

void main() {
  for (final protocol in ['responses', 'openai', 'gemini', 'anthropic']) {
    test(
        '$protocol web searches can be retried with identical and revised queries after failure',
        () async {
      final turn = _Turn(protocol);
      final seen = <String>[];
      Json search(String id, String query) => {
            ...toolCall(id, 'search_web'),
            'arguments': jsonEncode({'query': query})
          };
      await turn.run({
        'search_web': ReaderTool('web', 'query', (query) async {
          seen.add(query);
          if (seen.length < 3) throw AiFailure('search_429');
          return {
            'results': [
              {'url': 'https://example.org/a', 'title': 'fresh evidence'}
            ]
          };
        }),
        'calculator': _calc(),
        'create_book_note':
            ReaderTool.structured('never', {}, (_) async => fail('draft')),
      }, [
        [search('web-1', 'first')],
        [search('web-2', 'first'), toolCall('calc-1', 'calculator')],
        [search('web-3', 'widened')],
        [],
      ]);
      turn.checkContinuation(4);
      expect(seen, ['first', 'first', 'widened']);
      final declared = jsonEncode(turn.requests.first['tools']);
      for (final name in ['calculator', 'search_web', 'create_book_note']) {
        expect(declared, contains(name));
      }
      expect(declared, isNot(contains('discover_tools')));
      expect(
          turn.completed,
          unorderedEquals([
            ('search_web', 'search_429'),
            ('search_web', 'search_429'),
            ('calculator', null),
            ('search_web', null),
          ]));
      expect(turn.receipts.last.map((r) => r['status']),
          ['failed', 'failed', 'success', 'success']);
      final results = turn.outputs;
      expect(results.keys, ['web-1', 'web-2', 'calc-1', 'web-3']);
      for (final id in ['web-1', 'web-2']) {
        expect(results[id], containsPair('code', 'search_429'));
      }
      expect(results['calc-1'], containsPair('result', 42));
      expect(jsonEncode(results['web-3']), contains('fresh evidence'));
    });

    test(
        '$protocol a failed search changes neither proposal grants nor the model answer',
        () async {
      for (final granted in [false, true]) {
        final turn = _Turn(protocol);
        var drafts = 0;
        await turn.run({
          'search_web': _web(),
          if (granted)
            'create_book_note':
                ReaderTool.structured('draft', {}, (args) async {
              drafts++;
              return {'requiresConfirmation': true};
            }),
        }, [
          [toolCall('web', 'search_web')],
          [
            {
              ...toolCall('edit', 'create_book_note'),
              'arguments': '{"text":"PRIVATE"}'
            },
          ],
          [],
        ]);
        turn.checkContinuation(3);
        expect(drafts, granted ? 1 : 0);
        expect(turn.completed, [
          ('search_web', 'search_429'),
          if (granted) ('create_book_note', null)
        ]);
        expect(
            jsonEncode(turn.requests.first['tools'])
                .contains('create_book_note'),
            granted);
        expect(turn.receipts.last.map((r) => r['status']),
            ['failed', granted ? 'success' : 'skipped']);
        expect(turn.outputs['web'], containsPair('code', 'search_429'));
        if (granted) {
          expect(
              turn.outputs['edit'], containsPair('requiresConfirmation', true));
          expect(turn.receipts.last.last['requiresConfirmation'], isTrue);
        } else {
          expect(turn.outputs['edit'], containsPair('status', 'skipped'));
          expect(turn.outputs['edit'], containsPair('code', 'tool_denied'));
        }
      }
    });

    test(
        '$protocol paired bad calls only fail their own item and allow repeated corrections',
        () async {
      final turn = _Turn(protocol);
      var drafts = 0;
      await turn.run({
        'calculator': _calc(),
        'current_time': ReaderTool.structured(
            'clock', {}, (_) async => {'utcIso': 'clock-fixture'}),
        'create_book_note': ReaderTool.structured('draft', {}, (_) async {
          drafts++;
          return {'requiresConfirmation': true};
        }),
      }, [
        [
          toolCall('edit', 'create_book_note'),
          toolCall('refused', 'wrong_name'),
          {...toolCall('bad', 'calculator'), 'arguments': '["PRIVATE"]'},
          toolCall('ok', 'calculator'),
        ],
        [toolCall('refused-again', 'another_wrong_name')],
        [toolCall('corrected', 'current_time')],
        [],
      ]);
      turn.checkContinuation(4);
      expect(drafts, 1);
      expect(
          turn.completed,
          unorderedEquals([
            ('create_book_note', null),
            ('calculator', null),
            ('current_time', null)
          ]));
      expect(turn.receipts.last.map((r) => r['status']),
          ['success', 'skipped', 'skipped', 'success', 'skipped', 'success']);
      expect(turn.receipts.last.map((r) => r['code']),
          [null, 'tool_denied', 'tool_input', null, 'tool_denied', null]);
      final results = turn.outputs;
      expect(results.keys,
          ['edit', 'refused', 'bad', 'ok', 'refused-again', 'corrected']);
      for (final id in ['refused', 'refused-again']) {
        expect(results[id], containsPair('status', 'skipped'));
        expect(results[id], containsPair('code', 'tool_denied'));
      }
      expect(results['bad'], containsPair('code', 'tool_input'));
      expect(results['ok'], containsPair('result', 42));
      expect(results['edit'], containsPair('requiresConfirmation', true));
      expect(results['corrected'], containsPair('utcIso', 'clock-fixture'));
    });

    test('$protocol the same tool remains available within and across batches',
        () async {
      final turn = _Turn(protocol);
      var clocks = 0;
      await turn.run({
        'current_time': ReaderTool.structured(
            'clock', {}, (_) async => {'utcIso': 'clock-${++clocks}'}),
        'calculator': _calc(),
      }, [
        [toolCall('first', 'current_time'), toolCall('second', 'current_time')],
        [toolCall('extra', 'current_time'), toolCall('ok', 'calculator')],
        [],
      ]);
      turn.checkContinuation(3);
      expect(clocks, 3);
      expect(
          turn.completed,
          unorderedEquals([
            ('current_time', null),
            ('current_time', null),
            ('current_time', null),
            ('calculator', null)
          ]));
      final results = turn.outputs;
      expect(results.keys, ['first', 'second', 'extra', 'ok']);
      expect(results['first'], containsPair('utcIso', 'clock-1'));
      expect(results['second'], containsPair('utcIso', 'clock-2'));
      expect(results['extra'], containsPair('utcIso', 'clock-3'));
      expect(results['ok'], containsPair('result', 42));
    });

    test(
        '$protocol long parallel batches preserve every pair without a per-call budget',
        () async {
      final turn = _Turn(protocol);
      final invoked = <int>[];
      Json call(int i) => {
            ...toolCall('n$i', 'calculator'),
            'arguments': jsonEncode({'number': i})
          };
      await turn.run(
        {
          'calculator': ReaderTool.structured('calc', {}, (args) async {
            final number = args['number'] as int;
            invoked.add(number);
            return {'expression': '$number', 'result': number};
          }),
        },
        [
          [for (var i = 0; i < 121; i++) call(i)],
          [call(121), call(122)],
          []
        ],
      );
      turn.checkContinuation(3);
      final numbers = List.generate(123, (i) => i);
      expect(invoked, unorderedEquals(numbers));
      expect(
          turn.receipts.last.map((s) => s['status']), everyElement('success'));
      expect(turn.receipts.last.map((s) => s['result']), numbers);
      final results = turn.outputs;
      expect(results.keys, [for (final i in numbers) 'n$i']);
      expect(results.values.map((r) => r['result']), numbers);
      expect(
          jsonEncode(results),
          isNot(
              matches(RegExp('remainingToolCalls|budgetNotice|tool_budget'))));
    });

    test('$protocol an out-of-scope book does not suppress valid sibling calls',
        () async {
      final turn = _Turn(protocol);
      final reads = <String>[];
      final reader = ReaderTool.structured('reader', {
        'properties': {
          'bookKey': {
            'enum': ['granted']
          }
        }
      }, (args) async {
        reads.add(args['bookKey']);
        return {
          'passages': [
            {'excerpt': 'allowed-evidence'}
          ]
        };
      });
      await turn.run({
        'search_book': reader,
        'calculator': _calc()
      }, [
        [
          toolCall('calc', 'calculator'),
          {
            ...toolCall('book', 'search_book'),
            'arguments': '{"bookKey":"PRIVATE"}'
          },
          {
            ...toolCall('permitted', 'search_book'),
            'arguments': '{"bookKey":"granted"}'
          },
        ],
        [],
      ]);
      turn.checkContinuation(2);
      expect(reads, ['granted']);
      expect(turn.completed,
          unorderedEquals([('calculator', null), ('search_book', null)]));
      expect(turn.receipts.last.map((r) => r['status']),
          ['success', 'skipped', 'success']);
      expect(turn.receipts.last[1]['code'], 'tool_scope');
      final results = turn.outputs;
      expect(results.keys, ['calc', 'book', 'permitted']);
      expect(results['calc'], containsPair('result', 42));
      expect(results['book'], containsPair('status', 'skipped'));
      expect(results['book'], containsPair('code', 'tool_scope'));
      expect(results['book']!['message'], isNot(contains('本批均未执行')));
      expect(results['book'], isNot(contains('result')));
      expect(jsonEncode(results['permitted']), contains('allowed-evidence'));
    });

    test(
        '$protocol incomplete envelopes, empty IDs and duplicate IDs stay fatal',
        () async {
      final Json incomplete = jsonDecode(jsonEncode(modelFrame(protocol,
          [toolCall('ok', 'calculator'), toolCall('bad', 'unknown')])));
      switch (protocol) {
        case 'responses':
          incomplete['status'] = 'incomplete';
        case 'openai':
          incomplete['choices'].first['finish_reason'] = 'length';
        case 'gemini':
          incomplete['candidates'].first['finishReason'] = 'MAX_TOKENS';
        case 'anthropic':
          incomplete['stop_reason'] = 'max_tokens';
      }
      http.Response unfinishedCall(Json fields) {
        final Json envelope = jsonDecode(jsonEncode(modelFrame(protocol,
            [toolCall('one', 'calculator'), toolCall('two', 'calculator')])));
        final Json last = protocol == 'responses'
            ? envelope['output'].last
            : envelope['candidates']
                .first['content']['parts']
                .last['functionCall'];
        last.addAll(fields);
        return http.Response(jsonEncode(envelope), 200);
      }

      final unfinished = throwsA(isA<FormatException>()
          .having((e) => e.message, 'message', 'Incomplete model reply'));
      for (final (frame, matcher) in <(Object, Matcher)>[
        (
          http.Response(jsonEncode(incomplete), 200),
          protocol == 'responses' ? unfinished : _code('model_length')
        ),
        if (protocol == 'responses')
          (unfinishedCall({'status': 'in_progress'}), unfinished),
        if (protocol == 'gemini') ...[
          (unfinishedCall({'willContinue': true}), unfinished),
          (unfinishedCall({'partialArgs': []}), unfinished),
        ],
        (
          [toolCall('one', 'calculator'), toolCall('one', 'unknown')],
          _code('tool_id')
        ),
        (
          [toolCall('one', 'calculator'), toolCall('', 'unknown')],
          _code('tool_id')
        ),
      ]) {
        final turn = _Turn(protocol);
        var invoked = false;
        await expectLater(
            turn.run({
              'calculator': ReaderTool.structured('calc', {}, (_) async {
                invoked = true;
                return {'result': 'PRIVATE'};
              }),
            }, [
              frame
            ]),
            matcher);
        expect(invoked, isFalse);
        expect(turn.requests, hasLength(1));
        expect(turn.completed, isEmpty);
        expect(turn.receipts, isEmpty);
        expect(turn.answer.toString(), isEmpty);
      }
    });

    test('$protocol manual replay cannot use the ordinary chat recovery path',
        () async {
      final turn = _Turn(protocol);
      final query =
          (name: 'calculator', args: <String, dynamic>{'expression': '6*7'});
      await expectLater(
          turn.run({
            'calculator': _calc()
          }, [
            [toolCall('again', 'calculator')]
          ], replay: [
            query
          ]),
          _code('tool_denied'));
      expect(turn.requests.single['tools'], isNull);
      expect(turn.completed, [('calculator', null)]);
      expect(turn.answer.toString(), isEmpty);
    });

    test(
        '$protocol failed manual search reports the original error without asking the model to guess',
        () async {
      final turn = _Turn(protocol);
      final seen = <String>[];
      await expectLater(
          turn.run({
            'search_web': ReaderTool('search', 'query', (query) async {
              seen.add(query);
              throw AiFailure('search_429');
            }),
          }, [], replay: [
            (name: 'search_web', args: <String, dynamic>{'query': 'PRIVATE'}),
          ]),
          _code('search_429'));
      expect(seen, ['PRIVATE']);
      expect(turn.completed, [('search_web', 'search_429')]);
      expect(turn.requests, isEmpty);
      expect(turn.answer.toString(), isEmpty);
      expect(jsonEncode(turn.receipts), isNot(contains('PRIVATE')));
    });

    test(
        '$protocol stop or revocation before recovery cannot publish or summarize evidence',
        () async {
      for (final cancelling in [true, false]) {
        final turn = _Turn(protocol);
        final stop = Completer<void>();
        var granted = true;
        await expectLater(
            turn.run({
              'calculator': ReaderTool.structured('calc', {}, (_) async {
                if (cancelling) {
                  stop.complete();
                  await stop.future;
                } else {
                  granted = false;
                }
                return {'expression': '6*7', 'result': 42};
              }),
            }, [
              [toolCall('ok', 'calculator'), toolCall('denied', 'search_web')],
            ], allowed: () => granted, abort: stop.future),
            throwsA(isA<ServicesChanged>()));
        expect(turn.requests, hasLength(1));
        expect(cancelling ? stop.isCompleted : !granted, isTrue);
        expect(turn.answer.toString(), isEmpty);
        expect(turn.completed, isEmpty);
        expect(jsonEncode(turn.receipts), isNot(contains('42')));
      }
    });

    test(
        '$protocol a first empty chat response does not trigger a retry or fake text',
        () async {
      final turn = _Turn(protocol);
      await expectLater(
          turn.run({'calculator': _calc()}, ['empty']), _code('model_empty'));
      expect(turn.requests, hasLength(1));
      expect(turn.completed, isEmpty);
      expect(turn.receipts, isEmpty);
      expect(turn.answer.toString(), isEmpty);
    });

    test(
        '$protocol empty continuation asks once for text, never repeating a completed operation',
        () async {
      final turn = _Turn(protocol);
      await turn.run({
        'calculator': _calc(),
        'search_web': _web()
      }, [
        [toolCall('a', 'calculator'), toolCall('b', 'search_web')],
        'empty',
        [],
      ]);
      expect(turn.requests, hasLength(3));
      expect(turn.requests.last['tools'], isNull);
      expect(jsonEncode(turn.requests.last), contains('search_429'));
      expect(jsonEncode(turn.requests.last), contains('42'));
      expect(
          turn.completed,
          unorderedEquals(
              [('calculator', null), ('search_web', 'search_429')]));
      expect(turn.answer.toString(), 'done');
    });

    test(
        '$protocol handoff keeps complete steps, feedback, images and the protected question',
        () async {
      final turn = _Turn(protocol);
      final frames = _pages(4);
      (frames.first as List).add(toolCall('web-old', 'search_web'));
      await turn.run({'search_notes': _notes(), 'search_web': _web()}, frames,
          threshold: () => 3600, images: true);
      expect(turn.requests, hasLength(5));
      expect(turn.handoffs, [(1, 2), (2, 2)]);
      expect(turn.summaries, hasLength(2));
      expect(jsonEncode(turn.summaries), isNot(contains('IMAGE-FIXTURE')));
      expect(turn.completed, hasLength(5));
      expect(turn.receipts.last, hasLength(5));
      expect(turn.receipts.last[1]['code'], 'search_429');
      for (final (i, request) in turn.requests.indexed) {
        final data = jsonEncode(request);
        for (final marker in [
          'ORIGINAL-QUESTION',
          'SYSTEM-FIXTURE',
          'IMAGE-FIXTURE',
          'MEMORY-FIXTURE',
          'PIN-FIXTURE'
        ]) {
          expect(marker.allMatches(data), hasLength(1), reason: marker);
        }
        if (i < 3) {
          expect(data, isNot(contains('结果摘要')));
          if (i > 0) expect(data, contains('raw-1-'));
        } else {
          expect('结果摘要'.allMatches(data), hasLength(1));
          expect(data, contains('evidence-1'));
          expect(data, contains('search_429'));
          expect(data, isNot(contains('web-old')));
          for (int page = 1; page <= i; page++) {
            final retained = page > i - 2;
            expect(data.contains('raw-$page-'), retained);
            expect(data.contains('signature-page-$page'), retained);
            // One call, one matching result plus the signature marker.
            expect('page-$page'.allMatches(data), hasLength(retained ? 3 : 0));
          }
        }
      }
      expect(turn.answer.toString(), 'done');
    });
  }

  test(
      'bad JSON with a usable identity can be corrected after multiple attempts',
      () async {
    // Gemini and Anthropic carry typed JSON. A syntactically invalid
    // argument string can only reach us through the OpenAI protocols.
    for (final protocol in ['responses', 'openai']) {
      final turn = _Turn(protocol);
      var invoked = 0;
      await turn.run({
        'calculator': ReaderTool.structured('calc', {}, (_) async {
          invoked++;
          return {'result': 42};
        })
      }, [
        [
          toolCall('one', 'calculator'),
          {...toolCall('bad', 'calculator'), 'arguments': 'invalid PRIVATE'}
        ],
        [
          {...toolCall('bad-again', 'calculator'), 'arguments': '{"value":'}
        ],
        [toolCall('corrected', 'calculator')],
        [],
      ],
          onFailure: (_, __, ___) =>
              fail('invalid arguments cannot be replayed'));
      turn.checkContinuation(4);
      expect(invoked, 2);
      expect(turn.receipts.last.map((s) => s['status']),
          ['success', 'skipped', 'skipped', 'success']);
      final results = turn.outputs;
      expect(results.keys, ['one', 'bad', 'bad-again', 'corrected']);
      expect(results.values.map((r) => r['code']),
          [null, 'tool_input', 'tool_input', null]);
      expect(results['corrected'], containsPair('result', 42));
    }
  });

  test(
      'an invalid tool result stays local and a public input hint allows a correction',
      () async {
    const hint = '请从目录选择书中的章节。';
    final turn = _Turn('responses');
    await turn.run({
      'search_notes': ReaderTool.structured('notes', {},
          (_) async => {'unencodable': double.nan, 'raw': 'PRIVATE'}),
      'calculator': _calc(),
      'read_chapter': ReaderTool.structured('chapter', {
        'properties': {
          'href': {'type': 'string'}
        }
      }, (args) async {
        if (args['href'] != 'accepted.xhtml') throw const ToolInputError(hint);
        return {'content': 'correct chapter'};
      })
    }, [
      [
        toolCall('invalid-result', 'search_notes'),
        toolCall('calc', 'calculator'),
        {
          ...toolCall('wrong', 'read_chapter'),
          'arguments': '{"href":"wrong.xhtml"}'
        }
      ],
      [
        {
          ...toolCall('fixed', 'read_chapter'),
          'arguments': '{"href":"accepted.xhtml"}'
        }
      ],
      []
    ]);
    turn.checkContinuation(3);
    final results = turn.outputs;
    expect(results.keys, ['invalid-result', 'calc', 'wrong', 'fixed']);
    expect(results['invalid-result'], containsPair('code', 'tool_failed'));
    expect(results['calc'], containsPair('result', 42));
    expect(results['wrong'], containsPair('code', 'tool_input'));
    expect(results['wrong'], containsPair('instruction', hint));
    expect(results['fixed'], containsPair('content', 'correct chapter'));
    expect(turn.receipts.last.map((r) => r['status']),
        ['failed', 'success', 'failed', 'success']);
    expect(jsonEncode(turn.receipts), isNot(contains(hint)));
  });

  test('an empty search is a successful result and preserves the model answer',
      () async {
    final turn = _Turn('responses');
    await turn.run({
      'search_web':
          ReaderTool.structured('web', {}, (_) async => {'results': []}),
      'calculator': _calc()
    }, [
      [toolCall('none', 'search_web')],
      [],
    ]);
    turn.checkContinuation(2);
    expect(turn.outputs['none'], containsPair('results', isEmpty));
    expect(turn.completed, [('search_web', null)]);
    expect(turn.receipts.last.single['returned'], 0);
    expect(turn.receipts.last.single['status'], 'success');
    expect(turn.requests, hasLength(2));
  });

  test(
      'failed reads may repeat with equivalent or changed arguments and independent evidence',
      () async {
    final turn = _Turn('responses');
    var attempts = 0;
    Json read(String id, String fields) =>
        {...toolCall(id, 'search_notes'), 'arguments': fields};
    await turn.run({
      'search_notes': ReaderTool.structured('notes', {}, (args) async {
        attempts++;
        if (args['offset'] == 0) throw StateError('PRIVATE');
        return {'notes': [], 'message': 'page-two'};
      }),
      'calculator': _calc()
    }, [
      [
        read('a', '{"offset":0,"limit":5}'),
        read('b', '{"limit":5,"offset":0}')
      ],
      [
        read('c', '{"limit":5,"offset":0}'),
        read('d', '{"offset":5,"limit":5}'),
        toolCall('e', 'calculator')
      ],
      []
    ]);
    turn.checkContinuation(3);
    expect(attempts, 4);
    expect(
        turn.completed,
        unorderedEquals([
          for (var i = 0; i < 3; i++) ('search_notes', 'tool_failed'),
          ('search_notes', null),
          ('calculator', null)
        ]));
    expect(turn.receipts.last.map((r) => r['status']),
        ['failed', 'failed', 'failed', 'success', 'success']);
    final results = turn.outputs;
    expect(results.keys, ['a', 'b', 'c', 'd', 'e']);
    for (final id in ['a', 'b', 'c']) {
      expect(results[id], containsPair('code', 'tool_failed'));
    }
    expect(results['d'], containsPair('message', 'page-two'));
    expect(results['e'], containsPair('result', 42));
    final last = jsonEncode(turn.requests.last);
    expect(last, isNot(contains('PRIVATE')));
    expect(last, contains('page-two'));
  });

  test(
      'an invalid optional policy keeps the prior handoff and every uncompressed pair',
      () async {
    final turn = _Turn('responses');
    await turn.run({'search_notes': _notes()}, _pages(4), threshold: () {
      if (turn.handoffs.isNotEmpty) throw const FormatException('bad policy');
      return 1500;
    });
    expect(turn.handoffs, [(1, 2)]);
    final last = jsonEncode(turn.requests.last);
    expect(last, contains('evidence-1'));
    expect(last, isNot(contains('raw-1-')));
    for (int i = 2; i <= 4; i++) {
      expect('page-$i'.allMatches(last), hasLength(3));
    }
    expect(turn.completed, hasLength(4));
  });

  test(
      'an empty SSE finish after tools gets one summary, a partial stream is never replayed',
      () async {
    const headers = {'content-type': 'text/event-stream'};
    final turn = _Turn('responses');
    await turn.run({
      'calculator': _calc()
    }, [
      [toolCall('clock', 'calculator')],
      http.Response(
          'data: {"type":"response.completed","response":{"status":"completed","output":[]}}\n\n',
          200,
          headers: headers),
      []
    ]);
    expect(turn.answer.toString(), 'done');
    expect(turn.completed, hasLength(1));
    expect(turn.requests, hasLength(3));
    expect(turn.requests.last['tools'], isNull);
    final partial = _Turn('responses');
    await expectLater(
        partial.run({
          'calculator': _calc()
        }, [
          [toolCall('calc', 'calculator')],
          http.Response(
              'data: {"type":"response.output_text.delta","delta":"visible prefix"}\n\n',
              200,
              headers: headers)
        ]),
        throwsFormatException);
    expect(partial.answer.toString(), 'visible prefix');
    expect(partial.completed, hasLength(1));
    expect(partial.requests, hasLength(2));
  });

  test(
      'handoff retains safe source evidence and labels without raw IDs or secrets',
      () async {
    final turn = _Turn('responses');
    await turn.run({
      'search_web': ReaderTool.structured(
          'web',
          {},
          (_) async => {
                'results': [
                  {
                    'title': 'public title',
                    'url': 'https://example.org/a',
                    'snippet': 'public evidence'
                  },
                  {
                    'title': 'other title',
                    'url': 'https://example.org/b',
                    'snippet': 'Bearer PRIVATE-token'
                  }
                ]
              }),
      'bookshelf_lookup': ReaderTool.structured(
          'shelf',
          {},
          (_) async => {
                'results': [
                  {
                    'title': 'book label',
                    'author': 'author name',
                    'bookKey': 'PRIVATE-key',
                    'description': 'z' * 6700
                  },
                  {'title': 'sk-PRIVATE-hidden'},
                ]
              }),
      'search_notes': _notes(),
    }, [
      [toolCall('shelf', 'bookshelf_lookup'), toolCall('web', 'search_web')],
      [_page(1)],
      [_page(2)],
      []
    ], threshold: () => 1200);
    final data = jsonEncode(turn.requests.last);
    expect(turn.handoffs, [(1, 2)]);
    expect(data, contains('public evidence'));
    expect(data, contains('book label'));
    expect(data, contains('author name'));
    expect(data, isNot(contains('PRIVATE')));
    expect(jsonEncode(turn.summaries), isNot(contains('PRIVATE')));
    expect(jsonEncode(turn.receipts), isNot(contains('public evidence')));
  });

  test(
      'a revised read after failure still runs alongside an independent sibling',
      () async {
    final turn = _Turn('responses');
    await turn.run({
      'current_time': ReaderTool.structured(
          'clock', {}, (_) async => throw StateError('PRIVATE')),
      'calculator': _calc()
    }, [
      [toolCall('a', 'current_time')],
      [
        {
          ...toolCall('b', 'current_time'),
          'arguments': '{"includeTimezone":true}'
        },
        toolCall('c', 'calculator')
      ],
      []
    ]);
    turn.checkContinuation(3);
    expect(
        turn.completed,
        unorderedEquals([
          ('current_time', 'tool_failed'),
          ('current_time', 'tool_failed'),
          ('calculator', null)
        ]));
    expect(turn.receipts.last.map((r) => r['code']),
        ['tool_failed', 'tool_failed', null]);
    expect(turn.outputs['b'], containsPair('code', 'tool_failed'));
    expect(turn.outputs['c'], containsPair('result', 42));
  });

  test(
      'a hard budget can keep just one complete step, a paused session cannot compact',
      () async {
    final turn = _Turn('responses');
    await turn.run({'search_notes': _notes()}, _pages(3),
        threshold: () => 2600, limit: 3000);
    expect(turn.handoffs, [(1, 1), (2, 1)]);
    final data = jsonEncode(turn.requests.last);
    expect(data, contains('raw-3-'));
    expect(data, contains('signature-page-3'));
    expect(data, isNot(contains('raw-2-')));
    expect(data, contains('evidence-2'));
    expect(data, contains('evidence-1'));
    final paused = _Turn('responses');
    await expectLater(
        paused.run({'search_notes': _notes()}, _pages(3),
            threshold: () => null, limit: 3000),
        throwsA(isA<ModelInputTooLarge>()));
    expect(paused.handoffs, isEmpty);
    expect(paused.completed, hasLength(2));
    expect(paused.requests, hasLength(2));
  });

  test('below threshold and a disabled policy give byte-equivalent requests',
      () async {
    final disabled = _Turn('responses'), enabled = _Turn('responses');
    await disabled.run({'search_notes': _notes()}, _pages(4));
    await enabled
        .run({'search_notes': _notes()}, _pages(4), threshold: () => 40000);
    expect(enabled.handoffs, isEmpty);
    expect(
        jsonEncode(enabled.requests) == jsonEncode(disabled.requests), isTrue);
  });

  test(
      'two empty answers keep the actual receipts and never synthesize reply text',
      () async {
    final turn = _Turn('openai');
    await expectLater(
        turn.run({
          'calculator': _calc(),
          'search_web': _web()
        }, [
          [toolCall('a', 'calculator'), toolCall('b', 'search_web')],
          'empty',
          'empty'
        ]),
        _code('model_empty'));
    expect(turn.completed, hasLength(2));
    expect(turn.requests, hasLength(3));
    expect(turn.requests[1]['tools'], turn.requests.first['tools']);
    expect(turn.requests.last['tools'], isNull);
    expect(turn.receipts.last.map((r) => r['status']), ['success', 'failed']);
    expect(turn.receipts.last.first['result'], 42);
    expect(turn.receipts.last.last['code'], 'search_429');
    expect(turn.answer.toString(), isEmpty);
  });

  test(
      'a real provider failure or revocation is never retried as an empty answer',
      () async {
    final turn = _Turn('responses');
    await expectLater(
        turn.run({
          'search_web': _web()
        }, [
          [toolCall('search', 'search_web')],
          http.Response('PRIVATE', 503),
        ]),
        _code('model_5xx'));
    expect(turn.requests, hasLength(2));
    expect(turn.answer.toString(), isEmpty);
    final revoked = _Turn('responses');
    await expectLater(
        revoked.run({'search_notes': _notes()}, _pages(4),
            threshold: () => 1200, allowed: () => revoked.handoffs.isEmpty),
        throwsA(isA<ServicesChanged>()));
    expect(revoked.requests, hasLength(3));
    expect(revoked.completed, hasLength(3));
    expect(revoked.answer.toString(), isEmpty);
  });

  test(
      'temperature defaults to 0.8 while explicit zero survives web and native generation',
      () async {
    for (final value in [null, 0.0]) {
      final turn = _Turn('openai');
      await turn.run({}, [[]], temperature: value);
      expect(turn.requests.single['temperature'], value ?? 0.8);
      final payload = <String, dynamic>{'model': 'test'};
      nativeGeneration(
          payload,
          {
            'protocol': 'openai',
            'model': 'test',
            if (value != null) 'temperature': value
          },
          null);
      expect(payload['temperature'], value ?? 0.8);
    }
  });
}
