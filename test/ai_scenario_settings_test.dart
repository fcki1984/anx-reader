import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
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

  testWidgets('note model labels match the actions on the book notes page',
      (tester) async {
    await open(tester);
    final l10n = L10n.of(tester.element(find.byType(AiScenarioSettingsPage)));
    for (final (scenario, label) in [
      (AiScenario.mindmap, l10n.aiNotesDigestMindmap),
      (AiScenario.cards, l10n.aiNotesDigestFlashcards),
    ]) {
      await tester.scrollUntilVisible(tile(scenario), 200);
      expect(find.descendant(of: tile(scenario), matching: find.text(label)),
          findsOneWidget);
    }
  });

  testWidgets('filter, choose, dismiss and clear a single model assignment',
      (tester) async {
    await open(tester);
    await tap(tester, tile(AiScenario.notesDigest));
    await tester.enterText(find.byType(TextField), 'OTHER');
    await tester.pumpAndSettle();
    expect(find.text('First · main'), findsNothing);
    expect(find.text('Off · other'), findsNothing);
    await tap(tester, find.text('First · other'));
    expect(getAiRoute(AiScenario.notesDigest), route);
    expect(getAiRoute(AiScenario.chat), isNull);
    await tap(tester, tile(AiScenario.notesDigest));
    await tap(tester, find.text('Cancel'));
    expect(getAiRoute(AiScenario.notesDigest), route);
    await tap(tester, tile(AiScenario.notesDigest));
    await tap(tester, find.text('Use global model'));
    expect(getAiRoute(AiScenario.notesDigest), isNull);
  });

  testWidgets('disabled and missing selections stay visible until changed',
      (tester) async {
    await setAiRoute(
        AiScenario.chat, const AiRoute(providerId: 'two', model: 'main'));
    await setAiRoute(AiScenario.notesDigest,
        const AiRoute(providerId: 'one', model: 'gone'));
    await open(tester);
    expect(find.text('Off · main'), findsOneWidget);
    expect(find.text('Provider disabled'), findsOneWidget);
    expect(find.text('First · gone'), findsOneWidget);
    expect(
        find.textContaining('Provider or model unavailable'), findsOneWidget);
    expect(getAiRoute(AiScenario.notesDigest)?.model, 'gone');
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
    expect(getAiRoute(AiScenario.notesDigest), isNull);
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
    await tap(tester, find.text('First · other'));
    expect(getAiRoute(AiScenario.followUp), route);
    await tap(tester, find.byKey(const ValueKey('scene-followUp')));
    expect(Prefs().aiShowFollowUpSuggestions, isFalse);
    expect(getAiRoute(AiScenario.followUp), route);
  });
}
