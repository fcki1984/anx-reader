import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/chat_citation.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/tools.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const provider = AiProvider(
    id: 'local',
    title: 'Local',
    url: 'https://unused.invalid',
    protocol: AiProtocol.responses,
    model: 'small',
    models: ['small', 'large'],
    apiKeys: [AiApiKey(id: 'test', key: 'test')],
    modelContextLimits: {'small': 1024, 'large': 16000},
  );
  test('only explicit per-model settings override 256000 tokens', () {
    expect(AiContextWindow.defaultLimit, 256000);
    expect(AiContextWindow.forProvider(provider).limit, 1024);
    expect(AiContextWindow.forProvider(provider.copyWith(model: 'large')).limit,
        16000);
    final imported = AiProvider.fromJson({
      ...provider.toJson(),
      'context_length': 32000,
      'context_window': 65536
    });
    expect(AiContextWindow.forProvider(imported).limit, 1024);
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('provider accepts older settings and isolates invalid imported limits',
      () {
    final original = provider.toJson();
    expect(
        AiProvider.fromJson(original..remove('modelContextLimits'))
            .modelContextLimits,
        isEmpty);
    final imported = AiProvider.fromJson({
      ...original,
      'modelContextLimits': {
        'large': 4096,
        'broken': -2,
        'wrong type': '4096',
      }
    });
    expect(imported.modelContextLimits, {'large': 4096});
    expect(AiContextWindow.forProvider(imported).limit,
        AiContextWindow.defaultLimit);
  });

  test(
      'automatic compaction counts the system, selected materials and tools independently of the model limit',
      () async {
    final chat = ConversationCompaction('one', provider, [
      for (var i = 0; i < 7; i++) ...[
        ChatMessage.humanText('Q $i'),
        ChatMessage.ai('A $i'),
      ],
    ]);
    expect(chat.automatic, isFalse);
    await const CompactionOptions(enabled: true).save();
    expect(chat.shouldCompact('question'), isFalse);
    expect(chat.shouldCompact('question', overhead: 800), isTrue);
    await chat.setPaused(true);
    expect(chat.budget, 1024);
    expect(chat.shouldCompact('question', overhead: 800), isFalse);
  });

  test(
      'the prompt includes tool schemas and calls, preserves IDs and trims observations only for the request',
      () {
    const window = AiContextWindow(1024);
    final params = {'type': 'object', 'description': '注' * 40};
    final tool =
        ToolSpec(name: 'books', description: 'search', inputJsonSchema: params);
    final charge = AiContextWindow.toolCost([tool]);
    expect(charge, greaterThan(40));
    final prompt = [
      ChatMessage.system('reader preferences'),
      ChatMessage.humanText('where?'),
      const AIChatMessage(content: '', toolCalls: [
        AIChatMessageToolCall(
            id: 'first',
            name: 'books',
            argumentsRaw: '{"book": "id"}',
            arguments: {'book': 'id'}),
        AIChatMessageToolCall(
            id: 'second', name: 'books', argumentsRaw: '{}', arguments: {}),
      ]),
      ChatMessage.tool(toolCallId: 'first', content: '书摘😀' * 800),
      ChatMessage.tool(toolCallId: 'second', content: 'more'),
    ];
    final bounded = window.fit(prompt, tools: charge);
    expect(bounded.take(3), prompt.take(3));
    expect((bounded[3] as ToolChatMessage).toolCallId, 'first');
    expect(bounded[3].contentAsString, endsWith('[tool result truncated]'));
    expect(bounded.last, same(prompt.last));
    expect(prompt[3].contentAsString, '书摘😀' * 800);
    final total = bounded.fold<int>(charge + window.replyTokens,
        (sum, msg) => sum + AiContextWindow.messageCost(msg));
    expect(total, lessThanOrEqualTo(window.limit));
  });

  test(
      'switching models recomputes transmitted history and answer tokens while keeping source messages',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      final data = jsonDecode(await utf8.decoder.bind(request).join())
          as Map<String, dynamic>;
      requests.add(data);
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': 'done'},
            ]
          }
        ],
      }));
      await request.response.close();
    });
    final target = provider.copyWith(url: 'http://127.0.0.1:${server.port}/v1');
    final original = [
      ChatMessage.system('style'),
      ChatMessage.humanText('old turn'),
      ChatMessage.ai('答' * 640),
      ChatMessage.humanText('More?'),
      ChatMessage.ai('citation [1]'),
      ChatMessage.system('note for this turn'),
      ChatMessage.humanText('quote: ${'文' * 200}'),
    ];
    for (final model in ['small', 'large']) {
      expect(
          await aiGenerateStream(original,
                  explicitProvider: target.copyWith(model: model))
              .last,
          'done');
    }
    final small = requests[0];
    final large = requests[1];
    expect(small['max_output_tokens'], 256);
    expect(large['max_output_tokens'], 4000);
    expect((small['input'] as List).map((m) => m['content']), [
      'style',
      'More?',
      'citation [1]',
      'note for this turn',
      original.last.contentAsString,
    ]);
    expect((large['input'] as List).map((m) => m['content']),
        original.map((m) => m.contentAsString));
    expect(original.length, 7);
    expect(original[4].contentAsString, 'citation [1]');
    await expectLater(
        aiGenerateStream([ChatMessage.humanText('文' * 800)],
                explicitProvider: target)
            .last,
        throwsA(isA<AiContextTooLong>()));
    expect(requests, hasLength(2));
  });

  test(
      'hard limit identifies the largest mandatory part after evicting old turns',
      () async {
    const window = AiContextWindow(1024);
    final hugeHistory = [
      ChatMessage.humanText('字' * 6000),
      ChatMessage.ai('old')
    ];
    final image = ChatMessage.human(ChatMessageContent.multiModal([
      ChatMessageContent.text('看图'),
      ChatMessageContent.image(data: 'YQ==', mimeType: 'image/png'),
    ]));
    Matcher largest(AiContextPart part, int tokens) =>
        throwsA(isA<AiContextTooLong>()
            .having((e) => e.largest, 'source', part)
            .having((e) => e.tokens, 'cost', tokens));
    expect(() => window.fit([...hugeHistory, image]),
        largest(AiContextPart.images, 1024));
    expect(() => window.fit([...hugeHistory, ChatMessage.humanText('問' * 776)]),
        largest(AiContextPart.input, 776));
    expect(
        () => window
            .fit([...hugeHistory, ChatMessage.humanText('問')], tools: 800),
        largest(AiContextPart.tools, 800));
    final quote = ChatCitation('甲', '段' * 780);
    const pins = ChatPins('one');
    await pins.update({quote.id});
    final original = [
      ChatMessage.humanText(ChatCitation.attach('问', [quote])),
      ChatMessage.ai('答'),
      ChatMessage.humanText('再问'),
    ];
    expect(() => pins.protect(original, [original.last], window, 0),
        largest(AiContextPart.pins, AiContextWindow.estimate(quote.block)));
    expect(() => pins.protect(original, [original.first], window, 0),
        largest(AiContextPart.pins, AiContextWindow.estimate(quote.block)));
    final bigger = ChatCitation('两', '字' * 1100);
    final old = ChatMessage.humanText(ChatCitation.attach('old', [bigger]));
    await pins.update({bigger.id});
    expect(() => pins.protect([old, image], [image], window, 0),
        largest(AiContextPart.pins, AiContextWindow.estimate(bigger.block)));
    await pins.update({});
    expect(
        () => window.fit([original.first]),
        largest(AiContextPart.input,
            AiContextWindow.estimate(original.first.contentAsString)));
  });
}
