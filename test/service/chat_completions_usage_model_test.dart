import 'package:anx_reader/service/ai/ai_failure.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/service/ai/chat_completions_usage_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';

void main() {
  late HttpServer server;
  late ChatCompletionsUsageModel model;
  var endEarly = false;
  var requestCount = 0;

  setUp(() async {
    requestCount = 0;
    endEarly = false;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    model = ChatCompletionsUsageModel(
      serviceId: 'ai-provider:usage-test',
      apiKey: null,
      baseUrl: 'http://127.0.0.1:${server.port}/v1',
      defaultOptions: const ChatOpenAIOptions(model: 'usage-test'),
    );
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      expect((body['stream_options'] as Map)['include_usage'], isTrue);
      final sequence = ++requestCount;
      final id = 'completion-$sequence';
      request.response.headers.contentType =
          ContentType('text', 'event-stream');
      for (final event in [
        {
          'id': id,
          'object': 'chat.completion.chunk',
          'model': 'usage-test',
          'choices': [
            {
              'index': 0,
              'delta': {'content': 'answer-$sequence'},
              'finish_reason': null
            }
          ],
        },
        {
          'id': id,
          'object': 'chat.completion.chunk',
          'model': 'usage-test',
          'choices': [],
          'usage': {
            'prompt_tokens': 10,
            'completion_tokens': 3,
            'total_tokens': 13,
            'prompt_tokens_details': {'cached_tokens': sequence * 2},
          },
        },
      ]) {
        request.response.add(utf8.encode('data: ${jsonEncode(event)}\r\n\r\n'));
        if (endEarly) {
          await request.response.close();
          return;
        }
      }
      request.response.write('data: [DONE]\r\n\r\n');
      await request.response.close();
    });
  });

  tearDown(() async {
    model.close();
    await server.close(force: true);
  });

  test('an unfinished chat completion preserves text and reports interruption',
      () async {
    endEarly = true;
    final result = CancelableLangchainRunner().stream(
        model: model,
        prompt: PromptValue.chat([ChatMessage.humanText('test')]));
    await expectLater(
        result,
        emitsInOrder(
            ['answer-1', emitsError(AiFailure.interrupted), emitsDone]));
  });

  test('runner collects usage even when sent after the final text', () async {
    final runner = CancelableLangchainRunner();
    final text = await runner
        .stream(
          model: model,
          prompt: PromptValue.chat([ChatMessage.humanText('question')]),
        )
        .toList();
    expect(text.last, 'answer-1');
    expect(runner.usage.inputTokens, 10);
    expect(runner.usage.outputTokens, 3);
    expect(runner.usage.cacheReadTokens, 2);
  });

  test('associates cache usage to concurrent streams by response ID', () async {
    final results = await Future.wait([
      model.stream(PromptValue.chat([ChatMessage.humanText('first')])).toList(),
      model
          .stream(PromptValue.chat([ChatMessage.humanText('second')]))
          .toList(),
    ]);

    expect(results, hasLength(2));
    final cacheReads = results
        .map((events) => events
            .map((event) => event.metadata['cacheReadTokens'])
            .whereType<int>()
            .single)
        .toSet();
    expect(cacheReads, {2, 4});
    expect(results.map((events) => events.last.usage.promptTokens),
        everyElement(10));
    expect(results.map((events) => events.last.usage.responseTokens),
        everyElement(3));
  });
}
