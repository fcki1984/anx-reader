import 'dart:convert';

import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/chat_compaction.dart'
    show CompactPlan, compactBranch;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

const _first = '第一行。\n', _last = '输出的末字';
const _private = 'PRIVATE';
const _usage = {'input_tokens': 100, 'output_tokens': 24};

Json _message(String text, String phase) => {
      'role': 'assistant',
      'type': 'message',
      'phase': phase,
      'content': [
        {'type': 'output_text', 'text': text}
      ],
    };

Json _gemini(List<Json> parts, [String? reason]) => {
      'candidates': [
        {
          'content': {'parts': parts, 'role': 'model'},
          if (reason != null) 'finishReason': reason,
        }
      ],
      if (reason != null)
        'usageMetadata': {'promptTokenCount': 100, 'candidatesTokenCount': 24}
    };

http.Response _packet(Json body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);

http.Response _events(List<Object> frames) => http.Response.bytes(
    utf8.encode(frames
        .map((e) => 'data: ${e is String ? e : jsonEncode(e)}\r\n\r\n')
        .join()),
    200,
    headers: {'content-type': 'text/event-stream; charset=utf-8'});

// Put public text in the last event as well as an earlier delta. A tool call
// can look entirely valid or be cut midway through an argument at the limit.
http.Response _limit(String protocol, bool stream,
    {bool tool = false, bool empty = false, bool context = false}) {
  final start = empty ? '' : _first, end = empty ? '' : _last;
  final text = start + end;
  switch (protocol) {
    case 'openai':
      final message = {
        'content': stream ? end : text,
        'reasoning_content': _private,
        if (tool)
          'tool_calls': [
            {
              'id': 'new',
              'type': 'function',
              'function': {
                'name': 'calculator',
                'arguments': '{"expression":"PRIVATE'
              }
            }
          ]
      };
      final stop = {
        'choices': [
          {stream ? 'delta' : 'message': message, 'finish_reason': 'length'}
        ],
      };
      const usage = {
        'usage': {'prompt_tokens': 100, 'completion_tokens': 24}
      };
      return stream
          ? _events([
              {
                'choices': [
                  {
                    'delta': {'content': start}
                  }
                ]
              },
              stop,
              {'choices': [], ...usage},
              '[DONE]',
            ])
          : _packet({...stop, ...usage});
    case 'responses':
      final call = {
        ...toolCall('new', 'calculator'),
        'id': 'c',
        'arguments': '{"expression":"PRIVATE',
        'status': 'incomplete'
      };
      final packet = {
        'status': 'incomplete',
        'incomplete_details': {'reason': 'max_output_tokens'},
        'output': [
          {'type': 'reasoning', 'encrypted_content': _private},
          if (text.isNotEmpty)
            _message(text, tool ? 'commentary' : 'final_answer'),
          if (tool) call,
        ],
        'usage': _usage,
      };
      return stream
          ? _events([
              if (text.isNotEmpty)
                {
                  'type': 'response.output_text.delta',
                  'output_index': 1,
                  'delta': start,
                },
              if (tool)
                {
                  'type': 'response.output_item.added',
                  'output_index': 2,
                  'item': {...call, 'arguments': '', 'status': 'in_progress'}
                },
              {'type': 'response.incomplete', 'response': packet},
            ])
          : _packet(packet);
    case 'anthropic':
      final stopReason =
          context ? 'model_context_window_exceeded' : 'max_tokens';
      final call = {
        'type': 'tool_use',
        'id': 'new',
        'name': 'calculator',
        'input': {'expression': _private}
      };
      return stream
          ? _events([
              {
                'type': 'content_block_start',
                'index': 0,
                'content_block': {'type': 'text', 'text': start},
              },
              {
                'type': 'content_block_delta',
                'index': 0,
                'delta': {'type': 'text_delta', 'text': end}
              },
              {'type': 'content_block_stop', 'index': 0},
              if (tool) ...[
                {
                  'type': 'content_block_start',
                  'index': 1,
                  'content_block': call
                },
                {
                  'type': 'content_block_delta',
                  'index': 1,
                  'delta': {
                    'type': 'input_json_delta',
                    'partial_json': '{"PRIVATE'
                  }
                },
                // No content_block_stop. The terminal stop reason is authoritative.
              ],
              {
                'type': 'message_delta',
                'delta': {'stop_reason': stopReason},
                'usage': _usage,
              },
              {'type': 'message_stop'}
            ])
          : _packet({
              'content': [
                {'type': 'thinking', 'thinking': _private},
                {'type': 'text', 'text': text},
                if (tool) call
              ],
              'stop_reason': stopReason,
              'usage': _usage,
            });
    default:
      final finalFrame = _gemini([
        {'thought': true, 'text': _private},
        {'text': stream ? end : text},
        if (tool)
          {
            'functionCall': {
              'id': 'new',
              'name': 'calculator',
              'willContinue': true,
              'partialArgs': [_private]
            }
          },
      ], 'MAX_TOKENS');
      return stream
          ? _events([
              _gemini([
                {'text': start}
              ]),
              finalFrame,
            ])
          : _packet(finalFrame);
  }
}

class _Turn {
  final usage = ModelUsage();
  final text = StringBuffer();
  List<Json> steps = [];
  int requests = 0, calls = 0;

  Future<void> run(String protocol, List<http.Response> responses,
      {bool chat = true, bool stream = true}) {
    final client = MockClient((req) async {
      final i = requests++;
      expect(i, lessThan(responses.length), reason: 'Unexpected paid retry');
      return responses[i];
    });
    addTearDown(client.close);
    return streamModel(client,
        provider: {
          'protocol': protocol,
          'model': 'fixture',
          'baseUrl': 'http://localhost/v1',
        },
        systemPrompt: '',
        messages: const [
          {'role': 'user', 'content': 'Question'}
        ],
        stream: stream,
        usage: usage,
        chatTurn: chat,
        onDelta: text.write,
        onProgressReset: text.clear,
        onToolSteps: (snapshot) => steps = snapshot,
        tools: {
          'calculator': ReaderTool.structured('calculator', {}, (args) async {
            calls++;
            return {'result': 42};
          }),
        });
  }
}

final _length = throwsA(isA<AiFailure>()
    .having((e) => e.code, 'code', 'model_length')
    .having((e) => e.message, 'public message',
        allOf(contains('长度'), isNot(contains(_private)))));
final _incomplete = throwsA(isA<FormatException>().having(
    (e) => e.message, 'provider did not complete', 'Incomplete model reply'));

void main() {
  test(
      'an agent reports a length stop without falling back to malformed selection',
      () async {
    final t = _Turn();
    try {
      await t.run('responses', [_limit('responses', false)],
          chat: false, stream: false);
      fail('A truncated result cannot be used to select sources');
    } on AiFailure catch (failure) {
      final worker = AiFailure.upstream('agent', failure);
      expect(worker.code, 'agent_length');
      expect(worker.message, contains('子代理'));
      expect(worker.message, contains('长度'));
      expect(worker.message, isNot(contains(_private)));
    }
    expect(t.requests, 1);
    expect(t.calls, 0);
  });

  for (final status in ['failed', 'cancelled']) {
    test(
        'a $status provider terminal never retries, leaks or executes a pending call',
        () async {
      final result = {
        'status': status,
        'error': {'message': _private},
        'output': [
          {
            'type': 'function_call',
            'name': 'calculator',
            'call_id': 'unused',
            'arguments': '{}',
          }
        ],
      };
      for (final frame in [
        _packet(result),
        _events([
          {'type': 'response.$status', 'response': result}
        ]),
      ]) {
        final t = _Turn();
        await expectLater(
            t.run('responses', [frame]),
            throwsA(isA<AiFailure>()
                .having((error) => error.code, 'code', 'model_$status')
                .having((error) => error.message, 'message',
                    isNot(contains(_private)))));
        expect(t.requests, 1);
        expect(t.calls, 0);
        expect(t.text.toString(), isEmpty);
      }
    });
  }

  final contextStop = throwsA(isA<AiFailure>()
      .having((e) => e.code, 'code', 'model_context_limit')
      .having((e) => e.message, 'message',
          allOf(contains('上下文'), isNot(contains(_private)))));
  for (final stream in [false, true]) {
    final mode = stream ? 'SSE' : 'JSON';
    test(
        'Anthropic $mode context stop preserves the public answer, never retries the question',
        () async {
      final t = _Turn();
      await expectLater(
          t.run('anthropic', [_limit('anthropic', stream, context: true)]),
          contextStop);
      expect(t.requests, 1);
      expect(t.calls, 0);
      expect(t.text.toString(), _first + _last);
      expect(t.steps, isEmpty);
      expect(t.usage.totals['outputTokens'], 24);
    });

    test(
        'Anthropic $mode context stop leaves previous tool progress intact and blocks a second call',
        () async {
      final t = _Turn();
      await expectLater(
          t.run('anthropic', [
            _packet(modelFrame('anthropic', [toolCall('read', 'calculator')])),
            _limit('anthropic', stream, tool: true, context: true)
          ]),
          contextStop);
      expect(t.requests, 2);
      expect(t.calls, 1);
      expect(t.text.toString(), isEmpty);
      expect(
          t.steps.map((e) => e['name']), ['calculator', 'assistant_progress']);
      expect(t.steps.first['status'], 'success');
      expect(t.steps.last['text'], _first + _last);
      expect(jsonEncode(t.steps), isNot(contains(_private)));
      expect(t.usage.totals['requestCount'], 2);
    });

    test(
        'Anthropic $mode empty context stop cannot trigger answer recovery or input splitting',
        () async {
      final t = _Turn();
      await expectLater(
          t.run('anthropic', [
            _packet(modelFrame('anthropic', [toolCall('read', 'calculator')])),
            _limit('anthropic', stream, empty: true, context: true)
          ]),
          contextStop);
      expect(t.requests, 2);
      expect(t.calls, 1);
      expect(t.text.toString(), isEmpty);
      expect(t.steps.single['status'], 'success');
    });
  }

  test(
      'an Anthropic summary that exhausted its context is not a rejected input',
      () async {
    final t = _Turn();
    try {
      await t.run('anthropic', [_limit('anthropic', false, context: true)],
          chat: false, stream: false);
      fail('A partial summary cannot be accepted');
    } on AiFailure catch (failure) {
      expect(failure.code, 'model_context_limit');
      final worker = AiFailure.upstream('agent', failure);
      expect(worker.code, 'agent_context_limit');
      expect(worker.message, contains('上下文'));
    }
    expect(t.requests, 1);
    expect(t.text.toString(), _first + _last);
  });

  test(
      'a context error after an output delta is a paid interruption, not input rejection',
      () async {
    const error = {'code': 'context_length_exceeded', 'message': _private};
    final finalText = _message(_first + _last, 'final_answer');
    for (final frame in [
      _events([
        {'type': 'response.output_text.delta', 'delta': _first},
        {
          'type': 'response.failed',
          'response': {
            'error': error,
            'output': [finalText]
          }
        },
      ]),
      _packet({
        'status': 'failed',
        'error': error,
        'output': [finalText]
      }),
      _packet({
        'status': 'incomplete',
        'incomplete_details': {'reason': 'context_length_exceeded'},
        'output': [finalText]
      }),
    ]) {
      final t = _Turn();
      await expectLater(t.run('responses', [frame]), contextStop);
      expect(t.text.toString(), _first + _last);
      expect(t.requests, 1);
      expect(t.calls, 0);
    }
  });

  test(
      'a paid context stop does not cause a compression split or replace an earlier summary',
      () async {
    final t = _Turn();
    final prior = {'throughId': 'a0', 'text': 'Original summary'};
    final session = <String, dynamic>{
      'contextSummary': prior,
      'messages': [
        for (var i = 0; i < 6; i++) ...[
          {'role': 'user', 'id': 'q$i', 'content': 'Question $i'},
          {'role': 'assistant', 'id': 'a$i', 'content': 'Answer $i'}
        ]
      ],
    };
    final before = jsonEncode(session);
    await expectLater(
        compactBranch(session, 11, (batch) async {
          await t.run('anthropic', [_limit('anthropic', false, context: true)],
              chat: false, stream: false);
          return t.text.toString();
        }, settings: CompactPlan({'retries': 30})),
        contextStop);
    expect(t.requests, 1);
    expect(t.text.toString(), _first + _last);
    expect(jsonEncode(session), before);
  });

  test('an SSE context error alone keeps earlier public text on all protocols',
      () async {
    const error = {
      'type': 'error',
      'error': {'code': 'context_length_exceeded', 'message': _private},
    };
    for (final (protocol, delta) in <(String, Json)>[
      (
        'openai',
        {
          'choices': [
            {
              'delta': {'content': _first}
            }
          ]
        }
      ),
      ('responses', {'type': 'response.output_text.delta', 'delta': _first}),
      (
        'anthropic',
        {
          'type': 'content_block_delta',
          'delta': {'type': 'text_delta', 'text': _first}
        }
      ),
      (
        'gemini',
        _gemini([
          {'text': _first}
        ])
      ),
    ]) {
      final t = _Turn();
      await expectLater(
          t.run(protocol, [
            _events([delta, error])
          ]),
          contextStop);
      expect(t.text.toString(), _first);
      expect(t.steps, isEmpty);
      expect(t.requests, 1);
      expect(t.calls, 0);
    }
  });

  test(
      'output usage alone prevents treating a generated failure as a rejected input',
      () async {
    const error = {'code': 'context_length_exceeded', 'message': _private};
    for (final reply in [
      _events([
        {
          'type': 'message_start',
          'message': {'usage': _usage}
        },
        {'type': 'error', 'error': error},
      ]),
      _packet({'error': error, 'usage': _usage}),
    ]) {
      final t = _Turn();
      await expectLater(t.run('anthropic', [reply]), contextStop);
      expect(t.usage.totals['outputTokens'], 24);
      expect(t.text.toString(), isEmpty);
      expect(t.requests, 1);
      expect(t.calls, 0);
    }
  });

  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    final prior =
        _packet(modelFrame(protocol, [toolCall('first', 'calculator')]));
    for (final stream in [true, false]) {
      final name = '$protocol ${stream ? 'SSE' : 'JSON'}';
      test('$name keeps the last public text and usage exactly once', () async {
        final t = _Turn();
        await expectLater(t.run(protocol, [_limit(protocol, stream)]), _length);
        expect(t.text.toString(), _first + _last);
        expect(t.steps, isEmpty);
        expect(t.usage.totals['outputTokens'], 24);
        expect(t.usage.totals['requestCount'], 1);
        expect(t.requests, 1);
        expect(t.calls, 0);
      });

      test('$name preserves prior receipts but never dispatches a cut-off tool',
          () async {
        final t = _Turn();
        await expectLater(
            t.run(protocol, [prior, _limit(protocol, stream, tool: true)]),
            _length);
        expect(t.steps.map((e) => e['name']),
            ['calculator', 'assistant_progress']);
        expect(t.steps.first['status'], 'success');
        expect(t.steps.last['text'], _first + _last);
        expect(jsonEncode(t.steps), isNot(contains(_private)));
        expect(t.text.toString(), isEmpty);
        expect(t.requests, 2);
        expect(t.usage.totals['requestCount'], 2);
        expect(t.calls, 1);
      });

      test('$name does not request another answer after an empty length stop',
          () async {
        final t = _Turn();
        await expectLater(
            t.run(protocol, [prior, _limit(protocol, stream, empty: true)]),
            _length);
        expect(t.requests, 2);
        expect(t.text.toString(), isEmpty);
        expect(t.steps.single['status'], 'success');
        expect(t.calls, 1);
      });
    }
    test('$protocol utility callers cannot accept a truncated JSON answer',
        () async {
      final t = _Turn();
      await expectLater(
          t.run(protocol, [_limit(protocol, false)],
              chat: false, stream: false),
          _length);
      expect(t.requests, 1);
      expect(t.text.toString(), _first + _last);
      expect(t.calls, 0);
    });
  }

  test(
      'Responses separates final text from earlier commentary even on a late phase',
      () async {
    final t = _Turn();
    await expectLater(
        t.run('responses', [
          _events([
            {'type': 'response.output_text.delta', 'delta': '核对中'},
            {
              'type': 'response.incomplete',
              'response': {
                'incomplete_details': {'reason': 'max_output_tokens'},
                'output': [
                  _message('核对中', 'commentary'),
                  _message('部分正文', 'final_answer'),
                ]
              }
            }
          ])
        ]),
        _length);
    expect(t.steps.single['text'], '核对中');
    expect(t.text.toString(), '部分正文');
    expect(t.requests, 1);
  });

  test(
      'a terminal Responses snapshot without item ID does not repeat the last prefix',
      () async {
    final t = _Turn();
    await expectLater(
        t.run('responses', [
          _events([
            {
              'type': 'response.output_item.added',
              'output_index': 0,
              'item': {'id': 'label', 'type': 'message', 'role': 'assistant'},
            },
            {
              'type': 'response.output_text.delta',
              'item_id': 'label',
              'delta': _first
            },
            {
              'type': 'response.incomplete',
              'response': {
                'incomplete_details': {'reason': 'max_output_tokens'},
                'output': [_message(_first + _last, 'final_answer')],
              }
            }
          ])
        ]),
        _length);
    expect(t.text.toString(), _first + _last);
    expect(t.steps, isEmpty);
    expect(t.requests, 1);
  });

  test(
      'a missing terminal message does not trigger a paid empty-answer recovery',
      () async {
    for (final (protocol, events) in <(String, List<Object>)>[
      (
        'openai',
        [
          {'choices': [], 'usage': _usage},
          '[DONE]'
        ]
      ),
      (
        'anthropic',
        [
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'}
          }
        ]
      ),
      (
        'responses',
        [
          {
            'type': 'response.in_progress',
            'response': {'status': 'in_progress'}
          },
          '[DONE]',
        ]
      ),
      (
        'gemini',
        [
          _gemini([
            {'text': _first}
          ])
        ]
      ),
    ]) {
      final t = _Turn();
      await expectLater(
          t.run(protocol, [
            _packet(modelFrame(protocol, [toolCall('read', 'calculator')])),
            _events(events),
          ]),
          _incomplete);
      expect(t.requests, 2);
      expect(t.calls, 1);
      expect(t.steps.single['status'], 'success');
      expect(t.text.toString(), protocol == 'gemini' ? _first : '');
    }
  });

  test(
      'a length stop does not expose a private block in otherwise empty progress',
      () async {
    final t = _Turn();
    await expectLater(
        t.run('openai', [
          _events([
            {
              'choices': [
                {
                  'delta': {'content': '<think>PRIVATE</think>'}
                }
              ]
            },
            {
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'id': 'skip',
                        'function': {'name': 'calculator', 'arguments': '{}'}
                      }
                    ]
                  },
                  'finish_reason': 'length'
                }
              ]
            },
            '[DONE]',
          ])
        ]),
        _length);
    expect(t.text.toString(), isEmpty);
    expect(t.steps, isEmpty);
    expect(t.requests, 1);
    expect(t.calls, 0);
  });

  test('a truncated Responses tool turn preserves commentary on both sides',
      () async {
    final t = _Turn();
    await expectLater(
        t.run('responses', [
          _packet({
            'status': 'incomplete',
            'incomplete_details': {'reason': 'max_output_tokens'},
            'output': [
              _message('核对原页。', 'commentary'),
              {...toolCall('never', 'calculator'), 'status': 'completed'},
              _message('再查章节。', 'commentary'),
              {...toolCall('cut', 'calculator'), 'status': 'incomplete'},
            ]
          })
        ]),
        _length);
    expect(t.text.toString(), isEmpty);
    expect(t.steps.map((e) => e['text']), ['核对原页。', '再查章节。']);
    expect(t.steps.map((e) => e['name']), everyElement('assistant_progress'));
    expect(t.calls, 0);
    expect(t.requests, 1);
  });

  test(
      'a completed Responses snapshot supersedes an in-progress item from the stream',
      () async {
    final t = _Turn();
    await t.run('responses', [
      _events([
        {
          'type': 'response.output_item.added',
          'item': {'id': 'label', 'type': 'message', 'status': 'in_progress'},
        },
        {
          'type': 'response.completed',
          'response': {
            'status': 'completed',
            'output': [
              {..._message('回答正文', 'final_answer'), 'id': 'label'}
            ]
          }
        },
      ])
    ]);
    expect(t.text.toString(), '回答正文');
    expect(t.requests, 1);
    expect(t.calls, 0);
  });

  test('only an explicit output limit is classified as a length stop',
      () async {
    for (final (protocol, body) in <(String, Json)>[
      ('responses', {'status': 'incomplete'}),
      (
        'responses',
        {
          'status': 'incomplete',
          'incomplete_details': {'reason': 'content_filter'},
        }
      ),
      (
        'openai',
        {
          'choices': [
            {
              'message': {'content': 'pending'},
              'finish_reason': null
            }
          ]
        }
      ),
      ('anthropic', {'stop_reason': null}),
      (
        'gemini',
        {
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'pending'}
                ]
              },
              'finishReason': null
            }
          ]
        }
      ),
      ('responses', {'status': 'queued'}),
      ('responses', {'status': null}),
      ('responses', {'status': 'in_progress'}),
      (
        'responses',
        {
          'output': [
            {..._message('draft', 'final_answer'), 'status': 'in_progress'}
          ]
        }
      ),
      (
        'openai',
        {
          'choices': [
            {
              'message': {'content': 'draft'},
              'finish_reason': 'content_filter'
            }
          ]
        }
      ),
      ('anthropic', {'stop_reason': 'pause_turn'}),
      (
        'gemini',
        _gemini([
          {'text': 'draft'}
        ], 'SAFETY')
      ),
    ]) {
      final t = _Turn();
      await expectLater(
          t.run(protocol, [
            _packet({...modelFrame(protocol, []), ...body})
          ]),
          _incomplete);
      expect(t.text.toString(), isEmpty);
      expect(t.requests, 1);
      expect(t.calls, 0);
    }
  });

  test('a terminal reason inconsistent with tool calls cannot authorize them',
      () async {
    for (final protocol in ['openai', 'anthropic']) {
      final Json body = jsonDecode(
          jsonEncode(modelFrame(protocol, [toolCall('first', 'calculator')])));
      if (protocol == 'openai') {
        body['choices'].first['finish_reason'] = 'stop';
      } else {
        body['stop_reason'] = 'end_turn';
      }
      final t = _Turn();
      await expectLater(t.run(protocol, [_packet(body)]), _incomplete);
      expect(t.requests, 1);
      expect(t.calls, 0);
    }
  });
}
