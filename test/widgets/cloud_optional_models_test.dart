import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/compaction_options.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/widgets/ai/compaction_settings.dart';
import 'package:anx_reader/widgets/ai/personal_memory_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _models = [
  'main',
  'bookAgent',
  'webAgent',
  'followUp',
  'memory',
  'compression'
];
const _recommended = 'Cloud library recommendation · Shelf · ';
AiRoute _route(String model) => AiRoute(providerId: 'fixture', model: model);

// Simulate the confirmed public profile only. No model or credential is needed.
Future<void> _profile({int revision = 1, String? missing}) async {
  await Prefs().prefs.setString(
      'localSyncAccount.cloudServices.v1',
      jsonEncode({
        'ai': {
          'nonce': 'synthetic',
          'config': {
            'revision': revision,
            'activeProviderId': 'fixture',
            'providers': [
              {
                'id': 'fixture',
                'name': 'Shelf',
                'protocol': 'openai',
                'model': 'main',
                'models': _models,
                'contextLimit': 32000,
                'baseUrl': 'http://127.0.0.1:1/inert',
              }
            ],
            'optionalModels': {
              for (final name in _models.skip(1))
                name: {
                  'id': 'fixture',
                  'model': name == missing ? 'absent' : name,
                  'effort': 'high'
                }
            },
          },
        },
      }));
}

Future<void> _open(WidgetTester tester, Widget content) async {
  await tester.binding.setSurfaceSize(const Size(360, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
    locale: const Locale('en'),
    supportedLocales: L10n.supportedLocales,
    localizationsDelegates: L10n.localizationsDelegates,
    home: Scaffold(
        body: Builder(
            builder: (context) => TextButton(
                  onPressed: () => Navigator.push(context,
                      MaterialPageRoute<void>(builder: (_) => content)),
                  child: const Text('Open'),
                ))),
  )));
  await tester.pumpAndSettle();
  await _tap(tester, find.text('Open'));
}

Future<void> _tap(WidgetTester tester, Finder item) async {
  await tester.ensureVisible(item);
  await tester.pumpAndSettle();
  await tester.tap(item);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
    await LibraryWorkspace.scheduleCloud({
      'url': 'http://127.0.0.1:1',
      'libraryId': 'test',
      'generation': 'fresh',
      'deviceId': 'phone',
      'token': 'synthetic',
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await _profile();
    expect(CloudAi.connected, isTrue);
  });
  tearDown(() {
    SharedPreferences.setMockInitialValues({});
    LibraryWorkspace.simulateRestart();
  });

  testWidgets(
      'book and web agents require separate choices; filter, manual and off still work',
      (tester) async {
    await _open(tester, const Scaffold(body: AISettings()));
    for (final agent in SearchAgent.values) {
      final tile = find.byKey(ValueKey('search-agent-${agent.name}'));
      await tester.scrollUntilVisible(tile, 260,
          scrollable: find.byType(Scrollable).first);
      await _tap(tester, tile);
      final model = '${agent.name}Agent';
      final pick = find.text('$_recommended$model');
      expect(pick, findsOneWidget);
      expect(find.text('Shelf · $model'), findsNothing);
      expect(tester.getTopLeft(pick).dy,
          lessThan(tester.getTopLeft(find.text('Shelf · main')).dy));
      expect(agent.route, isNull);
      await tester.enterText(find.byType(TextField), 'main');
      await tester.pumpAndSettle();
      expect(pick, findsNothing);
      await _tap(tester, find.text('Shelf · main'));
      expect(agent.route, _route('main'));
      await _tap(tester, tile);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(agent.route, _route('main'));
      await _tap(tester, tile);
      await _tap(tester, pick);
      expect(agent.route, _route(model));
      expect(agent.provider!.reasoningEffort, AiReasoningEffort.auto);
      await _tap(tester, tile);
      await _tap(
          tester,
          find.descendant(
              of: find.byType(AlertDialog), matching: find.text('Off')));
      expect(agent.route, isNull);
    }
    expect(getAiRoute(AiScenario.followUp), isNull);
  });

  testWidgets(
      'choosing follow-up never toggles suggestions or resets a manual effort on reselect',
      (tester) async {
    const scene = AiScenario.followUp;
    await setAiScenarioEnabled(scene, false);
    await _open(tester, const AiScenarioSettingsPage(focus: scene));
    final tile = find.byKey(const ValueKey(scene));
    await _tap(tester, tile);
    expect(getAiRoute(scene), isNull);
    expect(getScenarioEffort(scene), isNull);
    await _tap(tester, find.text('${_recommended}followUp'));
    expect(getAiRoute(scene), _route('followUp'));
    expect(getScenarioEffort(scene), AiReasoningEffort.high);
    expect(isAiScenarioEnabled(scene), isFalse);
    await setScenarioEffort(scene, AiReasoningEffort.low);
    await _tap(tester, tile);
    await _tap(tester, find.text('${_recommended}followUp'));
    expect(getScenarioEffort(scene), AiReasoningEffort.low);
    await _tap(tester, tile);
    await _tap(
        tester,
        find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('Generate with the main reply')));
    expect(getAiRoute(scene), isNull);
    expect(isAiScenarioEnabled(scene), isFalse);
  });

  testWidgets(
      'automatic memory requires a separate opt-in and keeps custom rules',
      (tester) async {
    await MemoryBackground.setRules('Synthetic rules');
    await _open(tester, const PersonalMemoryPage());
    await _tap(tester, find.text('Automatic memory').first);
    await _tap(tester, find.text('Background model'));
    expect(MemoryBackground.route, isNull);
    await _tap(tester, find.text('${_recommended}memory'));
    expect(MemoryBackground.route, _route('memory'));
    expect(MemoryBackground.effort, AiReasoningEffort.high);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.customRules, 'Synthetic rules');
    expect(MemoryBackground.calls, 0);
  });

  testWidgets(
      'compression suggestion changes the draft only until Save and preserves explicit off',
      (tester) async {
    await const CompactionOptions(enabled: false).save();
    await _open(tester, const CompactionSettingsPage());
    await _tap(tester, find.text('Use the conversation model'));
    await _tap(tester, find.text('${_recommended}compression').last);
    expect(CompactionOptions.read().route, isNull);
    final field = tester.state<FormFieldState<AiReasoningEffort>>(
        find.byType(DropdownButtonFormField<AiReasoningEffort>));
    expect(field.value, AiReasoningEffort.high);
    await _tap(tester, find.text('Save'));
    final saved = CompactionOptions.read();
    expect(saved.route, _route('compression'));
    expect(saved.effort, AiReasoningEffort.high);
    expect(saved.enabled, isFalse);
  });

  testWidgets('a changed profile cannot receive the open compression draft',
      (tester) async {
    await _open(tester, const CompactionSettingsPage());
    await _tap(tester, find.text('Use the conversation model'));
    await _tap(tester, find.text('${_recommended}compression').last);
    await _profile(revision: 2);
    await _tap(tester, find.text('Save'));
    expect(CompactionOptions.raw, isNull);
    expect(find.byType(CompactionSettingsPage), findsOneWidget);
  });

  testWidgets(
      'an unavailable recommendation is omitted; a picker cannot write across profile revisions',
      (tester) async {
    await _profile(missing: 'followUp');
    await _open(
        tester, const AiScenarioSettingsPage(focus: AiScenario.followUp));
    await _tap(tester, find.byKey(const ValueKey(AiScenario.followUp)));
    expect(find.textContaining(_recommended), findsNothing);
    expect(find.text('Shelf · main'), findsOneWidget);
    await _profile(revision: 2);
    await _tap(tester, find.text('Shelf · main'));
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(getScenarioEffort(AiScenario.followUp), isNull);
  });
}
