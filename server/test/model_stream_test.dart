import 'dart:async';
import 'dart:convert';

import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _messages = [
  {'role': 'user', 'content': 'Question'}
];
const _headers = {'content-type': 'text/event-stream; charset=utf-8'};
const _protocols = ['responses', 'openai', 'anthropic', 'gemini'];

Json _provider(String protocol) => {
      'protocol': protocol,
      'model': 'fixture',
      'baseUrl': 'http://localhost/v1'
    };

String _data(Object event) =>
    'data: ${event is String ? event : jsonEncode(event)}\r\n\r\n';

Json _chat(Json delta, [String? finish]) => {
      'choices': [
        {'index': 0, 'delta': delta, 'finish_reason': finish}
      ]
    };

Json _gemini(List<Json> parts) => {
      'candidates': [
        {
          'content': {'role': 'model', 'parts': parts}
        }
      ]
    };

Json _text(String protocol, String text) => switch (protocol) {
      'responses' => {'type': 'response.output_text.delta', 'delta': text},
      'openai' => _chat({'content': text}),
      'anthropic' => {
          'type': 'content_block_delta',
          'delta': {'type': 'text_delta', 'text': text}
        },
      _ => _gemini([
          {'text': text}
        ]),
    };

Json _responseCall(int round, {String? args}) => {
      'type': 'function_call',
      'call_id': 'call-$round',
      'id': 'item-$round',
      'name': 'search_book',
      'arguments': args ?? '{"query":"秘密-$round"}',
    };

List<Json> _tool(String protocol, int round) {
  final id = 'call-$round';
  final fragments = ['{"query":"秘', '密-$round"}'];
  return switch (protocol) {
    'responses' => [
        {
          'type': 'response.output_item.added',
          'output_index': 0,
          'item': {'type': 'message', 'phase': 'commentary'}
        },
        _text(protocol, 'private commentary'),
        {
          'type': 'response.output_item.done',
          'output_index': 1,
          'item': {'type': 'reasoning', 'encrypted_content': 'opaque'}
        },
        {
          'type': 'response.output_item.added',
          'output_index': 2,
          'item': _responseCall(round, args: '')
        },
        for (final fragment in fragments)
          {
            'type': 'response.function_call_arguments.delta',
            'output_index': 2,
            'item_id': 'item-$round',
            'delta': fragment,
          },
        if (round == 1) ...[
          {
            'type': 'response.function_call_arguments.done',
            'output_index': 2,
            'item_id': 'item-$round',
            'arguments': fragments.join(),
          },
          {
            'type': 'response.output_item.done',
            'output_index': 2,
            'item': _responseCall(round)
          },
        ],
        _text(protocol, 'hidden draft'),
      ],
    'openai' => [
        _chat({'reasoning_content': 'opaque'}),
        for (final (index, fragment) in fragments.indexed)
          _chat({
            'tool_calls': [
              {
                'index': 0,
                if (index == 0) ...{'type': 'function', 'id': id},
                'function': {
                  if (index == 0) 'name': 'search_book',
                  'arguments': fragment
                }
              }
            ]
          }),
        _text(protocol, 'hidden draft'),
      ],
    'anthropic' => [
        {
          'type': 'content_block_start',
          'index': 0,
          'content_block': {'type': 'thinking', 'thinking': ''}
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'thinking_delta', 'thinking': 'private'}
        },
        {
          'type': 'content_block_delta',
          'index': 0,
          'delta': {'type': 'signature_delta', 'signature': 'opaque'}
        },
        {'type': 'content_block_stop', 'index': 0},
        {
          'type': 'content_block_start',
          'index': 1,
          'content_block': {
            'type': 'tool_use',
            'id': id,
            'name': 'search_book',
            'input': {}
          }
        },
        for (final fragment in fragments)
          {
            'type': 'content_block_delta',
            'index': 1,
            'delta': {'type': 'input_json_delta', 'partial_json': fragment},
          },
        {'type': 'content_block_stop', 'index': 1},
      ],
    _ => [
        _gemini([
          {'thought': true, 'text': 'private'}
        ]),
        _gemini([
          {'text': 'hidden draft'},
          {
            'functionCall': {
              'id': id,
              'name': 'search_book',
              'args': {'query': '秘密-$round'}
            },
            'thoughtSignature': 'opaque'
          },
        ])
      ],
  };
}

List<Object> _end(String protocol, {int? toolRound}) {
  final tool = toolRound != null;
  return switch (protocol) {
    'responses' => [
        {
          'type': 'response.completed',
          'response': {
            'status': 'completed',
            'usage': {
              'input_tokens': 100,
              'output_tokens': 8,
              'input_tokens_details': {'cached_tokens': 20}
            },
            if (toolRound == 1)
              'output': [
                {'type': 'message', 'phase': 'commentary'},
                {'type': 'reasoning', 'encrypted_content': 'opaque'},
                _responseCall(1)
              ],
            if (!tool)
              'output': [
                {
                  'type': 'message',
                  'content': [
                    {'type': 'output_text', 'text': '甲乙'}
                  ],
                }
              ],
          }
        },
      ],
    'openai' => [
        _chat({}, tool ? 'tool_calls' : 'stop'),
        {
          'choices': [],
          'usage': {
            'prompt_tokens': 100,
            'completion_tokens': 8,
            'prompt_tokens_details': {'cached_tokens': 20}
          }
        },
        '[DONE]',
      ],
    'anthropic' => [
        {
          'type': 'message_delta',
          'delta': {'stop_reason': tool ? 'tool_use' : 'end_turn'},
          'usage': {'output_tokens': 8}
        },
        {'type': 'message_stop'}
      ],
    _ => [
        {
          'candidates': [
            {'finishReason': 'STOP'}
          ],
          'usageMetadata': {
            'promptTokenCount': 100,
            'cachedContentTokenCount': 20,
            'candidatesTokenCount': 8,
          }
        },
      ],
  };
}

Json _hidden(String protocol) => switch (protocol) {
      'responses' => {
          'type': 'response.reasoning_text.delta',
          'delta': 'private'
        },
      'openai' => _chat({'reasoning_content': 'private'}),
      'anthropic' => {
          'type': 'message_start',
          'message': {
            'usage': {
              'input_tokens': 80,
              'cache_read_input_tokens': 20,
              'output_tokens': 1
            }
          }
        },
      _ => _gemini([
          {'thought': true, 'text': 'private'}
        ]),
    };

void _checkContinuation(String protocol, Json body, int previous) {
  final history =
      (body['input'] ?? body['messages'] ?? body['contents']) as List;
  final result = history.last;
  final id = 'call-$previous';
  switch (protocol) {
    case 'responses':
      expect(result['call_id'], id);
      expect(history[history.length - 2]['id'], 'item-$previous');
      expect(
          history[history.length - 2]['arguments'], '{"query":"秘密-$previous"}');
    case 'openai':
      expect(result['tool_call_id'], id);
      expect(history[history.length - 2]['tool_calls'].single['id'], id);
    case 'anthropic':
      expect(result['content'].single['tool_use_id'], id);
    case 'gemini':
      expect(result['parts'].single['functionResponse']['id'], id);
  }
  expect(
      jsonEncode(
          history[history.length - 2 - (protocol == 'responses' ? 1 : 0)]),
      contains('opaque'));
  expect(jsonEncode(result), contains('private result $previous'));
}

void main() {
  for (final missing in [false, true]) {
    test('Responses counts repeated usage once per request (missing=$missing)',
        () async {
      final requests = <Json>[];
      final client = MockClient((req) async {
        requests.add(jsonDecode(utf8.decode(req.bodyBytes)));
        final first = requests.length == 1;
        final counters = {
          'input_tokens': first ? 100 : 160,
          'output_tokens': first ? 10 : 20,
          'total_tokens': first ? 110 : 180,
          if (first || !missing)
            'input_tokens_details': {'cached_tokens': first ? 0 : 100},
          if (first || !missing)
            'output_tokens_details': {'reasoning_tokens': first ? 0 : 7},
        };
        final response = [
          {
            'type': 'response.in_progress',
            'response': {
              'usage': {'input_tokens': 90, 'output_tokens': 1}
            }
          },
          {
            'type': 'response.in_progress',
            'response': {'usage': counters}
          },
          {
            'type': 'response.completed',
            'response': {
              'usage': counters,
              'output': [
                if (first)
                  _responseCall(1)
                else
                  {
                    'type': 'message',
                    'role': 'assistant',
                    'content': [
                      {'type': 'output_text', 'text': 'answer'}
                    ]
                  }
              ],
            }
          }
        ];
        return http.Response(response.map(_data).join(), 200,
            headers: _headers);
      });
      addTearDown(client.close);
      final usage = ModelUsage();
      final answer = StringBuffer();
      await streamModel(client,
          provider: _provider('responses'),
          systemPrompt: 'stable',
          messages: _messages,
          turnContext: 'only-this-turn',
          chatTurn: true,
          usage: usage,
          tools: {
            'search_book':
                ReaderTool('search', 'query', (_) async => {'result': 42})
          },
          onDelta: answer.write);
      expect(answer.toString(), 'answer');
      expect(requests, hasLength(2));
      expect((requests.last['input'] as List).take(3), requests.first['input']);
      final totals = usage.totals;
      expect(totals['inputTokens'], 260);
      expect(totals['outputTokens'], 30);
      expect(totals['totalTokens'], 290);
      expect(totals['cacheReadTokens'], missing ? null : 100);
      expect(totals['reasoningTokens'], missing ? null : 7);
      expect(totals['firstCacheReadTokens'], 0);
      expect(totals['lastInputTokens'], 160);
      expect(totals['requests'].first['reasoningTokens'], 0);
      expect(totals['requestCount'], 2);
    });
  }

  for (final protocol in _protocols) {
    for (final rounds in [0, 1, 2]) {
      test(
          '$protocol delivers text before EOF with $rounds tool rounds and tools still available',
          () async {
        final usage = ModelUsage();
        final calls = <String>[], deltas = <String>[];
        final steps = <List<Json>>[];
        final firstReceived = Completer<void>();
        var requests = 0;
        final client = MockClient.streaming((request, bodyStream) async {
          final body = jsonDecode(await bodyStream.bytesToString()) as Json;
          final n = ++requests;
          expect(n, lessThanOrEqualTo(rounds + 1));
          expect(body['tools'], isNotEmpty);
          expect('memory-reference'.allMatches(jsonEncode(body)), hasLength(1));
          if (protocol == 'gemini') {
            expect(request.url.path, endsWith(':streamGenerateContent'));
            expect(request.url.queryParameters['alt'], 'sse');
          } else {
            expect(body['stream'], isTrue);
          }
          if (protocol == 'responses') {
            expect(body['prompt_cache_key'], 'fixture-routing-key');
            expect(body['store'], isFalse);
            expect(body['include'], ['reasoning.encrypted_content']);
          }
          if (protocol == 'openai') {
            expect(body['stream_options'], {'include_usage': true});
          }
          if (n > 1) _checkContinuation(protocol, body, n - 1);

          Stream<List<int>> upstream() async* {
            yield utf8.encode(': keepalive\r\n\r\n${_data(_hidden(protocol))}');
            if (n <= rounds) {
              yield utf8.encode(_tool(protocol, n).map(_data).join());
              // All arguments are present, but no provider completion yet.
              await Future<void>.delayed(Duration.zero);
              expect(calls, hasLength(n - 1));
              expect(steps, hasLength((n - 1) * 2));
              expect(deltas, isEmpty);
              yield utf8.encode(_end(protocol, toolRound: n).map(_data).join());
            } else {
              // Split the first Chinese character across network packets.
              final bytes = utf8.encode(_data(_text(protocol, '甲')));
              final cut = bytes.indexOf(utf8.encode('甲').first) + 1;
              yield bytes.sublist(0, cut);
              yield bytes.sublist(cut);
              await firstReceived.future.timeout(const Duration(seconds: 2));
              expect(deltas, ['甲']);
              yield utf8.encode(_data(_text(protocol, '乙')) +
                  _end(protocol).map(_data).join());
            }
          }

          return http.StreamedResponse(upstream(), 200, headers: _headers);
        });
        addTearDown(client.close);
        await streamModel(client,
            provider: _provider(protocol),
            systemPrompt: '',
            messages: _messages,
            memoryReferences: const {0: 'memory-reference'},
            promptCacheKey: 'fixture-routing-key',
            usage: usage,
            tools: {
              'search_book': ReaderTool('search', 'query', (query) async {
                calls.add(query);
                return {'result': 'private result ${calls.length}'};
              })
            },
            onToolSteps: steps.add, onDelta: (delta) {
          deltas.add(delta);
          if (!firstReceived.isCompleted) firstReceived.complete();
        });
        expect(requests, rounds + 1);
        expect(deltas, ['甲', '乙']);
        expect(calls, [for (var i = 1; i <= rounds; i++) '秘密-$i']);
        expect(steps, hasLength(rounds * 2));
        expect(jsonEncode(steps), isNot(contains('秘密')));
        expect(jsonEncode(steps), isNot(contains('private')));
        expect(usage.totals['inputTokens'], requests * 100);
        expect(usage.totals['cacheReadTokens'], requests * 20);
        expect(usage.totals['outputTokens'], requests * 8);
        expect(usage.totals['requestCount'], requests);
        for (final call in usage.totals['requests']) {
          expect(call['inputTokens'], 100);
          expect(call['cacheReadTokens'], 20);
        }
      });
    }

    test('$protocol drops a well-formed call on premature EOF without replay',
        () async {
      await _reject(protocol, _tool(protocol, 1));
    });

    test(
        '$protocol retains only already delivered public text after an interruption',
        () async {
      await _reject(protocol, [_hidden(protocol), _text(protocol, 'first')],
          expected: ['first']);
    });

    test(
        '$protocol checks cancellation again before executing completed tool calls',
        () async {
      final abort = Completer<void>();
      await _reject(
          protocol, [..._tool(protocol, 1), ..._end(protocol, toolRound: 1)],
          abort: abort);
    });
  }

  for (final protocol in ['responses', 'openai']) {
    test(
        '$protocol pairs interleaved argument fragments with the right call once',
        () async {
      final events = <Object>[
        if (protocol == 'responses') ...[
          for (final i in [2, 1])
            {
              'type': 'response.output_item.added',
              'output_index': i - 1,
              'item': _responseCall(i, args: ''),
            },
          for (final i in [1, 2, 2, 1].indexed)
            {
              'type': 'response.function_call_arguments.delta',
              'item_id': 'item-${i.$2}',
              'delta': i.$1 < 2 ? '{"query":"' : 'value-${i.$2}"}',
            },
          {'type': 'response.completed'}
        ] else ...[
          _chat({
            'tool_calls': [
              for (final i in [2, 1])
                {
                  'index': i - 1,
                  'id': 'call-$i',
                  'function': {'name': 'search_', 'arguments': '{"query":"'}
                }
            ]
          }),
          _chat({
            'tool_calls': [
              for (final i in [1, 2])
                {
                  'index': i - 1,
                  'function': {'name': 'book', 'arguments': 'value-$i"}'}
                }
            ]
          }, 'tool_calls'),
          '[DONE]',
        ],
      ];
      var requests = 0;
      final calls = <String>[], text = <String>[];
      final client = MockClient((req) async {
        if (++requests == 1) {
          return http.Response(events.map(_data).join(), 200,
              headers: _headers);
        }
        final body = jsonDecode(req.body);
        final history = (body['input'] ?? body['messages']) as List;
        expect(body['tools'], hasLength(1));
        expect(
            body['include'],
            protocol == 'responses'
                ? equals(['reasoning.encrypted_content'])
                : isNull);
        for (final i in [1, 2]) {
          final result = history[history.length - 3 + i];
          expect(result['tool_call_id'] ?? result['call_id'], 'call-$i');
          expect(jsonDecode(result['content'] ?? result['output']),
              {'result': 'value-$i'});
        }
        // A non-streaming response to stream=true is read exactly once.
        return http.Response(
            jsonEncode(protocol == 'responses'
                ? {
                    'output': [
                      {
                        'type': 'message',
                        'content': [
                          {'type': 'output_text', 'text': 'one chunk'}
                        ]
                      }
                    ]
                  }
                : {
                    'choices': [
                      {
                        'message': {'content': 'one chunk'}
                      }
                    ]
                  }),
            200);
      });
      addTearDown(client.close);
      await streamModel(
        client,
        provider: _provider(protocol),
        systemPrompt: '',
        messages: _messages,
        tools: {
          'search_book': ReaderTool('search', 'query', (q) async {
            calls.add(q);
            return {'result': q};
          })
        },
        onDelta: text.add,
      );
      expect(text, ['one chunk']);
      expect(calls, ['value-1', 'value-2']);
      expect(requests, 2);
    });
  }

  test(
      'Responses refuses replaying a previously dispatched call in a later round',
      () async {
    var requests = 0, calls = 0;
    final client = MockClient((req) async {
      requests++;
      return http.Response(
          [..._tool('responses', 1), ..._end('responses', toolRound: 1)]
              .map(_data)
              .join(),
          200,
          headers: _headers);
    });
    addTearDown(client.close);
    await expectLater(
        streamModel(client,
            provider: _provider('responses'),
            systemPrompt: '',
            messages: _messages,
            tools: {
              'search_book': ReaderTool('search', 'query', (_) async {
                calls++;
                return {};
              })
            },
            onDelta: (_) => fail('no text expected')),
        throwsFormatException);
    expect(requests, 2);
    expect(calls, 1);
  });

  test(
      'Responses retains reported usage when the provider drops the answer mid-stream',
      () async {
    final usage = ModelUsage();
    final client = MockClient((req) async => http.Response(
        [
          {
            'type': 'response.in_progress',
            'response': {
              'usage': {'input_tokens': 100, 'output_tokens': 1}
            }
          },
          _text('responses', 'first')
        ].map(_data).join(),
        200,
        headers: _headers));
    addTearDown(client.close);
    await expectLater(
        streamModel(client,
            provider: _provider('responses'),
            systemPrompt: '',
            messages: _messages,
            usage: usage,
            onDelta: (delta) => expect(delta, 'first')),
        throwsFormatException);
    expect(usage.totals['requestCount'], 1);
    expect(usage.totals['inputTokens'], 100);
    expect(usage.totals['outputTokens'], 1);
    expect(usage.totals.containsKey('cacheReadTokens'), isFalse);
  });

  test(
      'Responses final snapshots fill a missing suffix without repeating deltas',
      () async {
    for (final prefix in ['', '甲', '甲乙']) {
      final client = MockClient((req) async => http.Response(
          [
            if (prefix.isNotEmpty) _text('responses', prefix),
            {'type': 'response.output_text.done', 'text': '甲乙'},
            if (prefix.isEmpty)
              {'type': 'response.completed'}
            else
              ..._end('responses'),
          ].map(_data).join(),
          200,
          headers: _headers));
      addTearDown(client.close);
      final output = <String>[];
      await streamModel(client,
          provider: _provider('responses'),
          systemPrompt: '',
          messages: _messages,
          onDelta: output.add);
      expect(output, prefix == '甲' ? ['甲', '乙'] : ['甲乙']);
    }
  });

  test(
      'provider context rejection never leaks, trims or retries the active memories',
      () async {
    for (final status in [200, 400, 422]) {
      var calls = 0;
      final client = MockClient((req) async {
        calls++;
        expect(req.body, contains('active-memory'));
        const error = {
          'code': 'context_length_exceeded',
          'message': 'private detail, invalid prompt_cache_key'
        };
        return status == 200
            ? http.Response(
                _data({
                  'type': 'response.failed',
                  'response': {'error': error}
                }),
                200,
                headers: _headers)
            : http.Response(jsonEncode({'error': error}), status);
      });
      addTearDown(client.close);
      await expectLater(
          streamModel(
            client,
            provider: _provider('responses'),
            systemPrompt: '',
            messages: _messages,
            promptCacheKey: 'fixture',
            memoryReferences: const {0: 'active-memory'},
            onDelta: (_) => fail('unexpected public text'),
          ),
          throwsA(isA<ModelInputTooLarge>()));
      expect(calls, 1);
    }
  });

  test('Responses drops a rejected cache key once across streamed tool rounds',
      () async {
    var requests = 0, calls = 0;
    final text = <String>[];
    final client = MockClient((req) async {
      final data = jsonDecode(req.body);
      expect(data['stream'], isTrue);
      if (++requests == 1) {
        expect(data['prompt_cache_key'], 'fixture');
        return http.Response(
            '{"error":{"message":"Unknown parameter: prompt_cache_key"}}', 400);
      }
      expect(data.containsKey('prompt_cache_key'), isFalse);
      if (requests == 2) {
        final events = [
          ..._tool('responses', 1),
          ..._end('responses', toolRound: 1)
        ];
        return http.Response(events.map(_data).join(), 200, headers: _headers);
      }
      expect(requests, 3);
      return http.Response(
          'event: response.output_text.delta\ndata: {"delta":\ndata: "answer"}\n\nevent: response.completed\ndata: {}\n\n',
          200,
          headers: _headers);
    });
    addTearDown(client.close);
    await streamModel(
      client,
      provider: _provider('responses'),
      systemPrompt: '',
      messages: _messages,
      promptCacheKey: 'fixture',
      tools: {
        'search_book': ReaderTool('search', 'query', (_) async {
          calls++;
          return {};
        })
      },
      onDelta: text.add,
    );
    expect(requests, 3);
    expect(calls, 1);
    expect(text, ['answer']);
  });

  test('Responses rejects a changed call in the final snapshot', () async {
    await _reject('responses', [
      ..._tool('responses', 1),
      {
        'type': 'response.completed',
        'response': {
          'output': [_responseCall(2)]
        }
      }
    ]);
  });

  test(
      'Gemini does not run an unfinished function part even if the gateway sends STOP',
      () async {
    await _reject('gemini', [
      _gemini([
        {
          'functionCall': {
            'name': 'search_book',
            'args': {'query': 'unfinished'},
            'willContinue': true
          }
        }
      ]),
      ..._end('gemini', toolRound: 1),
    ]);
  });

  test(
      'Responses never dispatches a duplicated call ID or a partially valid batch',
      () async {
    for (final second in [
      _responseCall(1),
      _responseCall(2, args: '{"query":'),
      {..._responseCall(2), 'name': 'unknown'},
      {..._responseCall(2), 'status': 'incomplete'},
    ]) {
      await _reject('responses', [
        {
          'type': 'response.completed',
          'response': {
            'output': [_responseCall(1), second]
          }
        }
      ]);
    }
  });

  test('Responses does not run a finished item when the response is incomplete',
      () async {
    for (final terminal in [
      {'type': 'response.incomplete'},
      {'type': 'response.failed'},
      {'type': 'response.cancelled'},
      {
        'type': 'response.completed',
        'response': {'status': 'incomplete'}
      },
      '[DONE]',
    ]) {
      await _reject('responses', [..._tool('responses', 1), terminal]);
    }
  });

  test(
      'OpenAI chat rejects truncation and a bare DONE after partial tool calls',
      () async {
    for (final reason in ['length', 'content_filter', 'stop', null]) {
      await _reject(
          'openai', [..._tool('openai', 1), _chat({}, reason), '[DONE]']);
    }
  });

  test('Anthropic requires a complete input block even on message_stop',
      () async {
    await _reject('anthropic', [
      ..._tool('anthropic', 1)..removeLast(),
      ..._end('anthropic', toolRound: 1)
    ]);
  });
}

Future<void> _reject(String protocol, List<Object> events,
    {List<String> expected = const [], Completer<void>? abort}) async {
  final deltas = <String>[];
  var requests = 0, calls = 0;
  final client = MockClient((req) async {
    requests++;
    abort?.complete();
    return http.Response(events.map(_data).join(), 200, headers: _headers);
  });
  addTearDown(client.close);
  await expectLater(
      streamModel(client,
          provider: _provider(protocol),
          systemPrompt: '',
          messages: _messages,
          abort: abort?.future,
          tools: {
            'search_book': ReaderTool('search', 'query', (_) async {
              calls++;
              return {};
            })
          },
          onToolSteps: (_) => fail('no dispatch expected'),
          onDelta: deltas.add),
      abort == null ? throwsFormatException : throwsA(isA<ServicesChanged>()));
  expect(deltas, expected);
  expect(requests, 1);
  expect(calls, 0);
}
