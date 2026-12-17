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

  test('stale default and scene references cannot resurrect empty placeholders',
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
    expect(loadAiProviders(), old.skip(4).toList());
    expect(Prefs().prefs.getString('aiProviders'), stored);
    expect(getAiRoute(AiScenario.translate)?.model, isEmpty);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.translate), isNull);
    expect(Prefs().selectedAiService, 'gemini');
  });

  test('an old synced catalog cannot reappear after refresh or reopening',
      () async {
    final old = [
      for (final option in buildDefaultAiServices())
        option.template.copyWith(
          isBuiltin: true,
          enabled: false,
          models: [option.defaultModel],
          createdAt: DateTime.utc(2024),
          updatedAt: DateTime.utc(2025),
          apiKeys: const [
            AiApiKey(id: 'sample', key: ' YOUR_API_KEY '),
            AiApiKey(id: 'empty', key: ' '),
          ],
        ),
    ];
    final otherStore = old.first.copyWith(
      title: '通用',
      model: 'qwen-long',
      models: [],
      url: 'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions',
    );
    final raw = [
      for (final p in [...old, otherStore]) p.toJson()
    ];
    expect(effectiveAiProviders(raw), isEmpty);
    Prefs().saveAiProviders(raw);
    Prefs().selectedAiService = 'openai';
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final notifier = container.read(aiProvidersProvider.notifier);
    expect(container.read(aiProvidersProvider), isEmpty);
    notifier.refresh();
    expect(container.read(aiProvidersProvider), isEmpty);
    final configured = old.first.copyWith(url: 'https://custom.invalid/v1');
    Prefs().saveAiProviders([...raw, configured]);
    notifier.refresh();
    expect(container.read(aiProvidersProvider).single.url, configured.url);
    expect(container.read(aiProvidersProvider).single.apiKeys, isEmpty);
    final fresh = ProviderContainer();
    addTearDown(fresh.dispose);
    expect(
        fresh.read(aiProvidersProvider), container.read(aiProvidersProvider));
  });

  test('keeps edited and user-added drafts, including disabled connections',
      () {
    final original =
        buildDefaultAiServices().first.template.copyWith(isBuiltin: true);
    for (final changed in [
      original.copyWith(title: 'Private'),
      original.copyWith(model: 'custom'),
      original.copyWith(protocol: AiProtocol.responses),
      original.copyWith(modelContextLimits: {original.model: 8000}),
      original.copyWith(modelProtocols: {original.model: 'responses'}),
      original.copyWith(reasoningEffort: AiReasoningEffort.medium),
      original.copyWith(
          enabled: false,
          apiKeys: const [AiApiKey(id: '1', key: 'fixture', enabled: false)]),
      original.copyWith(id: 'manual-copy', isBuiltin: false),
    ]) {
      expect(effectiveAiProviders([changed.toJson()]), [changed]);
    }
  });

  testWidgets(
      'a configured vendor can be explicitly deleted and re-added from a preset',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Prefs().saveAiConfig('openai', {'api_key': 'test-only'});
    Prefs().selectedAiService = 'openai';
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(
        locale: Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: AiProviderListPage(),
      ),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final menu = find.byKey(const ValueKey('provider-actions:openai'));
    expect(find.text('OpenAI'), findsOneWidget);
    await tap(menu);
    await tap(find.text('Delete'));
    await tap(find.text('Cancel'));
    expect(loadAiProviders().single.currentApiKey, 'test-only');
    await tap(menu);
    await tap(find.text('Delete'));
    await tap(find.text('Delete'));
    expect(loadAiProviders(), isEmpty);
    expect(Prefs().prefs.getString('aiProviders'), '[]');
    expect(Prefs().getAiConfig('openai'), isEmpty);
    expect(find.textContaining('No providers yet'), findsOneWidget);
    await tap(find.byTooltip('Add Provider'));
    await tap(find.text('OpenAI'));
    await tap(find.text('Save'));
    expect(loadAiProviders().single.id, isNot('openai'));
    expect(loadAiProviders().single.apiKeys, isEmpty);
    expect(tester.takeException(), isNull);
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
    expect(getScenarioEffort(AiScenario.notesDigest), AiReasoningEffort.medium);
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
    await setScenarioEffort(AiScenario.notesDigest, AiReasoningEffort.auto);
    await setScenarioEffort(AiScenario.inline, AiReasoningEffort.medium);
    final providers = loadAiProviders();
    expect(getScenarioEffort(AiScenario.chat), AiReasoningEffort.high);
    expect(getScenarioEffort(AiScenario.translate), AiReasoningEffort.low);
    expect(getScenarioEffort(AiScenario.notesDigest), AiReasoningEffort.auto);
    expect(getScenarioEffort(AiScenario.inline), AiReasoningEffort.medium);
    expect(Prefs().prefs.containsKey('aiEffort_embedding'), isFalse);
    // A title following the current chat has no explicit per-scene choice.
    // Even when the selected provider used low, unassigned effort is Auto.
    expect(getScenarioEffort(AiScenario.title), isNull);
    expect(
        resolveAiProvider(providers, AiScenario.title, override: route)
            ?.reasoningEffort,
        AiReasoningEffort.auto);
    await setScenarioEffort(AiScenario.title, AiReasoningEffort.low);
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
