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
    // The rate-limit notice needs a binding. Only use the loopback servers
    // below for real HTTP, without the widget test binding's 400 stub.
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = previous);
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
    expect(chat.progress.value, (requests: 5, retries: 3));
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
    expect(chat.progress.value, (requests: 6, retries: 5));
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

  test('only a single bare or fenced JSON result may replace a snapshot',
      () async {
    final original = turns(7);
    final chat = ConversationCompaction('blocks', provider, original);
    String block(String json, [String tag = 'json']) =>
        '```$tag\r\n$json\r\n```';
    final ok = answer(1, text: 'keep');
    for (final accepted in [ok, block(ok), block(ok, 'JSON'), block(ok, '')]) {
      expect(
          await chat.compact(
              current: () => true,
              rebuild: true,
              request: (_) async => accepted),
          isTrue);
      expect(chat.saved!.notes.single.text, 'keep');
    }
    for (final invalid in [
      'Here is a note: ${block(ok)}',
      '${block(ok)}\n${block(ok)}',
      '${block(ok)} trailing text',
      block(ok, 'dart'),
      block(answer(2)),
      block(answer(1, kind: 'fiction')),
      block('{"notes":[{"turn":1,"text":"oops"}]}'),
      block(
          '{"notes":[{"turn":1,"text":"oops","kind":"source"}],"supersedes":null}'),
      block(answer(1, kind: 'correction', supersedes: [0])),
    ]) {
      expect(
          await chat.compact(
              current: () => true,
              rebuild: true,
              request: (_) async => invalid),
          isFalse,
          reason: invalid);
      expect(chat.lastFailure, CompactFailure.invalid);
      expect(chat.saved!.notes.single.text, 'keep');
      expect(chat.messages, same(original));
    }
  });

  test(
      'failed automatic requests preserve only a reason and allow a fresh attempt',
      () async {
    await const CompactionOptions(enabled: true).save();
    final original = turns(7);
    final chat = ConversationCompaction('error', provider, original);
    for (final sample in [
      (StateError('401 private-token'), CompactFailure.authentication),
      (StateError('429 private-token'), CompactFailure.rateLimit),
      (const SocketException('private-token'), CompactFailure.network),
      (TimeoutException('private-token'), CompactFailure.timeout),
    ]) {
      expect(
          await chat.schedule(
              current: () => true,
              inputTokens: 250000,
              request: (_) async => throw sample.$1),
          isFalse);
      final reopened = ConversationCompaction('error', provider, original);
      expect(reopened.lastFailure, sample.$2);
      expect(reopened.automatic, isTrue);
      expect(reopened.running, isFalse);
      expect(reopened.hasSnapshot, isFalse);
      expect(reopened.context, same(original));
      expect(Prefs().prefs.getString('${localChatSummaryPrefix}error'),
          isNot(contains('private-token')));
    }
    expect(
        await chat.schedule(
            current: () => true,
            inputTokens: 250000,
            request: (_) async => answer(1)),
        isTrue);
    expect(chat.lastFailure, isNull);
  });

  test('the tighter material or model budget limits each request and output',
      () async {
    final small = provider.copyWith(modelContextLimits: {'text': 1024});
    for (final target in [provider, small]) {
      const config = CompactionOptions(material: 1024, batch: 32, recent: 1);
      await config.save();
      final window = AiContextWindow.forProvider(target);
      final budget = config.budgetFor(target);
      final chat = ConversationCompaction(
          target.model + budget.limit.toString(),
          target,
          turns(9, length: 270));
      expect(budget.material, lessThanOrEqualTo(1024));
      expect(budget.output, target == small ? 256 : 8192);
      final requests = <int>[];
      expect(
          await chat.compact(
              current: () => true,
              request: (prompt) async {
                final cost = prompt
                    .map(AiContextWindow.messageCost)
                    .reduce((a, b) => a + b);
                expect(cost, lessThanOrEqualTo(window.inputTokens));
                expect(AiContextWindow.estimate(prompt.last.contentAsString),
                    lessThanOrEqualTo(budget.material + 12));
                requests.add(batch(prompt).length);
                return answer(batch(prompt).first['turn']);
              }),
          isTrue);
      expect(requests.length, greaterThan(1));
      expect(requests.reduce((a, b) => a + b), 8);
      expect(chat.progress.value, (requests: requests.length, retries: 0));
    }
    final huge =
        ConversationCompaction('too_big', small, turns(2, length: 800));
    expect(
        await huge.compact(
            current: () => true, request: (_) async => fail('over budget')),
        isFalse);
    expect(huge.lastFailure, CompactFailure.overBudget);
    expect(huge.hasSnapshot, isFalse);
    final longReply =
        ConversationCompaction('output', small, turns(2, length: 330));
    expect(
        await longReply.compact(
            current: () => true,
            request: (_) async => answer(1, text: '文' * 257)),
        isFalse);
    expect(longReply.lastFailure, CompactFailure.output);
  });

  test('recall reflects only the current request after the final hard limit',
      () async {
    await const CompactionOptions(recall: true, recent: 1).save();
    final source = turns(5)..[0] = ChatMessage.humanText('The greenhouse');
    final chat = ConversationCompaction('r', provider, source);
    expect(
        await chat.compact(
            current: () => true, request: (_) async => answer(1)),
        isTrue);
    final follow = ChatMessage.humanText('greenhouse');
    final next = [...source, follow, ChatMessage.ai('done')];
    final current = ConversationCompaction('r', provider, next);
    final prepared = [...chat.contextFor('greenhouse'), follow];
    chat.trackRecall(prepared, overhead: 0);
    expect(current.recalled.single.reader, 'The greenhouse');
    expect(current.recalled.single.turn, 1);
    expect(current.recalled.single.assistant, isNot(contains('private')));
    expect(ConversationCompaction('other', provider, next).recalled, isEmpty);
    final edited = [...next]..[0] = ChatMessage.humanText('new text');
    expect(ConversationCompaction('r', provider, edited).recalled, isEmpty);
    final differentQuestion = [...next]..[source.length] =
        ChatMessage.humanText('wrong question');
    expect(ConversationCompaction('r', provider, differentQuestion).recalled,
        isEmpty);
    chat.trackRecall(prepared,
        overhead: AiContextWindow.forProvider(provider).inputTokens - 300);
    expect(current.recalled, isEmpty);
    expect(current.saved!.notes.single.text, 'note');
    chat.trackRecall(prepared, overhead: 0);
    await current.clear();
    expect(current.recalled, isEmpty);
  });

  test('an empty draft stays in history but is never summarized or replayed',
      () async {
    await const CompactionOptions(recent: 2, recall: true).save();
    final source = turns(6)
      ..[2] = ChatMessage.humanText('unsent private question')
      ..[3] = ChatMessage.ai('')
      ..[8] = ChatMessage.humanText('second unsent')
      ..[9] = ChatMessage.ai('');
    final chat = ConversationCompaction('draft', provider, source);
    expect(chat.canCompact, isTrue);
    expect(chat.end, 6);
    expect(chat.context, hasLength(8));
    final turnsSent = <int>[];
    expect(
        await chat.compact(
            current: () => true,
            request: (prompt) async {
              final rows = batch(prompt);
              expect(rows, hasLength(1));
              expect(prompt.last.contentAsString, isNot(contains('unsent')));
              turnsSent.add(rows.single['turn']);
              return answer(rows.single['turn']);
            }),
        isTrue);
    expect(turnsSent, [1, 3]);
    expect(chat.saved!.notes.map((n) => n.turn), [1, 3]);
    final prepared = chat.contextFor('unsent');
    expect(prepared.skip(2), [source[6], source[7], source[10], source[11]]);
    expect(prepared[1].contentAsString, isNot(contains('unsent')));
    expect(source, hasLength(12));
    expect(source[2].contentAsString, 'unsent private question');
    expect(
        ConversationCompaction(
                'partial',
                provider,
                [...source]..[3] =
                    const AIChatMessage(content: '', reasoningContent: 'work'))
            .supported,
        isFalse);
  });

  test('a per-request timeout releases both configured background slots',
      () async {
    await const CompactionOptions(enabled: true, concurrency: 2, timeout: 1)
        .save();
    final pending = Completer<String>();
    final chats = [
      for (final id in ['a', 'b', 'c'])
        ConversationCompaction(id, provider, turns(7)),
    ];
    Future<bool> start(ConversationCompaction chat) => chat.schedule(
        current: () => true,
        inputTokens: 250000,
        request: (_) => pending.future);
    final one = start(chats[0]);
    final two = start(chats[1]);
    expect(chats[0].running && chats[1].running, isTrue);
    expect(await start(chats[2]), isFalse);
    expect(await one, isFalse);
    expect(await two, isFalse);
    expect(chats[0].lastFailure, CompactFailure.timeout);
    expect(chats[1].lastFailure, CompactFailure.timeout);
    final retry = start(chats[2]);
    pending.complete(answer(1));
    expect(await retry, isTrue);
    expect(chats[0].saved, isNull);
    expect(chats[1].saved, isNull);
  });

  test('queued compaction checks the original destination again before sending',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      await request.drain<void>();
      requests++;
      request.response.write(jsonEncode({
        'status': 'completed',
        'output_text': answer(1),
      }));
      await request.response.close();
    });
    final target = provider.copyWith(
      url: 'http://127.0.0.1:${server.port}/v1',
      apiKeys: [const AiApiKey(id: 'k', key: 'local')],
    );
    Prefs().saveAiProviders([target]);
    Prefs().aiRpm = 1;
    final first = ConversationCompaction('one', target, turns(7));
    expect(await first.compact(current: () => true), isTrue);
    final next = ConversationCompaction('two', target, turns(7));
    final queued = next.compact(current: () => true);
    await Future<void>.delayed(Duration.zero);
    expect(next.progress.value.requests, 1);
    Prefs().saveAiProviders([target.copyWith(enabled: false)]);
    Prefs().aiRpm = 0;
    expect(await queued.timeout(const Duration(seconds: 4)), isFalse);
    expect(next.lastFailure, CompactFailure.unavailable);
    expect(next.saved, isNull);
    expect(requests, 1);
  });
}
