import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('a preset only saves on confirmation and can be added twice',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
      locale: Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: AiProviderListPage(),
    )));
    await tester.pumpAndSettle();
    expect(find.textContaining('No providers yet'), findsOneWidget);
    expect(Prefs().prefs.containsKey('aiProviders'), isFalse);
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final add = find.byTooltip('Add Provider');
    await tap(add);
    for (final preset in [
      'OpenAI',
      'Claude',
      'Gemini',
      'DeepSeek',
      'OpenRouter'
    ]) {
      expect(find.text(preset), findsOneWidget);
    }
    await tap(find.text('Custom compatible service'));
    expect(find.byType(TextField), findsNWidgets(2));
    await tap(find.text('OpenAI Chat Completions').first);
    await tap(find.text('OpenAI Responses').last);
    expect(find.text('OpenAI Responses'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(Prefs().prefs.containsKey('aiProviders'), isFalse);

    for (var i = 0; i < 2; i++) {
      await tap(add);
      await tap(find.text('OpenAI').last);
      expect(find.text('gpt-4o-mini'), findsOneWidget);
      expect(find.byType(ExpansionTile), findsNothing);
      expect(loadAiProviders(), hasLength(i));
      await tap(find.text('Save'));
    }
    final added = loadAiProviders();
    expect(added, hasLength(2));
    expect(added.first.id, isNot(added.last.id));
    expect(added.every((p) => !p.isBuiltin && p.apiKeys.isEmpty), isTrue);
    expect(resolveAiProvider(added, AiScenario.chat)?.id, added.first.id);
    expect(tester.takeException(), isNull);
  });

  test(
      'only untouched built-ins disappear, with no writes to the original list',
      () async {
    final builtins = {
      for (final option in buildDefaultAiServices())
        option.identifier: option.template.copyWith(isBuiltin: true),
    };
    final old = [
      builtins['openai']!,
      builtins['gemini']!,
      builtins['claude']!,
      builtins['deepseek']!.copyWith(enabled: false),
      builtins['openrouter']!.copyWith(models: ['custom']),
      builtins['requesty']!.copyWith(apiKeys: const [
        AiApiKey(id: 'old', key: 'secret', enabled: false),
      ]),
      builtins['openai']!.copyWith(id: 'my-copy', isBuiltin: false),
    ];
    Prefs().saveAiProviders(old);
    Prefs().selectedAiService = 'gemini';
    Prefs().aiTranslateProviderId = 'claude';
    final stored = Prefs().prefs.getString('aiProviders');
    expect(loadAiProviders(), old.skip(1).toList());
    expect(Prefs().prefs.getString('aiProviders'), stored);
    expect(getAiRoute(AiScenario.translate)?.model, builtins['claude']!.model);
    expect(Prefs().selectedAiService, 'gemini');
  });

  test('legacy keys migrate once without resurrecting deleted credentials', () {
    Prefs().saveAiConfig('openrouter', {
      'model': 'custom',
      'api_key': 'old',
      'reasoning_effort': 'medium',
    });
    final migrated = loadAiProviders().single;
    expect(migrated.currentApiKey, 'old');
    expect(migrated.model, 'custom');
    expect(getScenarioEffort(AiScenario.book), AiReasoningEffort.medium);
    Prefs().saveAiProviders([]);
    expect(loadAiProviders(), isEmpty);
  });

  test('legacy efforts follow their original scene on a later provider change',
      () async {
    const first = AiProvider(
      id: 'one',
      title: 'One',
      url: 'https://one.test/v1',
      protocol: AiProtocol.openai,
      reasoningEffort: AiReasoningEffort.high,
      model: 'o3',
      models: ['gpt-4o-mini', 'alias'],
      modelProtocols: {'alias': 'responses'},
    );
    final second =
        first.copyWith(id: 'two', reasoningEffort: AiReasoningEffort.low);
    Prefs().saveAiProviders([first, second]);
    Prefs().selectedAiService = 'one';
    const route = AiRoute(providerId: 'two', model: 'alias');
    await setAiRoute(AiScenario.translate, route);
    await setScenarioEffort(AiScenario.summary, AiReasoningEffort.auto);
    await setScenarioEffort(AiScenario.inline, AiReasoningEffort.medium);
    final providers = loadAiProviders();
    expect(getScenarioEffort(AiScenario.chat), AiReasoningEffort.high);
    expect(getScenarioEffort(AiScenario.translate), AiReasoningEffort.low);
    expect(getScenarioEffort(AiScenario.summary), AiReasoningEffort.auto);
    expect(getScenarioEffort(AiScenario.inline), AiReasoningEffort.medium);
    expect(getScenarioEffort(AiScenario.embedding), isNull);
    expect(getScenarioEffort(AiScenario.title), isNull);
    expect(
        resolveAiProvider(providers, AiScenario.title, override: route)
            ?.reasoningEffort,
        AiReasoningEffort.low);
    Prefs().selectedAiService = 'two';
    await setAiRoute(
        AiScenario.translate, const AiRoute(providerId: 'one', model: 'o3'));
    final reloaded = loadAiProviders();
    expect(resolveAiProvider(reloaded, AiScenario.chat)?.reasoningEffort,
        AiReasoningEffort.high);
    expect(resolveAiProvider(reloaded, AiScenario.translate)?.reasoningEffort,
        AiReasoningEffort.low);
    expect(resolveAiProvider(reloaded, AiScenario.embedding)?.reasoningEffort,
        AiReasoningEffort.auto);
    expect(
        resolveAiProvider(reloaded, AiScenario.chat,
                override:
                    const AiRoute(providerId: 'one', model: 'gpt-4o-mini'))
            ?.reasoningEffort,
        AiReasoningEffort.auto);
    expect(
        supportsScenarioEffort(
            AiScenario.chat, first.copyWith(protocol: AiProtocol.claude), 'o3'),
        isFalse);
  });
}
