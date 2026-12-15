import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/widgets/reading_page/style_widget.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  final entry = AiChatHistoryEntry(
    id: 'one',
    createdAt: 1,
    updatedAt: 1,
    serviceId: 'offline',
    model: 'chat',
    completed: true,
    messages: [
      ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text(
            '[Focus: chapter]\n[Book]\n> First quote\n> Second quote\n\nWhy?'),
        ChatMessageContent.image(data: 'image-payload', mimeType: 'image/png'),
      ])),
      ChatMessage.ai('<think>Private reasoning</think>\nFirst answer'),
      ChatMessage.humanText('Other question'),
      ChatMessage.ai('Second answer'),
    ],
  );

  test('local title is immediately available and manual edits win', () {
    expect(Prefs().autoChatTitles, isFalse);
    expect(ConversationTitle.display(entry), 'Why?');
    final named = entry.copyWith(generatedTitle: 'AI');
    expect(ConversationTitle.display(named), 'AI');
    expect(
        ConversationTitle.display(named.copyWith(customTitle: 'Mine')), 'Mine');
  });

  test('title requests only use short text from the first exchange', () {
    final prompt = ConversationTitle.prompt(entry);
    expect(prompt, hasLength(2));
    expect(jsonDecode(prompt.last.contentAsString),
        {'question': 'Why?', 'answer': 'First answer'});
    expect(
        ConversationTitle.prompt(entry.copyWith(messages: [
          ChatMessage.humanText('> quote'),
          ChatMessage.ai('Answer'),
        ])),
        isEmpty);
    expect(
        ConversationTitle.prompt(
            entry.copyWith(messages: [entry.messages.first])),
        isEmpty);
    final longer = entry.copyWith(messages: [
      ChatMessage.humanText('q' * 300),
      ChatMessage.ai('a' * 500)
    ]);
    expect(jsonDecode(ConversationTitle.prompt(longer).last.contentAsString),
        {'question': 'q' * 200, 'answer': 'a' * 240});
  });

  test('title is a short plain line without reasoning', () {
    expect(
        ConversationTitle.clean('<think>Hidden</think>\n标题：“书信”\nrest'), '书信');
    expect(ConversationTitle.clean('<think>Hidden'), isEmpty);
    expect(ConversationTitle.clean('{"title":"No"}'), isEmpty);
    expect(ConversationTitle.clean('📖' * 65), '📖' * 48);
  });

  test('one JSON response gives a title and compact reusable tags', () {
    final system = ConversationTitle.prompt(entry).first.contentAsString;
    expect(system, contains('"tags"'));
    final result = ConversationTitle.parse('<think>hidden</think>\n```json\n'
        '{"title":"家书", "tags":["#书信","Writing","WRITING","  交流 ",42,"第四项"]}\n```');
    expect(result.title, '家书');
    expect(result.tags, ['书信', 'Writing', '交流']);
    expect(ConversationTitle.parse('Plain title').title, 'Plain title');
    expect(ConversationTitle.parse('{"title":"broken').title, isEmpty);
    expect(ConversationTitle.parse('{"title":null,"tags":"诗歌，语法"}').tags,
        ['诗歌', '语法']);
    expect(ConversationTitle.parse('<think>Secret').tags, isEmpty);
    expect(ConversationTitle.parse('{"tags":["${'x' * 100}"]}').tags, isEmpty);
  });

  test('title generation uses the original model or the explicit title route',
      () async {
    Prefs().saveAiProviders([
      const AiProvider(
        id: 'offline',
        title: 'Local',
        url: 'http://127.0.0.1:1/v1',
        protocol: AiProtocol.openai,
        model: 'default',
        models: ['default', 'chat', 'small'],
        apiKeys: [AiApiKey(id: 'k', key: 'dummy')],
      )
    ]);
    expect(ConversationTitle.target(entry)?.model, 'chat');
    await setAiRoute(
        AiScenario.title, const AiRoute(providerId: 'offline', model: 'small'));
    expect(ConversationTitle.target(entry)?.model, 'small');
    await setAiRoute(
        AiScenario.title, const AiRoute(providerId: 'gone', model: 'small'));
    expect(ConversationTitle.target(entry), isNull);
  });

  test('curl keeps an older reader compatible and respects e-ink mode',
      () async {
    final prefs = Prefs();
    prefs.pageTurnStyle = PageTurn.curl;
    expect(prefs.pageTurnStyle, PageTurn.curl);
    expect(prefs.prefs.getString('pageTurnStyle'), 'slide');
    await prefs.prefs.setBool('eInkMode', true);
    expect(prefs.pageTurnStyle, PageTurn.noAnimation);
    await prefs.prefs.setBool('eInkMode', false);
    expect(prefs.pageTurnStyle, PageTurn.curl);
    prefs.pageTurnStyle = PageTurn.slide;
    expect(prefs.pageTurnStyle, PageTurn.slide);
    await prefs.prefs.setString('pageTurnStyle', 'newStyle');
    expect(prefs.pageTurnStyle, PageTurn.slide);
  });
}
