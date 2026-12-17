import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/conversation_compaction.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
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
  String answer(int turn,
          {String text = 'note',
          String kind = 'reader',
          List<int> supersedes = const []}) =>
      jsonEncode({
        'notes': [
          {'turn': turn, 'text': text, 'kind': kind}
        ],
        'supersedes': supersedes,
      });
  List<dynamic> batch(List<ChatMessage> prompt) =>
      jsonDecode(prompt.last.contentAsString)['turns'];
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('default limits and legacy local opt-in, independent pause and clear',
      () async {
    final config = CompactionOptions.read();
    expect([
      config.trigger,
      config.release,
      config.recent,
      config.output,
      config.material,
      config.batch,
      config.retries,
      config.timeout,
      config.concurrency
    ], [
      90,
      37.5,
      6,
      8192,
      60000,
      8,
      2,
      600,
      1
    ]);
    expect(config.recall, isFalse);
    expect(config.effort, AiReasoningEffort.auto);
    final chat = ConversationCompaction('one', provider, turns(9));
    expect(chat.automatic, isFalse);
    expect(chat.budget, 256000);
    expect(chat.shouldCompact('字' * 260000), isFalse);
    await Prefs().prefs.setInt(
        '$localChatBudgetPrefix${AiContextWindow.target(provider)}', 8192);
    expect(chat.automatic, isTrue);
    expect(chat.shouldCompact('', inputTokens: 7372), isFalse);
    expect(chat.shouldCompact('', inputTokens: 7373), isTrue);
    expect(chat.shouldCompact('', inputTokens: 1, overhead: 8192), isFalse);
    expect(chat.shouldCompact('', overhead: 8192), isTrue);
    await chat.setPaused(true);
    await chat.clear();
    expect(chat.automatic, isFalse);
    expect(chat.hasSnapshot, isFalse);
    expect(ConversationCompaction('two', provider, chat.messages).automatic,
        isTrue);
    expect(
        ConversationCompaction(
                'two', provider.copyWith(model: 'chat'), turns(8))
            .automatic,
        isFalse);
    await chat.setPaused(false);
    expect(chat.automatic, isTrue);
    await const CompactionOptions(enabled: false).save();
    expect(chat.automatic, isFalse);
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.keys.where((key) => key.startsWith('localChat')), isEmpty);
  });

  test(
      'incremental typed notes keep actual source turns, corrections supersede earlier claims',
      () async {
    final original = turns(9);
    final chat = ConversationCompaction('one', provider, original);
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              final rows = batch(prompt);
              expect(rows.length, 3);
              expect(rows[0]['reader'], 'Question 1');
              expect(rows[2]['turn'], 3);
              expect(prompt.last.contentAsString, isNot(contains('private')));
              return '<think>ignore</think>${answer(2, text: "Old view")}';
            }),
        isTrue);
    expect(chat.saved?.count, 6);
    expect(chat.saved?.notes.single.kind, CompactKind.reader);
    expect(chat.context.skip(2), original.skip(6));
    expect(original.length, 18);
    final longer = ConversationCompaction('one', provider, turns(10));
    expect(
        await longer.compact(
            current: () => true,
            request: (prompt) async {
              final data = jsonDecode(prompt.last.contentAsString);
              expect(data['previousNotes'].single['text'], 'Old view');
              expect(data['turns'].length, 1);
              expect(data['turns'][0]['turn'], 4);
              return answer(4,
                  text: 'Corrected', kind: 'correction', supersedes: [0]);
            }),
        isTrue);
    expect(longer.saved?.count, 8);
    expect(longer.saved?.notes.single.turn, 4);
    expect(longer.saved?.notes.single.kind, CompactKind.correction);
    expect(longer.context[1].contentAsString, isNot(contains('Old view')));
    await longer.clear();
    expect(longer.context, longer.messages);
  });

  test('compressing a picture thread sends only text and turn references',
      () async {
    final original = turns(8)
      ..[0] = ChatMessage.human(ChatMessageContent.multiModal([
        ChatMessageContent.text('Where is the ferry?'),
        ChatMessageContent.image(data: 'private-inline-image'),
      ]))
      ..[2] = ChatMessage.human(
          ChatMessageContent.image(data: 'https://private.example/old'))
      ..[12] = ChatMessage.human(
          ChatMessageContent.image(data: 'anx-img-cache://private'));
    final chat = ConversationCompaction('images', provider, original);
    expect(chat.canCompact, isTrue);
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              final rows = batch(prompt);
              expect(rows[0]['reader'], contains('Where is the ferry?'));
              expect(rows[0]['reader'], contains('turn 1'));
              expect(rows[1]['reader'], contains('turn 2'));
              expect(rows.toString(), isNot(contains('private')));
              return answer(1);
            }),
        isTrue);
    expect(chat.saved?.count, 4);
    expect(chat.context.any(hasChatMessageImages), isFalse);
    expect(
        chat.context.map(chatMessageDisplayContent).join(), contains('turn 7'));
    expect(chat.context.map(chatMessageDisplayContent).join(),
        isNot(contains('anx-img-cache')));
    expect(original.where(hasChatMessageImages), hasLength(3));
  });

  test(
      'edited inputs, images, other sessions, service changes and stale requests never reuse a summary',
      () async {
    final original = turns(8);
    final chat = ConversationCompaction('one', provider, original);
    expect(
        await chat.compact(
            current: () => false, request: (_) async => fail('inactive')),
        isFalse);
    await chat.compact(current: () => true, request: (_) async => answer(1));
    final edited = [...original]..[0] = ChatMessage.humanText('changed');
    final changed = ConversationCompaction('one', provider, edited);
    expect(changed.saved, isNull);
    expect(changed.context, same(edited));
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
    expect(ConversationCompaction('one', provider, image).saved, isNull);
    expect(
        ConversationCompaction('one', provider, turns(6)).canCompact, isFalse);
    for (final invalid in [
      ' ',
      '{}',
      answer(10),
      answer(1, kind: 'fiction'),
      answer(2, kind: 'decision', supersedes: [22])
    ]) {
      expect(
          await chat.compact(
              current: () => true,
              rebuild: true,
              request: (_) async => invalid),
          isFalse);
      expect(chat.saved?.notes.single.text, 'note');
    }
    await chat.compact(
        current: () => true,
        rebuild: true,
        request: (_) async {
          await chat.clear();
          return answer(1, text: 'stale');
        });
    expect(chat.saved, isNull);
  });

  test(
      'request splitting, retry bound and atomic failure after a successful batch',
      () async {
    await const CompactionOptions(batch: 32, retries: 5).save();
    final chat = ConversationCompaction('one', provider, turns(40));
    final sizes = <int>[];
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              final rows = batch(prompt);
              sizes.add(rows.length);
              if (sizes.length == 1) throw const AiContextTooLong();
              if (sizes.length == 2) throw TimeoutException('deadline');
              if (sizes.length == 3) return 'invalid';
              return answer(rows.first['turn']);
            }),
        isTrue);
    expect(sizes, [32, 16, 8, 4, 30]);
    expect(chat.saved?.notes.map((n) => n.turn), [1, 5]);
    sizes.clear();
    expect(
        await chat.compact(
            current: () => true,
            rebuild: true,
            request: (prompt) async {
              sizes.add(batch(prompt).length);
              return '';
            }),
        isFalse);
    expect(sizes, [32, 16, 8, 4, 2, 1]);
    var calls = 0;
    await expectLater(
        chat.compact(
            current: () => true,
            rebuild: true,
            request: (prompt) async {
              if (++calls == 1) return answer(1, text: 'partial');
              throw StateError('Authentication failed');
            }),
        throwsStateError);
    expect(calls, 2);
    expect(chat.saved!.notes.first.text, 'note');
  });

  test(
      'at most one background request by default, pausing prevents stale writes',
      () async {
    await const CompactionOptions(enabled: true).save();
    final first = ConversationCompaction('one', provider, turns(7));
    final other = ConversationCompaction('two', provider, turns(7));
    final pending = Completer<String>();
    final running = first.schedule(
        current: () => true,
        inputTokens: 230400,
        request: (_) => pending.future);
    expect(first.running, isTrue);
    expect(
        await other.schedule(
            current: () => true,
            inputTokens: 230400,
            request: (_) async => fail('busy')),
        isFalse);
    await first.setPaused(true);
    pending.complete(answer(1));
    expect(await running, isFalse);
    expect(first.saved, isNull);
    expect(
        await other.schedule(
            current: () => true,
            inputTokens: 230400,
            request: (_) async => answer(1)),
        isTrue);
    expect(other.saved, isNotNull);
  });

  test('recall is optional, ephemeral and bounded together with notes',
      () async {
    final original = turns(12)..[0] = ChatMessage.humanText('玻璃花房');
    final chat = ConversationCompaction('one', provider, original);
    await chat.compact(current: () => true, request: (_) async => answer(1));
    expect(chat.contextFor('花房是谁的')[1].contentAsString, isNot(contains('花房')));
    await const CompactionOptions(recall: true, material: 1024).save();
    final replay = chat.contextFor('花房是谁的');
    expect(replay[1].contentAsString, contains('玻璃花房'));
    expect(replay[1].contentAsString, isNot(contains('private')));
    expect(
        replay.take(2).map(AiContextWindow.messageCost).reduce((a, b) => a + b),
        lessThanOrEqualTo(1024));
    expect(chat.contextFor('无关')[1].contentAsString, isNot(contains('花房')));
    expect(chat.saved!.notes.single.text, 'note');
  });

  test(
      'dedicated provider sends independent model, effort, output and custom template',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()));
      request.response.write(jsonEncode({
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'role': 'assistant',
            'content': [
              {'type': 'output_text', 'text': answer(1)},
            ]
          }
        ],
      }));
      await request.response.close();
    });
    final target = provider.copyWith(
      id: 'compact',
      url: 'http://127.0.0.1:${server.port}/v1',
      apiKeys: [const AiApiKey(id: 'key', key: 'secret')],
      models: ['summarizer'],
    );
    await Prefs().prefs.setString('aiProviders', jsonEncode([target]));
    await const CompactionOptions(
      route: AiRoute(providerId: 'compact', model: 'summarizer'),
      effort: AiReasoningEffort.low,
      output: 444,
      template: 'Use brief notes',
    ).save();
    final chat = ConversationCompaction('one', provider, turns(9));
    expect(await chat.compact(current: () => true), isTrue);
    expect(requests.single['model'], 'summarizer');
    expect(requests.single['max_output_tokens'], 444);
    expect(requests.single['reasoning']['effort'], 'low');
    expect(jsonEncode(requests.single['input']), contains('Use brief notes'));
    await Prefs().prefs.setString('aiProviders', '[]');
    expect(await chat.compact(current: () => true, rebuild: true), isFalse);
    expect(requests, hasLength(1));
  });
  test('release limits older material while keeping the recent turn verbatim',
      () async {
    await const CompactionOptions(recent: 1, release: 10).save();
    final messages = turns(10, length: 300);
    final chat = ConversationCompaction(
        'one', provider.copyWith(modelContextLimits: {'text': 8192}), messages);
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async => jsonEncode({
                  'notes': [
                    for (final row in batch(prompt))
                      {
                        'turn': row['turn'],
                        'kind': 'source',
                        'text': '文' * 110
                      },
                  ],
                })),
        isTrue);
    expect(chat.saved!.notes, hasLength(9));
    expect(chat.context.skip(2), messages.skip(18));
    expect(chat.size, lessThanOrEqualTo(819));
    expect(chat.context[1].contentAsString, contains('"turn":9'));
    expect(chat.context[1].contentAsString, isNot(contains('"turn":1')));
    await Prefs().prefs.setString('${localChatSummaryPrefix}one', '{bad');
    expect(chat.context, same(messages));
    expect(
        await chat.compact(
            current: () => true,
            rebuild: true,
            request: (prompt) async => answer(batch(prompt).first['turn'])),
        isTrue);
    expect(chat.saved!.notes, hasLength(2));
    expect(chat.saved!.notes.last.text, 'note');
  });
}
