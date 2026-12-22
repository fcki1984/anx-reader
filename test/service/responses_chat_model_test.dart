import 'package:anx_reader/service/ai/ai_failure.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/responses_chat_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain/langchain.dart';

typedef _Json = Map<String, dynamic>;

_Json _message(String text) => {
      'type': 'message',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': text}
      ],
    };

_Json _call(int number, String arguments) => {
      'type': 'function_call',
      'id': 'fc_$number',
      'call_id': 'call_$number',
      'name': 'lookup',
      'arguments': arguments,
    };

_Json _complete([List<_Json> output = const []]) => {
      'type': 'response.completed',
      'response': {'id': 'resp_test', 'status': 'completed', 'output': output},
    };

void _send(HttpResponse response, List<_Json> events) {
  response.headers.contentType = ContentType('text', 'event-stream');
  for (final event in events) {
    response.add(utf8.encode('data: ${jsonEncode(event)}\r\n\r\n'));
  }
}

void main() {
  late HttpServer server;
  late LangchainAiConfig config;
  late ResponsesChatModel model;
  late List<_Json> requests;
  final prompt = PromptValue.chat([ChatMessage.humanText('test')]);

  setUp(() async {
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    config = LangchainAiConfig(
      identifier: 'local',
      apiKey: 'fixture-key',
      model: 'test-model',
      baseUrl:
          'http://127.0.0.1:${server.port}/proxy/openai/v1/responses?route=local',
      headers: {'X-Client': 'test'},
    );
    model = ResponsesChatModel(config);
  });

  tearDown(() async {
    model.close();
    await server.close(force: true);
  });

  void serve(void Function(HttpRequest request) respond) {
    server.listen((request) async {
      requests
          .add(jsonDecode(await utf8.decoder.bind(request).join()) as _Json);
      respond(request);
      await request.response.close();
    });
  }

  for (final (raw, required, valid) in [
    ('', false, true),
    ('  ', false, true),
    ('', true, false),
    ('{', false, false)
  ]) {
    test('only an optional object may omit arguments ($raw, $required)',
        () async {
      final tool = Tool.fromFunction<String, String>(
        name: 'lookup',
        description: 'Read',
        inputJsonSchema: {
          'type': 'object',
          'properties': {
            'book': {'type': 'string'}
          },
          if (required) 'required': ['book'],
        },
        func: (value) => value,
      );
      serve((request) => _send(request.response, [
            _complete([_call(1, raw)])
          ]));
      final result = model
          .stream(prompt, options: model.defaultOptions.copyWith(tools: [tool]))
          .last;
      if (valid) {
        final call = (await result).output.toolCalls.single;
        expect(call.arguments, isEmpty);
        expect(call.argumentsRaw, '{}');
      } else {
        await expectLater(result, throwsA(anything));
      }
      expect(requests, hasLength(1));
    });
  }

  for (final pair in {
    401: AiFailure.authentication,
    403: AiFailure.rejected,
    429: AiFailure.rateLimit,
    200: AiFailure.interrupted
  }.entries) {
    test('safe error for HTTP ${pair.key} without a complete answer', () async {
      serve((request) {
        request.response.statusCode = pair.key;
        if (pair.key != 200) request.response.write('secret text');
      });
      await expectLater(
          CancelableLangchainRunner()
              .stream(model: model, prompt: prompt)
              .toList(),
          throwsA(predicate<Object>((e) =>
              AiFailure.classify(e) == pair.value &&
              !e.toString().contains('secret text'))));
      expect(requests, hasLength(1));
    });
  }

  test('idle response timeout closes a stalled request', () async {
    server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType =
          ContentType('text', 'event-stream');
      await request.response.flush();
    });
    final runner = CancelableLangchainRunner(
        responseIdleTimeout: const Duration(milliseconds: 350));
    await expectLater(runner.stream(model: model, prompt: prompt).toList(),
        throwsA(isA<TimeoutException>()));
  });

  test('ongoing reply may take longer than one idle interval', () async {
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType('text', 'event-stream');
      response.bufferOutput = false;
      for (var i = 0; i < 8; i++) {
        response.write('data: ${jsonEncode({
              'type': 'response.output_text.delta',
              'delta': 'a'
            })}\n\n');
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 125));
      }
      response
          .write('data: ${jsonEncode(_complete([_message("aaaaaaaa")]))}\n\n');
      await response.close();
    });
    final runner = CancelableLangchainRunner(
        responseIdleTimeout: const Duration(milliseconds: 700));
    expect(await runner.stream(model: model, prompt: prompt).last, 'aaaaaaaa');
  });

  test(
      'a stable session sends the role once and keeps newer memories at the end',
      () async {
    model = ResponsesChatModel(config, promptCacheKey: 'opaque');
    serve((request) {
      _send(request.response, [
        _complete([_message('ok')])
      ]);
    });
    final messages = [
      ChatMessage.system('reading role'),
      ChatMessage.humanText('start')
    ];
    for (var turn = 0; turn < 12; turn++) {
      await model
          .stream(PromptValue.chat([
            ...messages,
            ChatMessage.system('preference $turn'),
            ChatMessage.humanText('next $turn'),
          ]))
          .drain<void>();
      final sent = requests.last;
      expect(sent['instructions'], 'reading role');
      expect(sent['prompt_cache_key'], 'opaque');
      expect(sent['store'], isFalse);
      final input = sent['input'] as List;
      expect(input.where((m) => m['content'] == 'reading role'), isEmpty);
      expect(input[input.length - 2]['content'], 'preference $turn');
      expect(input.last['role'], 'user');
      if (turn > 0) {
        final previous = requests[turn - 1]['input'] as List;
        expect(input.take(previous.length - 2),
            previous.take(previous.length - 2));
      }
      messages
          .addAll([ChatMessage.humanText('next $turn'), ChatMessage.ai('ok')]);
    }
  });

  test('an instructions-incompatible gateway keeps the role on retry',
      () async {
    model = ResponsesChatModel(config, promptCacheKey: 'opaque');
    serve((request) {
      if (requests.length == 1) {
        request.response.statusCode = 400;
        request.response.write(jsonEncode({
          'error': {'param': 'instructions', 'message': 'unsupported parameter'}
        }));
      } else {
        _send(request.response, [
          _complete([_message('ok')])
        ]);
      }
    });
    final input = PromptValue.chat(
        [ChatMessage.system('role'), ChatMessage.humanText('question')]);
    await model.stream(input).drain<void>();
    await model.stream(input).drain<void>();
    expect(requests, hasLength(3));
    expect(requests.first['instructions'], 'role');
    for (final sent in requests.skip(1)) {
      expect(sent, isNot(contains('instructions')));
      expect(sent['prompt_cache_key'], 'opaque');
      expect(sent['input'], [
        {'role': 'system', 'content': 'role'},
        {'role': 'user', 'content': 'question'},
      ]);
    }
  });

  test(
      'a cache-key rejecting proxy retries only the rejected request without it',
      () async {
    model = ResponsesChatModel(config, promptCacheKey: 'opaque');
    serve((request) {
      if (requests.length == 1) {
        request.response.statusCode = 400;
        request.response.write(jsonEncode({
          'error': {
            'param': 'prompt_cache_key',
            'message': 'unsupported parameter'
          }
        }));
      } else {
        _send(request.response, [
          _complete([_message('ok')])
        ]);
      }
    });
    await model.stream(prompt).drain<void>();
    await model.stream(prompt).drain<void>();
    expect(requests, hasLength(3));
    expect(requests.first['prompt_cache_key'], 'opaque');
    expect(
        requests.skip(1).every((body) => !body.containsKey('prompt_cache_key')),
        isTrue);
    expect(requests.last['input'], requests.first['input']);
  });

  test('context overflow reports only the safe code', () async {
    serve((request) {
      request.response.statusCode = 400;
      request.response.write(jsonEncode({
        'error': {'code': 'context_length_exceeded', 'message': 'private draft'}
      }));
    });
    await expectLater(
        model.stream(prompt).drain<void>(),
        throwsA(predicate((e) =>
            e.toString().contains('context_length_exceeded') &&
            !e.toString().contains('private draft'))));
  });

  test(
      'streams text once and sends the selected URL, model, history and images',
      () async {
    model = ResponsesChatModel(config.copyWith(
      reasoningEffort: AiReasoningEffort.high,
      maxTokens: 512,
    ));
    serve((request) {
      expect(request.method, 'POST');
      expect(request.uri.toString(), '/proxy/openai/v1/responses?route=local');
      expect(request.headers.value('X-Client'), 'test');
      expect(request.headers.value('Authorization'), 'Bearer fixture-key');
      _send(request.response, [
        {'type': 'response.reasoning_summary_text.delta', 'delta': 'hidden'},
        {'type': 'response.output_text.delta', 'delta': '答'},
        {'type': 'response.output_text.delta', 'delta': '案'},
        _complete([_message('答案')]),
      ]);
    });

    final stream = CancelableLangchainRunner().stream(
      model: model,
      prompt: PromptValue.chat([
        ChatMessage.system('translate'),
        ChatMessage.humanText('start'),
        ChatMessage.ai('ready', reasoningContent: 'private'),
        ChatMessage.human(ChatMessageContent.multiModal([
          ChatMessageContent.text('read'),
          ChatMessageContent.image(
            data: 'YWJj',
            mimeType: 'image/jpeg',
            imageDetail: ChatMessageContentImageDetail.high,
          ),
          ChatMessageContent.image(data: 'data:image/png;base64,ZWZn'),
          ChatMessageContent.image(data: 'https://example.invalid/test.png'),
        ])),
      ]),
    );
    expect(await stream.toList(), ['答', '答案']);
    expect(requests.single, {
      'model': 'test-model',
      'stream': true,
      'store': false,
      'reasoning': {'effort': 'high'},
      'max_output_tokens': 512,
      'input': [
        {'role': 'system', 'content': 'translate'},
        {'role': 'user', 'content': 'start'},
        {'role': 'assistant', 'content': 'ready'},
        {
          'role': 'user',
          'content': [
            {'type': 'input_text', 'text': 'read'},
            {
              'type': 'input_image',
              'image_url': 'data:image/jpeg;base64,YWJj',
              'detail': 'high'
            },
            {
              'type': 'input_image',
              'image_url': 'data:image/png;base64,ZWZn',
              'detail': 'auto'
            },
            {
              'type': 'input_image',
              'image_url': 'https://example.invalid/test.png',
              'detail': 'auto'
            },
          ],
        },
      ],
    });
  });

  test(
      'runner replays reasoning and interleaved calls once, followed by matched outputs',
      () async {
    final reasoning = {
      'type': 'reasoning',
      'id': 'rs_fixture',
      'encrypted_content': 'opaque',
      'summary': [],
    };
    final calls = <String>[];
    final tool = Tool.fromFunction<String, String>(
      name: 'lookup',
      description: 'Look up a book',
      inputJsonSchema: {
        'type': 'object',
        'properties': {
          'input': {'type': 'string'}
        },
        'required': ['input']
      },
      func: (input) {
        calls.add(input);
        return 'found $input';
      },
    );
    serve((request) {
      switch (requests.length) {
        case 1:
          _send(request.response, [
            {
              'type': 'response.output_item.done',
              'output_index': 0,
              'item': reasoning
            },
            for (final n in [1, 2])
              {
                'type': 'response.output_item.added',
                'output_index': n,
                'item': _call(n, '')
              },
            for (final n in [1, 2])
              {
                'type': 'response.function_call_arguments.delta',
                'output_index': n,
                'delta': '{"input":"'
              },
            for (final n in [2, 1])
              {
                'type': 'response.function_call_arguments.delta',
                'output_index': n,
                'delta': '$n"}'
              },
            {
              'type': 'response.function_call_arguments.done',
              'output_index': 1,
              'arguments': '{"input":"1"}'
            },
            _complete(),
          ]);
        case 2:
          final call = _call(3, '{"input":"3"}');
          _send(request.response, [
            {
              'type': 'response.output_item.done',
              'output_index': 0,
              'item': call
            },
            _complete([call]),
          ]);
        default:
          request.response.write(jsonEncode({
            'status': 'completed',
            'output': [_message('done')],
          }));
      }
    });
    final updates = await CancelableLangchainRunner()
        .streamAgent(
          model: model,
          tools: [tool],
          history: [],
          systemMessage: ChatMessage.system('assistant'),
          input: 'search',
          maxIterations: 4,
        )
        .toList();
    expect(calls, ['1', '2', '3']);
    expect(updates.last, contains('reply'));
    expect(updates.join(), isNot(contains('opaque')));
    expect(requests, hasLength(3));
    for (final request in requests) {
      expect(request['store'], isFalse);
      expect(request['include'], ['reasoning.encrypted_content']);
      expect(request.containsKey('previous_response_id'), isFalse);
      expect(request['tools'], [
        {
          'type': 'function',
          'name': 'lookup',
          'description': tool.description,
          'parameters': tool.inputJsonSchema,
          'strict': false,
        },
      ]);
    }
    expect(requests[1]['input'], [
      {'role': 'system', 'content': 'assistant'},
      {'role': 'user', 'content': 'search'},
      reasoning,
      _call(1, '{"input":"1"}'),
      _call(2, '{"input":"2"}'),
      for (final n in [1, 2])
        {
          'type': 'function_call_output',
          'call_id': 'call_$n',
          'output': 'found $n'
        },
    ]);
    expect(requests[2]['input'], [
      ...requests[1]['input'] as List,
      _call(3, '{"input":"3"}'),
      {
        'type': 'function_call_output',
        'call_id': 'call_3',
        'output': 'found 3'
      },
    ]);
  });

  test(
      'each subsequent request budgets its tool observations and keeps paired call IDs',
      () async {
    final tool = Tool.fromFunction<String, String>(
      name: 'lookup',
      description: 'Look up a book',
      inputJsonSchema: {
        'type': 'object',
        'properties': {
          'input': {'type': 'string'}
        },
      },
      func: (input) => 'passage $input ${'长' * 1500}',
    );
    serve((request) {
      final number = requests.length;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          if (number < 3)
            _call(number, '{"input":"$number"}')
          else
            _message('done'),
        ],
      }));
    });
    final history = [
      ChatMessage.humanText('old'),
      ChatMessage.ai('old answer')
    ];
    final updates = await CancelableLangchainRunner()
        .streamAgent(
          window: const AiContextWindow(1024),
          model: model,
          tools: [tool],
          history: history,
          systemMessage: ChatMessage.system('assistant'),
          input: 'search',
          maxIterations: 4,
        )
        .toList();
    expect(updates.last, contains('<reply'));
    expect(requests, hasLength(3));
    expect((requests.first['input'] as List), hasLength(4));
    for (final (i, request) in requests.skip(1).indexed) {
      final input = request['input'] as List;
      expect(input.take(2), [
        {'role': 'system', 'content': 'assistant'},
        {'role': 'user', 'content': 'search'},
      ]);
      for (var n = 1; n <= i + 1; n++) {
        expect(input[2 * n]['call_id'], 'call_$n');
        expect(input[2 * n + 1]['call_id'], 'call_$n');
        expect(input[2 * n + 1]['output'], endsWith('[tool result truncated]'));
      }
      expect(input.last['output'], startsWith('passage ${i + 1}'));
    }
    expect(history[1].contentAsString, 'old answer');
  });

  test('supports JSON responses to both streaming and non-streaming requests',
      () async {
    model = ResponsesChatModel(config.copyWith(
      baseUrl: 'http://127.0.0.1:${server.port}/custom/openai/',
    ));
    serve((request) {
      expect(request.uri.path, '/custom/openai/responses');
      request.response.headers.contentType = ContentType.json;
      request.response.write(const JsonEncoder.withIndent('  ').convert({
        'id': 'resp_json',
        'output': [_message('result')],
        'usage': {
          'input_tokens': 7,
          'output_tokens': 2,
          'total_tokens': 9,
          'input_tokens_details': {'cached_tokens': 4},
        },
      }));
    });
    expect((await model.stream(prompt).single).output.content, 'result');
    final result = await model.invoke(prompt);
    expect(result.id, 'resp_json');
    expect(result.usage.totalTokens, 9);
    expect(result.metadata['cacheReadTokens'], 4);
    expect(result.output.content, 'result');
    expect(requests.map((request) => request['stream']), [true, false]);
  });

  test(
      'reports HTTP, protocol and partial stream failures without echoing user data',
      () async {
    serve((request) {
      switch (requests.length) {
        case 1:
          request.response.statusCode = 401;
          request.response.write('fixture-key');
        case 2:
          _send(request.response, [
            {'type': 'error', 'message': 'fixture-key'}
          ]);
        case 3:
          _send(request.response, [
            {
              'type': 'response.failed',
              'response': {
                'error': {'message': 'fixture-key'}
              }
            }
          ]);
        case 4:
          _send(request.response, [
            {'type': 'response.output_text.delta', 'delta': 'partial'},
            {'type': 'response.incomplete'},
          ]);
        case 5:
          _send(request.response, [
            {
              'type': 'response.output_item.done',
              'output_index': 0,
              'item': _call(1, '{}')
            },
          ]);
        case 6:
          _send(request.response, [
            _complete([_call(1, 'fixture-key')])
          ]);
      }
    });
    for (var n = 1; n <= 6; n++) {
      await expectLater(
        model.stream(prompt).drain<void>(),
        throwsA(predicate<Object>((error) =>
            error.toString().startsWith('OpenAI Responses:') &&
            !error.toString().contains('fixture-key') &&
            (n != 1 || error.toString().contains('401')))),
      );
    }
  });

  test('cancelling while waiting for the first byte closes the connection',
      () async {
    final socket = Completer<Socket>();
    server.listen((request) async {
      await request.drain<void>();
      socket.complete(await request.response.detachSocket(writeHeaders: false));
    });
    final subscription =
        model.stream(prompt).listen((_) => fail('Unexpected output'));
    final peer = await socket.future;
    addTearDown(peer.destroy);
    final closed = peer.drain<void>();
    await subscription.cancel().timeout(const Duration(seconds: 2));
    await closed.timeout(const Duration(seconds: 2));
  });
}
