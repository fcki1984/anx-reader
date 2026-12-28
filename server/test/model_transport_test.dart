import 'dart:convert';
import 'package:anx_cloud_server/services/model_transport.dart';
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
        expect(data.containsKey('tools'), false);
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
  test('failed invocation shows the attempted tool without its private error',
      () async {
    final client = MockClient((request) async => http.Response(
        '{"choices":[{"message":{"tool_calls":[{"function":{"name":"calculator","arguments":"{}"}}]}}]}',
        200));
    final receipts = <List<Json>>[];
    await expectLater(
        streamModel(client,
            provider: {'model': 'test', 'baseUrl': 'http://localhost'},
            systemPrompt: '',
            messages: messages,
            onDelta: (_) {},
            onToolSteps: receipts.add,
            tools: {
              'calculator': ReaderTool.structured('calculate', {},
                  (_) async => throw const FormatException('PRIVATE'))
            }),
        throwsFormatException);
    expect(receipts, [
      [
        {'name': 'calculator', 'status': 'pending'}
      ],
      [
        {'name': 'calculator', 'status': 'failed'}
      ],
    ]);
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
        '{"choices":[{"message":{"tool_calls":[{"function":{"name":"other","arguments":"{}"}}]}}]}',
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
}
