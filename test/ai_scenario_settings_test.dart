import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/page/settings_page/ai_provider_list_page.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/conversation_title.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const provider = AiProvider(
    id: 'one',
    title: 'First',
    url: 'https://example.invalid/v1',
    protocol: AiProtocol.openai,
    model: 'main',
    models: ['other', 'images'],
    modelProtocols: {'other': 'responses', 'images': 'claude'},
    apiKeys: [AiApiKey(id: 'test', key: 'dummy')],
  );
  const route = AiRoute(providerId: 'one', model: 'other');

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().selectedAiService = provider.id;
    Prefs().saveAiProviders([
      provider,
      provider.copyWith(id: 'two', title: 'Off', enabled: false),
    ]);
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(
        locale: Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: AiScenarioSettingsPage(),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Finder tile(AiScenario scenario) => find.byKey(ValueKey(scenario));

  testWidgets('search agents pick models separately and never inherit chat',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(380, 840));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const ProviderScope(
      child: MaterialApp(
          locale: Locale('en'),
          supportedLocales: L10n.supportedLocales,
          localizationsDelegates: L10n.localizationsDelegates,
          home: Scaffold(body: AISettings())),
    ));
    await tester.pumpAndSettle();
    final book = find.byKey(const ValueKey('search-agent-book'));
    final web = find.byKey(const ValueKey('search-agent-web'));
    await tester.scrollUntilVisible(book, 350,
        scrollable: find.byType(Scrollable).first);
    expect(SearchAgent.book.provider, isNull);
    expect(SearchAgent.web.provider, isNull);
    await tap(tester, book);
    await tap(tester, find.text('First · other'));
    expect(SearchAgent.book.provider!.protocol, AiProtocol.responses);
    expect(SearchAgent.web.provider, isNull);
    await tap(tester, web);
    await tap(tester, find.text('First · images'));
    expect(SearchAgent.web.provider!.protocol, AiProtocol.claude);
    expect(SearchAgent.book.provider!.model, 'other');
    expect(getAiRoute(AiScenario.chat), isNull);
    final backup = await Prefs().buildPrefsBackupMap();
    expect(backup.keys.where((k) => k.contains('searchAgent')), isEmpty);
    await tap(tester, book);
    await tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog), matching: find.text('Off')));
    expect(SearchAgent.book.route, isNull);
    expect(SearchAgent.web.provider!.model, 'images');
  });

  testWidgets('six active scenes stay in their three groups after upgrade',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(520, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final name in ['summary', 'vision', 'mindmap', 'cards']) {
      await Prefs()
          .prefs
          .setString('aiRoute_$name', jsonEncode(route.toJson()));
      await Prefs().prefs.setString('aiEffort_$name', 'high');
    }
    await open(tester);
    final l10n = L10n.of(tester.element(find.byType(AiScenarioSettingsPage)));
    expect(AiScenario.values.map((s) => s.name),
        ['chat', 'inline', 'translate', 'ocr', 'title', 'followUp']);
    final order = [
      find.text(l10n.aiSceneGroupChat),
      tile(AiScenario.chat),
      find.text(l10n.aiSceneGroupReading),
      tile(AiScenario.inline),
      tile(AiScenario.translate),
      tile(AiScenario.ocr),
      find.text(l10n.aiSceneGroupAssistant),
      tile(AiScenario.title),
      tile(AiScenario.followUp),
    ];
    var previous = 0.0;
    for (final item in order) {
      final top = tester.getTopLeft(item).dy;
      expect(top, greaterThan(previous));
      previous = top;
    }
    expect(find.textContaining('First · other'), findsNothing);
    for (final scene in AiScenario.values) {
      expect(getAiRoute(scene), isNull);
      expect(getScenarioEffort(scene), isNull);
      expect(find.byKey(ValueKey('scene-${scene.name}')), findsOneWidget);
    }
  });

  testWidgets('filter, choose, dismiss and clear a single model assignment',
      (tester) async {
    await open(tester);
    await tap(tester, tile(AiScenario.inline));
    await tester.enterText(find.byType(TextField), 'OTHER');
    await tester.pumpAndSettle();
    expect(find.text('First · main'), findsNothing);
    expect(find.text('Off · other'), findsNothing);
    await tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('First · other')));
    expect(getAiRoute(AiScenario.inline), route);
    expect(getAiRoute(AiScenario.chat), isNull);
    await tap(tester, tile(AiScenario.inline));
    await tap(tester, find.text('Cancel'));
    expect(getAiRoute(AiScenario.inline), route);
    await tap(tester, tile(AiScenario.inline));
    await tap(tester, find.text('Use global model'));
    expect(getAiRoute(AiScenario.inline), isNull);
  });

  testWidgets('disabled and missing selections stay visible until changed',
      (tester) async {
    await setAiRoute(
        AiScenario.chat, const AiRoute(providerId: 'two', model: 'main'));
    await setAiRoute(
        AiScenario.inline, const AiRoute(providerId: 'one', model: 'gone'));
    await open(tester);
    expect(find.text('Off · main'), findsOneWidget);
    expect(find.text('Provider disabled'), findsOneWidget);
    expect(find.text('First · gone'), findsOneWidget);
    expect(
        find.textContaining('Provider or model unavailable'), findsOneWidget);
    expect(getAiRoute(AiScenario.inline)?.model, 'gone');
  });

  testWidgets('legacy provider can be cleared even when global is disabled',
      (tester) async {
    Prefs().selectedAiService = 'two';
    Prefs().aiTranslateProviderId = 'one';
    await open(tester);
    final translation = tile(AiScenario.translate);
    expect(
        find.descendant(of: translation, matching: find.text('First · main')),
        findsOneWidget);
    await tap(tester, translation);
    await tap(tester, find.text('Use global model'));
    expect(getAiRoute(AiScenario.translate), isNull);
    expect(
        find.descendant(
            of: translation, matching: find.text('Provider disabled')),
        findsOneWidget);
  });

  testWidgets(
      'a legacy embedding route has no UI and leaves other settings intact',
      (tester) async {
    await Prefs()
        .prefs
        .setString('aiRoute_embedding', jsonEncode(route.toJson()));
    await open(tester);
    await tester.drag(find.byType(ListView), const Offset(0, -1800));
    await tester.pumpAndSettle();
    expect(AiScenario.values.map((s) => s.name), isNot(contains('embedding')));
    expect(find.textContaining('Only used after you enable remote search'),
        findsNothing);
    expect(getAiRoute(AiScenario.inline), isNull);
    expect(Prefs().selectedAiService, provider.id);
  });

  testWidgets('a comment or suggestion switch keeps the selected model',
      (tester) async {
    await setAiRoute(AiScenario.inline, route);
    await open(tester);
    final toggle = find.byKey(const ValueKey('scene-inline'));
    await tap(tester, toggle);
    expect(isAiScenarioEnabled(AiScenario.inline), isFalse);
    expect(getAiRoute(AiScenario.inline), route);
    expect(isAiScenarioEnabled(AiScenario.chat), isTrue);
    await tap(tester, toggle);
    expect(isAiScenarioEnabled(AiScenario.inline), isTrue);
    expect(getAiRoute(AiScenario.inline), route);
    await tester.scrollUntilVisible(tile(AiScenario.followUp), 260,
        scrollable: find.byType(Scrollable).first);
    await tap(tester, tile(AiScenario.followUp));
    await tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('First · other')));
    expect(getAiRoute(AiScenario.followUp), route);
    await tap(tester, find.byKey(const ValueKey('scene-followUp')));
    expect(Prefs().aiShowFollowUpSuggestions, isFalse);
    expect(getAiRoute(AiScenario.followUp), route);
  });

  testWidgets(
      'assistant defaults show the new chat model and distinguish separate calls',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(440, 1900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await setAiRoute(AiScenario.chat, route);
    await open(tester);
    final l = L10n.of(tester.element(find.byType(AiScenarioSettingsPage)));
    expect(find.textContaining('${l.aiNewChatDefault} · First · other'),
        findsNWidgets(2));
    expect(find.textContaining('${l.aiSceneGlobal} · First · main'),
        findsNWidgets(3));
    expect(find.text(l.aiTitleExcerpt), findsOneWidget);
    expect(find.text(l.aiFollowTogether), findsOneWidget);
    final auto = find.byKey(const ValueKey('scene-title-auto'));
    expect(Prefs().autoChatTitles, isFalse);
    await tap(tester, auto);
    expect(Prefs().autoChatTitles, isTrue);
    await tap(tester, find.byKey(const ValueKey('scene-title')));
    expect(tester.widget<SwitchListTile>(auto).onChanged, isNull);
    expect(isAiScenarioEnabled(AiScenario.title), isFalse);
    await tap(tester, find.byKey(const ValueKey('scene-title')));
    await tap(tester, auto);
    expect(Prefs().autoChatTitles, isFalse);
    expect(isAiScenarioEnabled(AiScenario.title), isTrue);
    await tap(tester, tile(AiScenario.followUp));
    await tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('First · images')));
    expect(find.text(l.aiFollowExtra), findsOneWidget);
    expect(find.text(l.aiFollowTogether), findsNothing);
    expect(getAiRoute(AiScenario.chat), route);
  });

  testWidgets(
      'session picker disambiguates same-name sites without exposing paths',
      (tester) async {
    Prefs().saveAiProviders([
      provider,
      provider.copyWith(id: 'two', url: 'https://other.invalid/private-path'),
      provider.copyWith(id: 'empty', title: 'No keys', apiKeys: []),
    ]);
    await open(tester);
    final context = tester.element(find.byType(AiScenarioSettingsPage));
    final l = L10n.of(context);
    final pending = showAiSessionModelPicker(
        context, const AiRoute(providerId: 'empty', model: 'main'));
    await tester.pumpAndSettle();
    expect(find.text(l.aiSessionFollowScenario), findsOneWidget);
    expect(find.text('No keys · main'), findsOneWidget);
    expect(find.text(l.settingsAiProviderNoValidKeys), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'MAIN');
    await tester.pumpAndSettle();
    expect(find.text('First · example.invalid · main'), findsOneWidget);
    expect(find.textContaining('private-path'), findsNothing);
    await tap(tester, find.text('First · other.invalid · main'));
    expect((await pending)?.route,
        const AiRoute(providerId: 'two', model: 'main'));
    expect(getAiRoute(AiScenario.chat), isNull);
  });

  testWidgets('stale selection stays visible while filtering and repairing it',
      (tester) async {
    const stale = AiRoute(providerId: 'missing', model: 'lost-model');
    await setAiRoute(AiScenario.translate, stale);
    await open(tester);
    final l = L10n.of(tester.element(find.byType(AiScenarioSettingsPage)));
    final message = aiScenarioIssue(l, loadAiProviders(), AiScenario.translate);
    expect(message, contains(l.aiSceneTranslation));
    expect(message, contains('missing · lost-model'));
    await tap(tester, tile(AiScenario.translate));
    await tester.enterText(find.byType(TextField), 'no match');
    await tester.pumpAndSettle();
    expect(find.text(l.aiCatalogNoResults), findsOneWidget);
    await tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('missing · lost-model')));
    expect(find.byType(AiProviderListPage), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tap(tester, find.text(l.commonCancel));
    expect(getAiRoute(AiScenario.translate), stale);
    expect(resolveAiProvider(loadAiProviders(), AiScenario.translate), isNull);
  });

  testWidgets(
      'disable and delete preview dependent scenes, jobs and search agents',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    Prefs().saveAiProviders(
        [provider, provider.copyWith(id: 'two', title: 'Second')]);
    await setAiRoute(AiScenario.followUp, route);
    await setAiRoute(AiScenario.title, route);
    await setAiRoute(
        AiScenario.ocr, const AiRoute(providerId: 'two', model: 'main'));
    await MemoryBackground.configure(route, enabled: true);
    await const CompactionOptions(route: route).save();
    await SearchAgent.book.select(route);
    await SearchAgent.web
        .select(const AiRoute(providerId: 'two', model: 'main'));
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
            locale: Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: AiProviderListPage())));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(AiProviderListPage)));
    void dependencies() {
      for (final name in [
        l.aiChat,
        l.aiTitleScene,
        l.aiFollowUpSuggestionsToggle,
        l.aiSceneTranslation,
        l.aiSceneThought,
        l.compactSettings,
        l.aiMemoryAutomatic,
        l.bookAgentTitle
      ]) {
        expect(find.text('• $name'), findsOneWidget);
      }
      expect(find.text('• ${l.webAgentTitle}'), findsNothing);
      expect(find.text('• ${l.aiSceneOcr}'), findsNothing);
    }

    await tap(tester, find.byType(Switch).first);
    dependencies();
    await tap(tester, find.text(l.commonCancel));
    expect(loadAiProviders().first.enabled, isTrue);
    await tap(tester, find.byType(Switch).first);
    await tap(tester, find.byType(FilledButton));
    expect(loadAiProviders().first.enabled, isFalse);
    await tester.longPress(find.text(provider.title));
    await tester.pumpAndSettle();
    dependencies();
    await tap(tester, find.byType(FilledButton));
    expect(loadAiProviders().single.id, 'two');
    for (final scene in [
      AiScenario.chat,
      AiScenario.title,
      AiScenario.followUp
    ]) {
      expect(resolveAiProvider(loadAiProviders(), scene), isNull);
    }
    expect(resolveAiProvider(loadAiProviders(), AiScenario.ocr)?.id, 'two');
    expect(getAiRoute(AiScenario.followUp), route);
    expect(SearchAgent.book.provider, isNull);
    expect(SearchAgent.web.provider?.id, 'two');
    expect(MemoryBackground.target, isNull);
    await setAiRoute(AiScenario.title, null);
    expect(
        ConversationTitle.target(const AiChatHistoryEntry(
            id: 'old',
            serviceId: 'one',
            model: 'main',
            createdAt: 1,
            updatedAt: 1,
            messages: [],
            completed: true)),
        isNull);
  });

  testWidgets(
      'disabled explanation links to the translation scene without sending',
      (tester) async {
    await setAiScenarioEnabled(AiScenario.translate, false);
    await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
            locale: const Locale('en'),
            supportedLocales: L10n.supportedLocales,
            localizationsDelegates: L10n.localizationsDelegates,
            home: Scaffold(
                body: TranslationMenu(
                    content: 'test',
                    mode: SelectionMode.explain,
                    onCollapse: () {})))));
    await tester.pump(const Duration(milliseconds: 220));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(TranslationMenu)));
    expect(find.textContaining(l.aiSceneOff), findsOneWidget);
    await tap(tester, find.text(l.aiSceneRoutingTitle));
    expect(tile(AiScenario.translate), findsOneWidget);
    expect(tile(AiScenario.chat), findsNothing);
    expect(isAiScenarioEnabled(AiScenario.translate), isFalse);
  });
}
