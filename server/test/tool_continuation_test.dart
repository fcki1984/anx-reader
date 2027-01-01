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

  void checkSummary(int count) {
    expect(requests, hasLength(count));
    expect(requests.last['tools'], isNull);
    expect(answer.toString().trim(), isNotEmpty);
    expect(jsonEncode([receipts, outputs, answer.toString()]),
        isNot(contains('PRIVATE')));
  }

  Future<void> run(Map<String, ReaderTool> tools, List<Object> frames,
      {int? Function()? threshold,
      bool latest = false,
      int limit = 50000,
      bool images = false,
      bool Function()? allowed,
      Future<void>? abort,
      List<({String name, Json args})> replay = const [],
      double? temperature}) async {
    final client = MockClient((req) async {
      requests.add(jsonDecode(utf8.decode(req.bodyBytes)));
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
      onToolFinished: (name, code, ms) {
        expect(ms, greaterThanOrEqualTo(0));
        completed.add((name, code));
      },
      chatTurn: true,
      webEvidenceRequired: latest,
      replayQueries: replay,
      abort: abort,
      allowed: allowed,
      toolCompactionThreshold: threshold,
      onToolCompaction: (count, left) => handoffs.add((count, left)),
    );
  }
}

ReaderTool _web() => ReaderTool.structured(
    'web', {}, (_) async => throw AiFailure('search_429'));
ReaderTool _calc() => ReaderTool.structured(
    'calc', {}, (_) async => {'expression': '6*7', 'result': 42},
    maxUses: 3);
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
    }, maxUses: 9);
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
        '$protocol failed latest search gets one independent read, never another search or a draft',
        () async {
      final turn = _Turn(protocol);
      await turn.run({
        'search_web': _web(),
        'calculator': _calc(),
        'create_book_note':
            ReaderTool.structured('never', {}, (_) async => fail('draft')),
      }, [
        [toolCall('web-1', 'search_web')],
        [
          {
            ...toolCall('web-2', 'search_web'),
            'arguments': '{"query":"widened"}'
          },
          toolCall('calc-1', 'calculator')
        ],
        [],
      ], latest: true);
      expect(turn.requests, hasLength(3));
      final declared = jsonEncode(turn.requests[1]['tools']);
      expect(declared, contains('calculator'));
      expect(declared, isNot(matches(RegExp('search_web|create_book_note'))));
      expect(turn.requests.last['tools'], isNull);
      expect(
          turn.completed, [('search_web', 'search_429'), ('calculator', null)]);
      expect(turn.receipts.last.map((r) => r['status']),
          ['failed', 'skipped', 'success']);
      expect(turn.receipts.last[1]['code'], 'tool_repeated');
      final last = jsonEncode(turn.requests.last);
      expect(last, contains('tool_repeated'));
      expect(last, contains('42'));
      expect(turn.answer.toString(), startsWith('本次没查到可核实'));
      expect(turn.answer.toString(), endsWith('done'));
    });

    test(
        '$protocol a failed latest search never grants a write or publishes unverified news',
        () async {
      // Only a remaining independent read justifies another model request.
      // An attempted write in that round gets one tool-free summary.
      for (final rounds in [1, 2, 3]) {
        final turn = _Turn(protocol);
        var writes = 0;
        await turn.run({
          'search_web': _web(),
          if (rounds > 1) 'calculator': _calc(),
          if (rounds == 3)
            'create_book_note': ReaderTool.structured('draft', {}, (_) async {
              writes++;
              return {'result': 'PRIVATE'};
            }),
        }, [
          [toolCall('web', 'search_web')],
          if (rounds == 3)
            [
              {
                ...toolCall('edit', 'create_book_note'),
                'arguments': '{"text":"PRIVATE"}'
              },
            ],
          if (rounds > 1) [],
        ], latest: true);
        expect(turn.requests, hasLength(rounds));
        expect(writes, 0);
        expect(turn.completed, [('search_web', 'search_429')]);
        expect(turn.receipts.last.map((r) => r['code']),
            ['search_429', if (rounds == 3) 'tool_denied']);
        expect(turn.answer.toString(), contains('没查到可核实'));
        expect(turn.answer.toString(), contains('限流'));
        expect(turn.answer.toString(), isNot(matches(RegExp('done|PRIVATE'))));
        if (rounds == 3) {
          turn.checkSummary(3);
          expect(jsonEncode(turn.requests[1]['tools']),
              isNot(contains('create_book_note')));
          expect(turn.outputs['edit'], containsPair('status', 'skipped'));
          expect(turn.outputs['edit'], containsPair('code', 'tool_denied'));
        }
      }
    });

    for (final reason in ['tool_denied', 'tool_limit']) {
      test(
          '$protocol $reason preserves independent evidence and ends tool calls even if requested again',
          () async {
        final limited = reason == 'tool_limit';
        final turn = _Turn(protocol);
        var writes = 0;
        await turn.run({
          'calculator': _calc(),
          'current_time': ReaderTool.structured(
              'clock', {}, (_) async => {'utcIso': 'clock-fixture'}),
          'create_book_note': ReaderTool.structured('draft', {}, (_) async {
            writes++;
            return {'result': 'PRIVATE'};
          }),
        }, [
          [
            if (limited)
              toolCall('first', 'current_time')
            else
              {
                ...toolCall('edit', 'create_book_note'),
                'arguments': '{"text":"PRIVATE"}'
              },
            toolCall('refused', limited ? 'current_time' : 'search_web'),
            toolCall('ok', 'calculator'),
          ],
          [toolCall('again', 'calculator')],
        ]);
        turn.checkSummary(2);
        expect(writes, 0);
        expect(turn.completed,
            [if (limited) ('current_time', null), ('calculator', null)]);
        expect(turn.receipts.last.map((r) => r['status']),
            [limited ? 'success' : 'skipped', 'skipped', 'success', 'skipped']);
        expect(turn.receipts.last[1]['code'], reason);
        expect(turn.receipts.last.last['code'], 'tool_summary');
        final results = turn.outputs;
        expect(results.keys, [limited ? 'first' : 'edit', 'refused', 'ok']);
        expect(results['refused'], containsPair('status', 'skipped'));
        expect(results['refused'], containsPair('code', reason));
        expect(results['ok'], containsPair('result', 42));
        expect(turn.answer.toString(), contains('42'));
        expect(turn.answer.toString(), isNot(contains('again')));
      });
    }

    test('$protocol an exhausted tool stays unavailable in a later batch',
        () async {
      final turn = _Turn(protocol);
      await turn.run({
        'current_time': ReaderTool.structured(
            'clock', {}, (_) async => {'utcIso': 'clock-fixture'}),
        'calculator': _calc(),
      }, [
        [toolCall('first', 'current_time')],
        [toolCall('extra', 'current_time'), toolCall('ok', 'calculator')],
        [],
      ]);
      turn.checkSummary(3);
      expect(turn.completed, [('current_time', null), ('calculator', null)]);
      expect(jsonEncode(turn.requests[1]['tools']),
          isNot(contains('current_time')));
      final results = turn.outputs;
      expect(results['first'], containsPair('utcIso', 'clock-fixture'));
      expect(results['extra'], containsPair('code', 'tool_limit'));
      expect(results['ok'], containsPair('result', 42));
      expect(turn.answer.toString(), contains('done'));
    });

    test('$protocol a disallowed book skips every sibling before dispatch',
        () async {
      final turn = _Turn(protocol);
      var reads = 0;
      final reader = ReaderTool.structured('reader', {}, (_) async {
        reads++;
        return {'result': 'PRIVATE'};
      });
      await turn.run({
        'search_book': reader,
        'calculator': reader
      }, [
        [
          toolCall('calc', 'calculator'),
          {
            ...toolCall('book', 'search_book'),
            'arguments': '{"bookKey":"PRIVATE"}'
          },
        ],
        [],
      ]);
      turn.checkSummary(2);
      expect(reads, 0);
      expect(turn.completed, isEmpty);
      expect(turn.receipts.last.map((r) => r['code']),
          ['tool_scope', 'tool_scope']);
      final results = turn.outputs;
      expect(results.keys, ['calc', 'book']);
      for (final result in results.values) {
        expect(result, containsPair('status', 'skipped'));
        expect(result, containsPair('code', 'tool_scope'));
        expect(result, isNot(contains('result')));
      }
    });

    test(
        '$protocol incomplete envelopes, malformed arguments and duplicate IDs stay fatal',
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
      for (final (frame, matcher) in <(Object, Matcher)>[
        (
          http.Response(jsonEncode(incomplete), 200),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'message', 'Incomplete model reply'))
        ),
        (
          [toolCall('one', 'calculator'), toolCall('one', 'unknown')],
          _code('tool_id')
        ),
        (
          [toolCall('one', 'calculator'), toolCall('', 'unknown')],
          _code('tool_id')
        ),
        (
          [
            toolCall('one', 'calculator'),
            {...toolCall('two', 'unknown'), 'arguments': '["PRIVATE"]'}
          ],
          _code('tool_arguments')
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
          turn.run(
              {
                'search_web': ReaderTool('search', 'query', (query) async {
                  seen.add(query);
                  throw AiFailure('search_429');
                }),
              },
              [],
              latest: true,
              replay: [
                (
                  name: 'search_web',
                  args: <String, dynamic>{'query': 'PRIVATE'}
                ),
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
          turn.completed, [('calculator', null), ('search_web', 'search_429')]);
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
      'latest news with no matches is a successful empty search, never a new fact',
      () async {
    final turn = _Turn('responses');
    await turn.run({
      'search_web':
          ReaderTool.structured('web', {}, (_) async => {'results': []}),
      'calculator': _calc()
    }, [
      [toolCall('none', 'search_web')],
      [],
    ], latest: true);
    expect(turn.answer.toString(), contains('没有找到结果'));
    expect(turn.answer.toString(), isNot(contains('done')));
    expect(turn.completed, [('search_web', null)]);
    expect(turn.receipts.last.single['returned'], 0);
    expect(turn.receipts.last.single['status'], 'success');
    expect(turn.requests, hasLength(2));
  });

  test(
      'a repeated failed read cannot consume another lookup slot or block independent evidence',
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
      }, maxUses: 2),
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
    expect(attempts, 2);
    expect(turn.completed, [
      ('search_notes', 'tool_failed'),
      ('search_notes', null),
      ('calculator', null)
    ]);
    expect(turn.receipts.last.map((r) => r['status']),
        ['failed', 'skipped', 'skipped', 'success', 'success']);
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
    expect(jsonEncode(turn.receipts), isNot(contains('public evidence')));
  });

  test('a failed read at its limit cannot block an independent sibling',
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
    expect(turn.completed,
        [('current_time', 'tool_failed'), ('calculator', null)]);
    expect(turn.receipts.last[1]['code'], 'tool_repeated');
    expect(turn.answer.toString(), 'done');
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
      'two empty answers keep a readable partial result and signal the model failure',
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
    expect(turn.answer.toString(), contains('模型没有返回回复正文'));
    expect(turn.answer.toString(), contains('6*7 = 42'));
    expect(turn.answer.toString(), contains('失败 1 项'));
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
