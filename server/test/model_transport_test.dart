import 'dart:convert';
import 'package:anx_cloud_server/services/cloud_services_config.dart'
    show ServicesChanged;
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_visualization.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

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
        expect(options['temperature'], protocol == 'responses' ? null : 0.27);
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
  test(
      'web and native agree on sampling and budget fields for automatic and explicit reasoning',
      () async {
    for (final (model, effort, key, temperature) in [
      ('gpt-4o', 'high', 'max_tokens', 0.6),
      ('o1-preview', 'high', 'max_completion_tokens', null),
      ('openai/o3-mini', 'auto', 'max_completion_tokens', null),
      ('gpt-5.2', 'auto', 'max_completion_tokens', null),
      ('private-alias', 'high', 'max_completion_tokens', null),
      ('private-alias', 'auto', 'max_tokens', 0.6),
    ]) {
      final provider = {
        'model': model,
        'baseUrl': 'http://127.0.0.1/v1',
        'protocol': 'openai',
        'effort': effort,
        'maxTokens': 12000,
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
          expect(data[key], 1024);
          expect(
              data[
                  temperature == null ? 'max_tokens' : 'max_completion_tokens'],
              isNull);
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
