import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('a translation override does not require changing models',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    const provider = AiProvider(
      id: 'existing',
      title: 'Gateway',
      url: 'https://proxy.test/v1/responses',
      protocol: AiProtocol.responses,
      apiKeys: [AiApiKey(id: 'k', key: 'fake')],
      model: 'alpha',
      reasoningEffort: AiReasoningEffort.high,
    );
    Prefs().saveAiProviders([provider]);
    Prefs().selectedAiService = provider.id;
    await tester.binding.setSurfaceSize(const Size(340, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const ProviderScope(
        child: MaterialApp(
      locale: Locale('en'),
      supportedLocales: L10n.supportedLocales,
      localizationsDelegates: L10n.localizationsDelegates,
      home: AiScenarioSettingsPage(),
    )));
    await tester.pumpAndSettle();
    final button = find.byKey(const ValueKey('effort-translate'));
    await tester.scrollUntilVisible(button, 180);
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    expect(find.descendant(of: button, matching: find.textContaining('High')),
        findsOneWidget);
    for (final choice in [
      ('Low', AiReasoningEffort.low),
      ('Auto', AiReasoningEffort.auto),
      ('Medium', AiReasoningEffort.medium),
    ]) {
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('Use provider setting'), findsNothing);
      await tester.tap(find.text(choice.$1));
      await tester.pumpAndSettle();
      expect(getScenarioEffort(AiScenario.translate), choice.$2);
      expect(getAiRoute(AiScenario.translate), isNull);
      expect(
          resolveAiProvider([provider], AiScenario.notesDigest)
              ?.reasoningEffort,
          AiReasoningEffort.high);
      expect(
          resolveAiProvider([provider], AiScenario.translate)?.reasoningEffort,
          choice.$2);
    }
    await tester.drag(find.byType(ListView), const Offset(0, -1800));
    await tester.pumpAndSettle();
    expect(AiScenario.values.map((s) => s.name), isNot(contains('embedding')));
    expect(find.byKey(const ValueKey('effort-embedding')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
