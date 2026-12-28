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
const _default = 'Follow cloud default · Shelf · ';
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
            'taskDefaults': {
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
      'a cloud task can be stopped or followed without enabling other tasks',
      (tester) async {
    await _open(tester, const Scaffold(body: AISettings()));
    for (final agent in SearchAgent.values) {
      final tile = find.byKey(ValueKey('search-agent-${agent.name}'));
      await tester.scrollUntilVisible(tile, 260,
          scrollable: find.byType(Scrollable).first);
      final model = '${agent.name}Agent';
      expect(agent.route, _route(model));
      expect(agent.provider!.reasoningEffort, AiReasoningEffort.high);
      await _tap(tester, tile);
      expect(find.text('Shelf · main'), findsNothing);
      await _tap(
          tester,
          find.descendant(
              of: find.byType(AlertDialog), matching: find.text('Off')));
      expect(agent.route, isNull);
      await _tap(tester, tile);
      await _tap(tester, find.text('$_default$model'));
      expect(agent.route, _route(model));
    }
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(MemoryBackground.enabled, isFalse);
  });

  testWidgets(
      'a separate follow-up requires a local choice and never turns on suggestions',
      (tester) async {
    const scene = AiScenario.followUp;
    await setAiScenarioEnabled(scene, false);
    await _open(tester, const AiScenarioSettingsPage(focus: scene));
    final tile = find.byKey(const ValueKey(scene));
    await _tap(tester, tile);
    expect(getAiRoute(scene), isNull);
    expect(getScenarioEffort(scene), isNull);
    await _tap(tester, find.text('${_default}followUp'));
    expect(getAiRoute(scene), _route('followUp'));
    expect(getScenarioEffort(scene), AiReasoningEffort.high);
    expect(isAiScenarioEnabled(scene), isFalse);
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
    expect(find.text('${_default}memory'), findsOneWidget);
    expect(MemoryBackground.route, _route('memory'));
    expect(MemoryBackground.effort, AiReasoningEffort.high);
    expect(MemoryBackground.enabled, isFalse);
    expect(MemoryBackground.customRules, 'Synthetic rules');
    expect(MemoryBackground.calls, 0);
  });

  testWidgets(
      'manual compression follows the cloud model, preserving explicit off and conversation mode',
      (tester) async {
    await const CompactionOptions(enabled: false).save();
    await _open(tester, const CompactionSettingsPage());
    expect(CompactionOptions.read().model(null)?.model, 'compression');
    expect(CompactionOptions.read().model(null)?.reasoningEffort,
        AiReasoningEffort.high);
    await _tap(tester, find.text('${_default}compression'));
    await _tap(tester, find.text('Use the conversation model').last);
    await _tap(tester, find.text('Save'));
    expect(CompactionOptions.read().useConversation, isTrue);
    expect(CompactionOptions.read().enabled, isFalse);
  });

  testWidgets('a changed profile cannot receive the open compression draft',
      (tester) async {
    await _open(tester, const CompactionSettingsPage());
    await _tap(tester, find.text('${_default}compression'));
    await _tap(tester, find.text('Use the conversation model').last);
    await _profile(revision: 2);
    await _tap(tester, find.text('Save'));
    expect(CompactionOptions.raw, isNull);
    expect(find.byType(CompactionSettingsPage), findsOneWidget);
  });

  testWidgets(
      'a missing default cannot redirect a follow-up to the main provider',
      (tester) async {
    await _profile(missing: 'followUp');
    await _open(
        tester, const AiScenarioSettingsPage(focus: AiScenario.followUp));
    await _tap(tester, find.byKey(const ValueKey(AiScenario.followUp)));
    expect(find.textContaining(_default), findsNothing);
    expect(find.text('Shelf · main'), findsNothing);
    expect(getAiRoute(AiScenario.followUp), isNull);
    expect(getScenarioEffort(AiScenario.followUp), isNull);
  });
}
