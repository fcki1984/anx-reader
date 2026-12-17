import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/follow_up_suggestions.dart';
import 'package:anx_reader/service/ai/index.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  const follow = AiScenario.followUp;
  const route = AiRoute(providerId: 'p', model: 'light');
  const provider = AiProvider(
    id: 'p',
    title: 'Local',
    url: 'http://127.0.0.1:1/v1',
    protocol: AiProtocol.responses,
    model: 'main',
    models: ['main', 'light'],
    apiKeys: [AiApiKey(id: 'k', key: 'test')],
  );
  String system() => const LangchainAiRegistry(null)
      .buildAgentSystemMessageForTest(isReading: true)
      .contentAsString;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().selectedAiService = provider.id;
    Prefs().saveAiProviders([provider]);
  });

  test(
      'per-scene switches preserve user choices, block requests and stay local',
      () async {
    for (final scene in AiScenario.values) {
      expect(isAiScenarioEnabled(scene), isTrue);
      expect(resolveAiProvider([provider], scene)?.reasoningEffort,
          AiReasoningEffort.auto);
      await setAiRoute(scene, route);
      await setScenarioEffort(scene, AiReasoningEffort.high);
      await setAiScenarioEnabled(scene, false);
      await expectLater(
          aiGenerateStream(const [], scenario: scene).drain<void>(),
          throwsA(isA<StateError>()
              .having((e) => e.message, 'reason', 'AI task disabled')));
      expect(getAiRoute(scene), route);
      expect(getScenarioEffort(scene), AiReasoningEffort.high);
    }
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.keys.where((k) => k.startsWith('localChatScene.')), isEmpty);
    expect(backup.containsKey('aiShowFollowUpSuggestions'), isFalse);
    await setAiScenarioEnabled(AiScenario.inline, true);
    expect(isAiScenarioEnabled(AiScenario.chat), isFalse);
    expect(resolveAiProvider([provider], AiScenario.inline)?.model, 'light');
  });

  test(
      'suggestions use one route and never send the original selection or hidden reasoning',
      () async {
    expect(system(), contains('<followups>'));
    await setAiRoute(follow, route);
    expect(system(), isNot(contains('<followups>')));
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
              {'type': 'output_text', 'text': '["下一步呢？","能举例吗？","能举例吗？"]'}
            ]
          }
        ],
      }));
      await request.response.close();
    });
    Prefs().saveAiProviders(
        [provider.copyWith(url: 'http://127.0.0.1:${server.port}/v1')]);
    const answer = '<think>hidden</think>回答';
    final suggestions = FollowUpSuggestions();
    var updates = 0;
    Future<void> run() => suggestions
            .generate('s', '> secret excerpt\n为什么？', answer, route: route,
                onReady: () {
          updates++;
        });
    await run();
    expect(requests, hasLength(1));
    expect(requests.single['model'], 'light');
    expect(requests.single['reasoning'], isNull);
    final prompt = jsonEncode(requests.single['input']);
    expect(prompt, contains('为什么'));
    expect(prompt, contains('回答'));
    expect(prompt, isNot(contains('secret excerpt')));
    expect(prompt, isNot(contains('hidden')));
    expect(updates, 1);
    expect(suggestions.forAnswer('s', answer), ['下一步呢？', '能举例吗？']);
    expect(suggestions.forAnswer('s', 'previous'), isEmpty);
    expect(suggestions.forAnswer('other', answer), isEmpty);
    await setScenarioEffort(follow, AiReasoningEffort.low);
    await run();
    expect(requests.last['reasoning']['effort'], 'low');
    await setAiScenarioEnabled(follow, false);
    await run();
    expect(suggestions.forAnswer('s', answer), isEmpty);
    expect(requests, hasLength(2));
    await setAiRoute(follow, null);
    expect(system(), isNot(contains('<followups>')));
    await setAiScenarioEnabled(follow, true);
    expect(system(), contains('<followups>'));
  });

  test('cache share uses only input metered for this reply', () {
    expect(
        const AiMessageUsage(
                inputTokens: 1024, outputTokens: 100, cacheReadTokens: 976)
            .cacheHitPercent,
        '95.31');
    expect(
        const AiMessageUsage(inputTokens: 0, cacheReadTokens: 0)
            .cacheHitPercent,
        isNull);
    expect(
        const AiMessageUsage(inputTokens: 5, cacheReadTokens: 6)
            .cacheHitPercent,
        isNull);
    expect(const AiMessageUsage(inputTokens: 5).cacheHitPercent, isNull);
    expect(
        const AiMessageUsage(inputTokens: 5, cacheReadTokens: 0)
            .cacheHitPercent,
        '0.00');
  });
}
