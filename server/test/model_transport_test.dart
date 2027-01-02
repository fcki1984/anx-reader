import 'dart:convert';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_visualization.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'model_frames.dart';

void main() {
  const messages = [
    {'role': 'user', 'content': 'question'}
  ];
  for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
    test(
        '$protocol passes only declared tools and maps results to the same call',
        () async {
      var requests = 0;
      final client = MockClient((request) async {
        final data = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
        if (protocol == 'gemini') {
          expect(request.url.path, endsWith(':streamGenerateContent'));
        } else {
          expect(data['stream'], isTrue);
        }
        final options = data['generationConfig'] ?? data;
        final field = switch (protocol) {
          'responses' => 'max_output_tokens',
          'gemini' => 'maxOutputTokens',
          _ => 'max_tokens',
        };
        expect(options[field], 3333);
        expect(options['temperature'], 0.27);
        expect(request.url.queryParameters.containsKey('key'), false);
        expect(
            request.headers[switch (protocol) {
              'gemini' => 'x-goog-api-key',
              'anthropic' => 'x-api-key',
              _ => 'authorization'
            }],
            contains('fixture-secret'));
        if (++requests == 1) {
          expect(data.containsKey('tools'), true);
          expect(request.body, isNot(contains('PRIVATE METHOD')));
          final fn = {
            'name': 'load_reading_skill',
            'arguments': '{"skill":"inspection"}'
          };
          final reply = switch (protocol) {
            'anthropic' => {
                'content': [
                  {
                    'type': 'tool_use',
                    'id': 'call1',
                    'name': fn['name'],
                    'input': {'skill': 'inspection'}
                  }
                ]
              },
            'gemini' => {
                'candidates': [
                  {
                    'content': {
                      'role': 'model',
                      'parts': [
                        {
                          'functionCall': {
                            'name': fn['name'],
                            'args': {'skill': 'inspection'},
                            'id': 'call1'
                          },
                          'thoughtSignature': 'opaque'
                        }
                      ]
                    }
                  }
                ]
              },
            'responses' => {
                'output': [
                  {'type': 'function_call', 'call_id': 'call1', ...fn}
                ]
              },
            _ => {
                'choices': [
                  {
                    'message': {
                      'role': 'assistant',
                      'tool_calls': [
                        {'type': 'function', 'function': fn, 'id': 'call1'}
                      ]
                    }
                  }
                ]
              }
          };
          return http.Response(jsonEncode(reply), 200,
              headers: {'content-type': 'application/json'});
        }
        expect(data.containsKey('tools'), true);
        expect(request.body, contains('PRIVATE METHOD'));
        final result =
            (data['input'] ?? data['contents'] ?? data['messages']).last;
        switch (protocol) {
          case 'responses':
            expect(result['call_id'], 'call1');
          case 'anthropic':
            expect(result['content'].single['tool_use_id'], 'call1');
          case 'gemini':
            expect(result['parts'].single['functionResponse']['id'], 'call1');
            expect(request.body, contains('opaque'));
          default:
            expect(result['tool_call_id'], 'call1');
        }
        final events = switch (protocol) {
          'responses' => [
              '{"type":"response.output_text.delta","delta":"answer"}',
              '{"type":"response.completed"}'
            ],
          'anthropic' => [
              '{"type":"content_block_delta","delta":{"text":"answer"}}',
              '{"type":"message_stop"}'
            ],
          'gemini' => [
              '{"candidates":[{"content":{"parts":[{"thought":true,"text":"hidden"},{"text":"answer"}]},"finishReason":"STOP"}]}'
            ],
          _ => ['{"choices":[{"delta":{"content":"answer"}}]}', '[DONE]']
        };
        return http.Response(events.map((e) => 'data: $e\n\n').join(), 200,
            headers: {'content-type': 'text/event-stream'});
      });
      final output = StringBuffer();
      final receipts = <List<Json>>[];
      await streamModel(client,
          provider: {
            'model': 'test',
            'baseUrl': 'http://localhost/v1',
            'protocol': protocol,
            'temperature': 0.27,
            'maxTokens': 3333,
            'apiKey': 'fixture-secret'
          },
          systemPrompt: '',
          messages: messages,
          onDelta: output.write,
          onToolSteps: receipts.add,
          tools: {
            'load_reading_skill': ReaderTool(
                'description',
                'skill',
                (value) async =>
                    {'selected': value, 'method': 'PRIVATE METHOD'},
                allowed: ['inspection'])
          });
      expect(output.toString(), 'answer');
      expect(receipts, [
        [
          {'name': 'load_reading_skill', 'status': 'pending'}
        ],
        [
          {'name': 'load_reading_skill', 'status': 'success'}
        ],
      ]);
      expect(requests, 2);
    });
  }
  for (final (protocol, field) in [
    ('openai', 'max_tokens'),
    ('responses', 'max_output_tokens'),
    ('gemini', 'maxOutputTokens'),
    ('anthropic', 'max_tokens'),
  ]) {
    final provider = {
      'model': 'gateway-alias',
      'baseUrl': 'http://localhost/v1',
      'protocol': protocol,
      'contextLimit': 4096,
    };
    test('$protocol rejects output beyond the window before a paid request',
        () async {
      var requests = 0;
      final client = MockClient((req) async {
        requests++;
        return http.Response(jsonEncode(modelFrame(protocol, [])), 200);
      });
      addTearDown(client.close);
      for (final max in [4096, 12000]) {
        await expectLater(
            streamModel(client,
                provider: {...provider, 'maxTokens': max},
                systemPrompt: '',
                messages: messages,
                onDelta: (_) => fail('no text expected')),
            throwsA(isA<ModelInputTooLarge>()));
      }
      expect(requests, 0);
    });

    test(
        '$protocol maps the requested output and temperature on every tool round',
        () async {
      for (final max in [null, 3000]) {
        var requests = 0;
        int? firstAutomatic;
        final client = MockClient((req) async {
          final Json body = jsonDecode(utf8.decode(req.bodyBytes));
          final Json options = body['generationConfig'] ?? body;
          final fields = options.keys.where(const {
            'max_tokens',
            'max_completion_tokens',
            'max_output_tokens',
            'maxOutputTokens'
          }.contains);
          if (max == null && protocol != 'anthropic') {
            expect(fields, isEmpty,
                reason: 'Leave the output limit to the provider');
          } else {
            expect(fields, [field]);
            if (max == null) {
              expect(options[field], inExclusiveRange(0, 4096));
              if (firstAutomatic case final first?) {
                expect(options[field], lessThan(first),
                    reason: 'Tool results use part of the remaining context');
              }
              firstAutomatic ??= options[field] as int;
            } else {
              expect(options[field], max,
                  reason: 'No silent quarter-window cap');
            }
          }
          expect(options['temperature'], max == null ? 0.8 : 0);
          expect(++requests, lessThanOrEqualTo(2));
          return http.Response(
              jsonEncode(modelFrame(protocol,
                  requests == 1 ? [toolCall('read', 'calculator')] : [])),
              200);
        });
        addTearDown(client.close);
        final answer = StringBuffer();
        await streamModel(client,
            provider: {
              ...provider,
              if (max != null) ...{'maxTokens': max, 'temperature': 0},
            },
            systemPrompt: '',
            messages: messages,
            tools: {
              'calculator': ReaderTool.structured(
                  'calculate', {}, (_) async => {'result': 42})
            },
            onDelta: answer.write);
        expect(answer.toString(), 'done');
        expect(requests, 2);
      }
    });
  }

  test(
      'web and native agree on sampling and budget fields for automatic and explicit reasoning',
      () async {
    for (final (model, effort, key, temperature) in [
      ('gpt-4o', 'high', 'max_tokens', 0.6),
      ('o1-preview', 'high', 'max_completion_tokens', null),
      ('openai/o3-mini', 'auto', 'max_completion_tokens', null),
      ('gpt-5.2', 'auto', 'max_completion_tokens', null),
      ('private-alias', 'high', 'max_completion_tokens', 0.6),
      ('private-alias', 'auto', 'max_tokens', 0.6),
    ]) {
      final provider = {
        'model': model,
        'baseUrl': 'http://127.0.0.1/v1',
        'protocol': 'openai',
        'effort': effort,
        'maxTokens': 3000,
        'contextLimit': 4096,
        'temperature': 0.6,
      };
      final native = <String, dynamic>{
        'model': model,
        'max_completion_tokens': 8192,
        if (effort != 'auto') 'reasoning_effort': effort,
      };
      nativeGeneration(native, provider, 'provider');
      final client = MockClient((req) async {
        final web = jsonDecode(req.body);
        for (final data in [native, web]) {
          expect(data[key], 3000);
          final other =
              key == 'max_tokens' ? 'max_completion_tokens' : 'max_tokens';
          expect(data.containsKey(other), isFalse);
          expect(data['temperature'], temperature);
          expect(data['reasoning_effort'],
              model == 'private-alias' && effort == 'high' ? 'high' : null);
        }
        return http.Response('{"choices":[{"message":{"content":"ok"}}]}', 200);
      });
      await streamModel(client,
          provider: provider,
          systemPrompt: '',
          messages: messages,
          stream: false,
          onDelta: (_) {});
      client.close();
    }
  });
  test('failed invocation returns a safe error and can finish', () async {
    var calls = 0;
    final client = MockClient((request) async {
      if (++calls == 1) {
        return http.Response(
            '{"choices":[{"message":{"tool_calls":[{"id":"calc","function":{"name":"calculator","arguments":"{}"}}]}}]}',
            200);
      }
      expect(request.body, isNot(contains('PRIVATE')));
      expect(request.body, contains('tool_calculator'));
      return http.Response('{"choices":[{"message":{"content":"done"}}]}', 200);
    });
    final receipts = <List<Json>>[];
    final answer = StringBuffer();
    await streamModel(client,
        provider: {'model': 'test', 'baseUrl': 'http://localhost'},
        systemPrompt: '',
        messages: messages,
        onDelta: answer.write,
        onToolSteps: receipts.add,
        tools: {
          'calculator': ReaderTool.structured('calculate', {},
              (_) async => throw const FormatException('PRIVATE'))
        });
    expect(receipts.first.single['status'], 'pending');
    expect(receipts.last.single['status'], 'failed');
    expect(receipts.last.single['code'], 'tool_calculator');
    expect(jsonEncode(receipts), isNot(contains('PRIVATE')));
    expect(answer.toString(), 'done');
    expect(calls, 2);
  });
  test('rejected view is a failed receipt but can finish in plain text',
      () async {
    final receipts = <List<Json>>[];
    final response = StringBuffer();
    Json? view;
    var requests = 0;
    final client = MockClient((req) async {
      if (++requests == 1) {
        return http.Response(
            jsonEncode({
              'output': [
                {
                  'type': 'function_call',
                  'call_id': '1',
                  'name': 'render_visualization',
                  'arguments': jsonEncode(
                      {'title': 'chart', 'text': 'Total 12', 'html': ''})
                }
              ]
            }),
            200);
      }
      final output = jsonDecode(jsonDecode(req.body)['input'].last['output']);
      expect(output['accepted'], isFalse);
      expect(output['fallback'], contains('plain text'));
      return http.Response(
          '{"output":[{"type":"message","content":[{"type":"output_text","text":"Total 12"}]}]}',
          200);
    });
    addTearDown(client.close);
    await streamModel(client,
        provider: {
          'model': 'test',
          'baseUrl': 'http://localhost',
          'protocol': 'responses'
        },
        systemPrompt: '',
        messages: messages,
        stream: false,
        onDelta: response.write,
        onToolSteps: receipts.add,
        tools: {'render_visualization': visualizationTool((v) => view = v)});
    expect(response.toString(), 'Total 12');
    expect(requests, 2);
    expect(view, {'title': 'chart', 'text': 'Total 12'});
    expect(receipts.last.single,
        {'name': 'render_visualization', 'status': 'failed', 'viewIndex': 0});
  });
  test('unrecognized calls and malformed arguments are never dispatched',
      () async {
    var called = false;
    final receipts = <List<Json>>[];
    final tool = ReaderTool('load', 'skill', (value) async {
      called = true;
      return {};
    }, allowed: ['a']);
    for (final args in [
      {'skill': 'b'},
      {'skill': 'a', 'other': true},
      {'key': 'a'}
    ]) {
      await expectLater(tool.invoke(args), throwsFormatException);
    }
    final client = MockClient((request) async => http.Response(
        '{"choices":[{"message":{"tool_calls":[{"id":"denied","function":{"name":"other","arguments":"{}"}}]}}]}',
        200));
    await expectLater(
        streamModel(client,
            provider: {'model': 'test', 'baseUrl': 'http://localhost'},
            systemPrompt: '',
            messages: messages,
            onDelta: (_) {},
            onToolSteps: receipts.add,
            tools: {'allowed': tool}),
        throwsFormatException);
    expect(called, false);
    expect(receipts, isEmpty);
  });

  test('twelve Responses turns keep one cache key and report each tool request',
      () async {
    final keys = <String?>[];
    final toolNames = <List<String>>[];
    var requestNo = 0;
    final client = MockClient((request) async {
      final data = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
      requestNo++;
      keys.add(data['prompt_cache_key'] as String?);
      expect(data['stream'], isFalse);
      expect(data['store'], false);
      final declared = [
        for (final item in (data['tools'] as List? ?? const []))
          item['name'] as String
      ];
      if (declared.isNotEmpty) toolNames.add(declared);
      final turn = (requestNo + 1) ~/ 2;
      final input = 1000 + turn * 20 + requestNo % 2;
      final usage = {
        'input_tokens': input,
        'input_tokens_details': {'cached_tokens': turn == 1 ? 0 : input - 100},
        'output_tokens': 10,
      };
      if (requestNo.isOdd) {
        return http.Response(
            jsonEncode({
              'usage': usage,
              'output': [
                {
                  'type': 'function_call',
                  'call_id': 'call-$turn',
                  'name': 'lookup',
                  'arguments': '{"query":"fixture $turn"}',
                },
                {
                  'type': 'function_call',
                  'call_id': 'call-unused-$turn',
                  'name': 'z_tool',
                  'arguments': '{"query":"fixture $turn"}',
                },
              ],
            }),
            200);
      }
      return http.Response(
          jsonEncode({
            'usage': usage,
            'output': [
              {
                'type': 'message',
                'content': [
                  {'type': 'output_text', 'text': 'answer $turn'}
                ],
              }
            ],
          }),
          200);
    });
    final history = <Map<String, String>>[];
    for (var turn = 1; turn <= 12; turn++) {
      history.add({'role': 'user', 'content': 'question $turn'});
      final usage = ModelUsage();
      final answer = StringBuffer();
      await streamModel(
        client,
        provider: {
          'model': 'test',
          'baseUrl': 'http://localhost/v1',
          'protocol': 'responses'
        },
        promptCacheKey: 'anx-stable-library-session-fixture',
        systemPrompt: 'stable role and custom instructions',
        messages: history,
        stream: false,
        usage: usage,
        onDelta: answer.write,
        tools: {
          'z_tool': ReaderTool('second fixture search', 'query',
              (query) async => {'result': query}),
          'lookup': ReaderTool(
              'search fixture', 'query', (query) async => {'result': query}),
        },
      );
      expect(answer.toString(), 'answer $turn');
      expect(usage.totals['requestCount'], 2);
      expect((usage.totals['requests'] as List).length, 2);
      expect(usage.totals['firstInputTokens'], 1000 + turn * 20 + 1);
      expect(usage.totals['lastInputTokens'], 1000 + turn * 20);
      expect(usage.totals['firstCacheReadTokens'],
          turn == 1 ? 0 : 1000 + turn * 20 + 1 - 100);
      expect(usage.totals['lastOutputTokens'], 10);
      history.add({'role': 'assistant', 'content': answer.toString()});
    }
    expect(requestNo, 24);
    expect(keys, everyElement('anx-stable-library-session-fixture'));
    expect(toolNames, hasLength(24));
    expect(toolNames, everyElement(['lookup', 'z_tool']));
  });

  for (final (model, effort, sampling, reasoning) in [
    ('gpt-4o', 'high', 0.6, null),
    ('o1-preview', 'high', null, null),
    ('openai/o3-mini', 'medium', null, 'medium'),
    ('gpt-5.2', 'auto', null, null),
    ('private-alias', 'high', 0.6, 'high'),
    ('private-alias', 'auto', 0.6, null),
  ]) {
    test(
        'Responses maps $model with effort $effort independently from sampling',
        () async {
      final provider = {
        'protocol': 'responses',
        'model': model,
        'baseUrl': 'http://localhost/v1',
        'maxTokens': 3000,
        'contextLimit': 4096,
        'temperature': 0.6,
        'effort': effort,
      };
      final native = <String, dynamic>{
        'model': model,
        'input': messages,
        'max_completion_tokens': 8192,
        if (effort != 'auto') 'reasoning': {'effort': effort},
      };
      nativeGeneration(native, provider, 'provider');
      final client = MockClient((req) async {
        final web = jsonDecode(utf8.decode(req.bodyBytes));
        expect(req.url.path, '/v1/responses');
        for (final frame in [native, web]) {
          expect(frame['input'], isNotEmpty);
          expect(frame['max_output_tokens'], 3000);
          expect(frame.containsKey('max_completion_tokens'), isFalse);
          expect(frame.containsKey('max_tokens'), isFalse);
          expect(frame.containsKey('temperature'), sampling != null);
          expect(frame['temperature'], sampling);
          expect(frame.containsKey('reasoning_effort'), isFalse);
          expect(frame['reasoning'],
              reasoning == null ? null : {'effort': reasoning});
        }
        return http.Response(jsonEncode(modelFrame('responses', [])), 200);
      });
      addTearDown(client.close);
      final text = StringBuffer();
      await streamModel(client,
          provider: provider,
          systemPrompt: '',
          messages: messages,
          stream: false,
          onDelta: text.write);
      expect(text.toString(), 'done');
    });
  }

  const alias = {
    'protocol': 'responses',
    'model': 'private-alias',
    'baseUrl': 'http://localhost/v1',
    'maxTokens': 3000,
    'temperature': 0,
    'effort': 'high',
  };
  const key = 'prompt_cache_key', temp = 'temperature';
  for (final (status, error, fallback) in [
    (
      400,
      {'param': 'input[0].role', 'message': "Invalid value: 'developer'."},
      true
    ),
    (
      422,
      {'param': 'instructions', 'code': 'missing_required_parameter'},
      true
    ),
    (400, {'param': 'tools', 'message': 'Unsupported developer role'}, false),
    (400, {'param': 'input', 'message': 'Invalid input'}, false),
    (400, {'message': 'Invalid developer credentials'}, false),
    (
      429,
      {'param': 'input[0].role', 'message': 'Unsupported developer role'},
      false
    ),
  ]) {
    test('Responses $status $error only retries a rejected instruction format',
        () async {
      final requests = <Json>[];
      final client = MockClient((req) async {
        final Json frame = jsonDecode(utf8.decode(req.bodyBytes));
        requests.add(frame);
        expect(frame[key], 'anx-fixture');
        expect(frame['store'], isFalse);
        expect(frame, isNot(contains('cache_control')));
        final input = frame['input'] as List;
        final start = requests.length == 1 ? 1 : 0;
        expect(input[start], {'role': 'user', 'content': 'inline-prompt'});
        expect(input[start + 1], messages.single);
        expect(input[start + 2]['content'], contains('only-this-turn'));
        if (requests.length == 1) {
          expect(input.first, {'role': 'developer', 'content': 'fixture'});
          expect(frame, isNot(contains('instructions')));
          return http.Response(jsonEncode({'error': error}), status);
        }
        expect(frame['instructions'], 'fixture');
        final calls =
            requests.length == 2 ? [toolCall('read', 'calculator')] : <Json>[];
        return http.Response(jsonEncode(modelFrame('responses', calls)), 200);
      });
      addTearDown(client.close);
      final usage = ModelUsage();
      final answer = StringBuffer();
      var tools = 0;
      final run = streamModel(client,
          provider: alias,
          systemPrompt: 'fixture',
          messages: messages,
          userPreamble: const ['inline-prompt'],
          turnContext: 'only-this-turn',
          promptCacheKey: 'anx-fixture',
          chatTurn: true,
          usage: usage,
          tools: {
            'calculator': ReaderTool.structured('calculate', {}, (_) async {
              tools++;
              return {'result': 42};
            })
          },
          onDelta: answer.write);
      if (fallback) {
        await run;
        expect(answer.toString(), 'done');
        expect(requests, hasLength(3));
        expect((requests.last['input'] as List).take(3), requests[1]['input']);
        expect(usage.totals['requestCount'], 2);
        expect(tools, 1);
      } else {
        await expectLater(run, throwsA(isA<AiFailure>()));
        expect(requests, hasLength(1));
        expect(usage.totals['requestCount'], 0);
        expect(tools, 0);
      }
    });
  }

  for (final status in [400, 422]) {
    for (final rejected in [
      [
        [temp]
      ],
      [
        [temp, key]
      ],
      [
        [temp],
        [key]
      ],
      [
        [key],
        [temp]
      ],
    ]) {
      test(
          'Responses $status drops only rejected fields $rejected throughout the tool loop',
          () async {
        var requests = 0, calls = 0, accepted = 0;
        Json? original;
        final removed = <String>{};
        final client = MockClient((req) async {
          final Json frame = jsonDecode(utf8.decode(req.bodyBytes));
          final index = requests++;
          expect(requests, lessThanOrEqualTo(rejected.length + 2));
          expect(frame.containsKey(temp), !removed.contains(temp));
          expect(frame.containsKey(key), !removed.contains(key));
          if (!removed.contains(temp)) expect(frame[temp], 0);
          if (!removed.contains(key)) expect(frame[key], 'anx-fixture');
          expect(frame['reasoning'], {'effort': 'high'});
          expect(frame['store'], isFalse);
          expect(frame['max_output_tokens'], 3000);
          expect(frame['tools'], isNotEmpty);
          original ??= Map.of(frame);
          if (accepted == 0) {
            final expected = Map.of(original!);
            for (final field in removed) {
              expected.remove(field);
            }
            expect(frame, expected);
          }
          if (index < rejected.length) {
            final fields = rejected[index];
            removed.addAll(fields);
            return http.Response(
                jsonEncode({
                  'error': {
                    'message': 'Unsupported parameter: ${fields.join(', ')}',
                    'code': 'unsupported_parameter',
                    if (fields.length == 1) 'param': fields.single
                  }
                }),
                status);
          }
          return http.Response(
              jsonEncode(modelFrame('responses',
                  ++accepted == 1 ? [toolCall('read', 'calculator')] : [])),
              200);
        });
        addTearDown(client.close);
        final answer = StringBuffer();
        await streamModel(client,
            provider: alias,
            systemPrompt: 'system',
            messages: messages,
            promptCacheKey: 'anx-fixture',
            stream: false,
            tools: {
              'calculator': ReaderTool.structured('calculate', {}, (_) async {
                calls++;
                return {'result': 42};
              })
            },
            onDelta: answer.write);
        expect(answer.toString(), 'done');
        expect(requests, rejected.length + 2);
        expect(calls, 1);
      });
    }
  }

  test('aliases honor a named unsupported field even without a JSON message',
      () async {
    for (final response in [
      '{"error":{"code":"unsupported_parameter","param":"temperature"}}',
      'Temperature is not supported on this model.',
    ]) {
      var count = 0;
      final client = MockClient((req) async {
        final body = jsonDecode(req.body);
        expect(body['max_completion_tokens'], 3000);
        expect(body['reasoning_effort'], 'high');
        expect(body.containsKey('max_tokens'), isFalse);
        if (++count == 1) {
          expect(body[temp], 0);
          return http.Response(response, 422);
        }
        expect(body.containsKey(temp), isFalse);
        return http.Response(jsonEncode(modelFrame('openai', [])), 200);
      });
      addTearDown(client.close);
      final text = StringBuffer();
      await streamModel(client,
          provider: {...alias, 'protocol': 'openai'},
          systemPrompt: '',
          messages: messages,
          onDelta: text.write);
      expect(count, 2);
      expect(text.toString(), 'done');
    }
  });

  test(
      'an unrelated structured error cannot drop a field quoted as a suggestion',
      () async {
    for (final error in [
      {
        'code': 'unsupported_parameter',
        'param': 'tools',
        'message':
            'Unsupported parameter: tools. Keep prompt_cache_key and temperature.',
      },
      {
        'code': 'invalid_value',
        'param': 'temperature',
        'message': 'Temperature must be a number between 0 and 1.',
      },
    ]) {
      var count = 0;
      final client = MockClient((req) async {
        count++;
        return http.Response(jsonEncode({'error': error}), 400);
      });
      addTearDown(client.close);
      await expectLater(
          streamModel(client,
              provider: alias,
              systemPrompt: '',
              messages: messages,
              promptCacheKey: 'anx-fixture',
              onDelta: (_) => fail('no text expected')),
          throwsA(
              isA<AiFailure>().having((e) => e.code, 'code', 'model_http')));
      expect(count, 1);
    }
  });

  test(
      'a repeated temperature rejection stops after a single compatibility retry',
      () async {
    var count = 0;
    final client = MockClient((req) async {
      final frame = jsonDecode(req.body);
      expect(frame.containsKey(temp), ++count == 1);
      expect(frame[key], 'anx-fixture');
      return http.Response(
          '{"error":{"message":"Unsupported value: temperature. Only default (1) is supported."}}',
          400);
    });
    addTearDown(client.close);
    await expectLater(
        streamModel(client,
            provider: alias,
            systemPrompt: '',
            messages: messages,
            promptCacheKey: 'anx-fixture',
            onDelta: (_) => fail('no text expected')),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'model_http')));
    expect(count, 2);
  });

  test(
      'unrelated 400/422 responses and non-compatibility statuses are not retried',
      () async {
    for (final (status, error) in [
      (400, 'Unknown parameter: tools'),
      (422, 'Missing required parameter: input'),
      (400, 'Invalid API key'),
      (401, 'Unsupported parameter: temperature'),
      (429, 'Unsupported parameter: prompt_cache_key'),
      (500, 'Unsupported parameter: temperature'),
    ]) {
      var count = 0;
      final client = MockClient((req) async {
        count++;
        return http.Response(
            jsonEncode({
              'error': {'message': error}
            }),
            status);
      });
      addTearDown(client.close);
      await expectLater(
          streamModel(client,
              provider: alias,
              systemPrompt: '',
              messages: messages,
              promptCacheKey: 'anx-fixture',
              onDelta: (_) => fail('no text expected')),
          throwsA(isA<AiFailure>()
              .having((e) => e.message, 'message', isNot(contains(error)))));
      expect(count, 1, reason: 'Unexpected retry after $error');
    }
  });

  test('a settings change blocks the compatibility retry for sampling',
      () async {
    var count = 0, allowed = true;
    final client = MockClient((req) async {
      count++;
      allowed = false;
      return http.Response(
          '{"error":{"message":"Unsupported parameter: temperature"}}', 422);
    });
    addTearDown(client.close);
    await expectLater(
        streamModel(client,
            provider: alias,
            systemPrompt: '',
            messages: messages,
            allowed: () => allowed,
            onDelta: (_) => fail('no text expected')),
        throwsA(isA<ServicesChanged>()));
    expect(count, 1);
  });

  test('retries once only after explicit prompt_cache_key rejection', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      final data = jsonDecode(utf8.decode(request.bodyBytes)) as Map;
      if (requests == 1) {
        expect(data['prompt_cache_key'], 'anx-fixture');
        return http.Response(
            '{"error":{"message":"Unknown parameter: prompt_cache_key"}}', 400);
      }
      expect(data.containsKey('prompt_cache_key'), false);
      expect(data['store'], false);
      return http.Response(
          '{"output":[{"type":"message","content":[{"type":"output_text","text":"ok"}]}]}',
          200);
    });
    final text = StringBuffer();
    await streamModel(
      client,
      provider: {
        'model': 'test',
        'baseUrl': 'http://localhost/v1',
        'protocol': 'responses'
      },
      promptCacheKey: 'anx-fixture',
      systemPrompt: '',
      messages: messages,
      stream: false,
      onDelta: text.write,
    );
    expect(text.toString(), 'ok');
    expect(requests, 2);
  });

  test('rechecks image access before retrying without a cache key', () async {
    var allowed = true, requests = 0;
    final client = MockClient((req) async {
      requests++;
      allowed = false;
      return http.Response(
          '{"error":{"message":"Unknown parameter: prompt_cache_key"}}', 422);
    });
    await expectLater(
        streamModel(client,
            provider: {
              'model': 'test',
              'baseUrl': 'http://localhost/v1',
              'protocol': 'responses'
            },
            promptCacheKey: 'anx-fixture',
            systemPrompt: '',
            messages: messages,
            images: [(mime: 'image/jpeg', data: '/9j/2Q==')],
            allowed: () => allowed,
            stream: false,
            onDelta: (_) {}),
        throwsA(isA<ServicesChanged>()));
    expect(requests, 1);
  });

  test('does not retry ordinary provider failures', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      return http.Response('{"error":{"message":"upstream unavailable"}}', 500);
    });
    await expectLater(
        streamModel(
          client,
          provider: {
            'model': 'test',
            'baseUrl': 'http://localhost/v1',
            'protocol': 'responses'
          },
          promptCacheKey: 'anx-fixture',
          systemPrompt: '',
          messages: messages,
          stream: false,
          onDelta: (_) {},
        ),
        throwsFormatException);
    expect(requests, 1);
  });
}
