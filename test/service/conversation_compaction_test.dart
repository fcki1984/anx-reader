import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const provider = AiProvider(
      id: 'a',
      title: 'Reading',
      url: 'https://example.invalid/v1',
      protocol: AiProtocol.responses,
      model: 'text');
  List<ChatMessage> turns(int count, {int length = 180}) => [
        for (var i = 1; i <= count; i++) ...[
          ChatMessage.humanText('Question $i'),
          ChatMessage.ai('<think>private</think>回答 $i ${"字" * length}'),
        ]
      ];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });
  test(
      'only summarize complete older turns and keep human and assistant history unchanged',
      () async {
    final original = turns(5);
    final chat = ConversationCompaction('one', provider, original);
    expect(chat.automatic, isFalse);
    expect(chat.shouldCompact('字' * 50000), isFalse);
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              final data = jsonDecode(prompt.last.contentAsString);
              expect(data['turns'].length, 3);
              expect(data['turns'][0]['reader'], 'Question 1');
              expect(data['turns'][2]['turn'], 3);
              expect(prompt.last.contentAsString, isNot(contains('private')));
              return '<think>ignore</think>Notes';
            }),
        isTrue);
    expect(chat.saved, (count: 6, text: 'Notes'));
    expect(chat.context.skip(2), original.skip(6));
    expect(original.length, 10);
    final longer = ConversationCompaction('one', provider, turns(6));
    expect(
        await longer.compact(
            current: () => true,
            request: (prompt) async {
              final data = jsonDecode(prompt.last.contentAsString);
              expect(data['previousNotes'], 'Notes');
              expect(data['turns'].length, 1);
              expect(data['turns'][0]['turn'], 4);
              return 'More notes';
            }),
        isTrue);
    expect(longer.saved?.count, 8);
    await longer.clear();
    expect(longer.context, longer.messages);
  });

  test(
      'edited inputs, images, other sessions, service changes and stale requests never reuse a summary',
      () async {
    final original = turns(4);
    final chat = ConversationCompaction('one', provider, original);
    final stale = await chat.compact(
        current: () => false, request: (_) async => fail('inactive'));
    expect(stale, isFalse);
    await chat.compact(current: () => true, request: (_) async => 'notes');
    final edited = [...original]..[0] = ChatMessage.humanText('changed');
    expect(ConversationCompaction('one', provider, edited).saved, isNull);
    expect(
        ConversationCompaction(
                'one', provider.copyWith(model: 'other'), original)
            .saved,
        isNull);
    expect(
        ConversationCompaction('one',
                provider.copyWith(url: 'https://other.invalid'), original)
            .saved,
        isNull);
    expect(ConversationCompaction('two', provider, original).saved, isNull);
    final image = [...original]..[2] = ChatMessage.human(
        ChatMessageContent.image(data: 'test', mimeType: 'image/png'));
    expect(ConversationCompaction('one', provider, image).canCompact, isFalse);
    expect(
        ConversationCompaction('one', provider, turns(2)).canCompact, isFalse);
    expect(
        await chat.compact(
            current: () => true, rebuild: true, request: (_) async => '  '),
        isFalse);
    expect(chat.saved?.text, 'notes');
    await chat.compact(
        current: () => true,
        rebuild: true,
        request: (_) async {
          await chat.clear();
          return 'stale';
        });
    expect(chat.saved, isNull);
  });
  test('per-model budget, bounded batches, local-only storage and safe failure',
      () async {
    final chat =
        ConversationCompaction('one', provider, turns(11, length: 1200));
    // A previous release stored the model limit only while automatic
    // compaction was on. Preserve both settings when upgrading.
    await Prefs().prefs.setInt(
        '$localChatBudgetPrefix${AiContextWindow.target(provider)}', 8192);
    expect(chat.automatic, isTrue);
    expect(chat.budget, 8192);
    expect(chat.shouldCompact('next'), isTrue);
    var requests = 0;
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              expect(
                  ConversationCompaction.estimate(prompt.last.contentAsString),
                  lessThan(6300));
              return 'notes ${++requests}';
            }),
        isTrue);
    expect(requests, greaterThan(1));
    expect(chat.shouldCompact('next'), isFalse);
    expect(
        ConversationCompaction(
                'two', provider.copyWith(model: 'chat'), turns(8))
            .automatic,
        isFalse);
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.keys.where((key) => key.startsWith('localChat')), isEmpty);
    await chat.setAutomatic(false);
    expect(chat.automatic, isFalse);
    expect(chat.budget, 8192);
    await chat.setAutomatic(true);
    expect(chat.automatic, isTrue);
  });
}
