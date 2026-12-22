import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_detail_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/ai_request_queue.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/service/ai/follow_up_suggestions.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/widgets/ai/ai_queue_notice.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:langchain/langchain.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Runner extends CancelableLangchainRunner {
  int calls = 0;
  @override
  Stream<String> stream({
    required BaseChatModel model,
    required PromptValue prompt,
  }) async* {
    calls++;
    yield 'answer';
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets(
      'one countdown covers FIFO waiters, cancellation and limit changes',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: const Scaffold(),
    ));
    await tester.pumpAndSettle();
    expect(navigatorKey.currentState?.overlay, isNotNull);
    final notice = AiQueueNotice();
    var rpm = 1;
    final queue = AiRequestQueue(
      limit: () => rpm,
      onWait: notice.update,
      now: tester.binding.clock.now,
    );
    final sent = <int>[];
    bool active = true;
    Future<void> put(int id) async {
      if (await queue.enter(() => id != 3 || active)) sent.add(id);
    }

    await put(1);
    final requests = Future.wait([put(2), put(3), put(4), put(5)]);
    await tester.pump();
    expect(sent, [1]);
    expect(find.textContaining('Next request in 60'), findsOneWidget,
        reason: tester
            .widgetList<Text>(find.byType(Text))
            .map((text) => text.data)
            .join(' / '));
    active = false;
    await tester.pump(const Duration(seconds: 10));
    expect(find.textContaining('Next request in 50'), findsOneWidget);
    await tester.pump(const Duration(seconds: 50));
    expect(sent, [1, 2]);
    expect(find.textContaining('Next request in 60'), findsOneWidget);
    await tester.pump(const Duration(minutes: 1));
    expect(sent, [1, 2, 4]);
    rpm = 0;
    await tester.pump(const Duration(seconds: 1));
    await requests;
    expect(sent, [1, 2, 4, 5]);
    expect(find.textContaining('Next request in'), findsNothing);
  });

  const first = AiProvider(
      id: 'one',
      title: 'One',
      model: 'test',
      url: 'https://one.invalid',
      protocol: AiProtocol.openai,
      apiKeys: [AiApiKey(id: 'k', key: 'dummy')]);

  test('legacy generated key IDs may change, destination and secrets may not',
      () {
    expect(
        sameAiDestination(
            first.copyWith(
                apiKeys: [first.apiKeys.single.copyWith(id: 'migrated')]),
            first),
        isTrue);
    expect(
        sameAiDestination(
            first
                .copyWith(apiKeys: [first.apiKeys.single.copyWith(key: 'new')]),
            first),
        isFalse);
    expect(
        sameAiDestination(first.copyWith(url: 'https://other.invalid'), first),
        isFalse);
    expect(sameAiDestination(first.copyWith(enabled: false), first), isFalse);
  });

  testWidgets('queued work never switches provider or sends after cancellation',
      (tester) async {
    Prefs().saveAiProviders(
        [first, first.copyWith(id: 'two', url: 'https://two.invalid')]);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final editor = container.read(aiProvidersProvider.notifier);
    Prefs().aiRpm = 1;
    final runner = _Runner();
    Stream<String> ask(CancelableLangchainRunner r) =>
        aiGenerateStream([ChatMessage.humanText('test')], runner: r);
    expect(await ask(runner).last, 'answer');
    final cancelled = _Runner();
    final pending = expectLater(ask(cancelled), emitsDone);
    final blocked = expectLater(ask(runner), emitsError(isA<StateError>()));
    await tester.pump();
    cancelled.cancel();
    editor.toggleProvider(first.id, false);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    Prefs().aiRpm = 0;
    await tester.pump(const Duration(seconds: 1));
    await Future.wait([pending, blocked]);
    expect(cancelled.calls, 0);
    expect(runner.calls, 1);
    editor.toggleProvider(first.id, true);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat)?.id, first.id);
    editor.deleteProvider(first.id);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    editor.deleteProvider('two');
    editor.addProvider(first.copyWith(id: 'new'));
    expect(resolveAiProvider(loadAiProviders(), AiScenario.chat), isNull);
    editor.setSelectedProvider(loadAiProviders().single.id);
    expect(await ask(runner).last, 'answer');
    expect(runner.calls, 2);
  });

  testWidgets(
      'removal while queued cancels both automatic calls without switching sites',
      (tester) async {
    final other = first.copyWith(id: 'two', url: 'https://two.invalid');
    Prefs().saveAiProviders([first, other]);
    Prefs().selectedAiService = other.id;
    Prefs().autoChatTitles = true;
    const route = AiRoute(providerId: 'one', model: 'test');
    await setAiRoute(AiScenario.followUp, route);
    final entry = AiChatHistoryEntry(
      id: 'legacy',
      createdAt: 1,
      updatedAt: 1,
      serviceId: first.id,
      model: first.model,
      completed: true,
      messages: [
        ChatMessage.humanText('Question'),
        ChatMessage.ai('Answer'),
      ],
    );
    Prefs().aiRpm = 1;
    await aiGenerateStream(entry.messages, runner: _Runner()).drain<void>();
    final sent = <Uri>[];
    await http.runWithClient(() async {
      final naming = expectLater(
          ConversationTitle.generate(entry, ConversationTitle.target(entry)!,
              automatic: true),
          throwsA(isA<StateError>()));
      var finished = false;
      final follow = FollowUpSuggestions()
          .generate('legacy', 'Question', 'Answer',
              route: route, onReady: () => fail('Unexpected update'))
          .whenComplete(() => finished = true);
      final draft = _Runner();
      final test = testAiProviderModel(other, other.model, draft).last;
      await tester.pump();
      await tester.pump(const Duration(seconds: 46));
      expect(finished, isFalse);
      expect(draft.calls, 0);
      Prefs().saveAiProviders([other]);
      Prefs().aiRpm = 0;
      await tester.pump(const Duration(seconds: 1));
      await Future.wait([naming, follow]);
      expect(await test, 'answer');
    },
        () => MockClient((request) async {
              sent.add(request.url);
              return http.Response('', 401);
            }));
    expect(sent, isEmpty);
    expect(ConversationTitle.target(entry), isNull);
    expect(getAiRoute(AiScenario.followUp), route);
  });
}
