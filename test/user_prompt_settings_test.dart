import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/providers/user_prompts.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const permission = 'Let AI request this prompt';
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  test('old prompts keep their shortcut state without granting access', () {
    final oldPrompts = jsonEncode([
      for (final enabled in [true, false])
        {
          'id': enabled.toString(),
          'name': 'Old prompt',
          'content': 'Old prompt content',
          'enabled': enabled,
          'order': enabled ? 0 : 1,
          'createdAt': '2025-01-01T00:00:00Z',
          'updatedAt': '2025-01-01T00:00:00Z',
        },
    ]);
    Prefs().prefs.setString('userPrompts', oldPrompts);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final prompts = container.read(userPromptsProvider);
    expect(prompts.map((prompt) => prompt.allowTool), [false, false]);
    final notifier = container.read(userPromptsProvider.notifier);
    expect(notifier.getEnabledPrompts().single.id, 'true');
    expect(Prefs().prefs.getString('userPrompts'), oldPrompts);
    notifier.addPrompt(name: 'Manual', content: 'Manual use');
    expect(Prefs().userPrompts.last.allowTool, isFalse);
    expect(notifier.getEnabledPrompts(), hasLength(2));
  });

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('prompt access is opt-in and saved separately from shortcuts',
      (tester) async {
    await tester.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        locale: const Locale('en'),
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        builder: FlutterSmartDialog.init(),
        home: const Scaffold(body: AISettings()),
      ),
    ));
    await tester.pumpAndSettle();
    final settings = tester.element(find.byType(AISettings));
    AnxToast.fToast.init(settings);
    final add = find.text('Add Prompt');
    await tester.scrollUntilVisible(add, 400,
        scrollable: find.byType(Scrollable).first);
    await tap(tester, add);
    final toggle = find.widgetWithText(SwitchListTile, permission);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tap(tester, toggle);
    await tap(tester, find.text('Cancel'));
    expect(Prefs().userPrompts, isEmpty);
    await tap(tester, add);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, 'Outline');
    await tester.enterText(fields.last, 'Draw an outline.');
    await tap(tester, toggle);
    await tap(tester, find.text('Confirm'));
    expect(Prefs().userPrompts.single.allowTool, isTrue);
    expect(Prefs().userPrompts.single.enabled, isTrue);
    await tap(tester, find.byIcon(Icons.edit));
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tap(tester, toggle);
    expect(Prefs().userPrompts.single.allowTool, isTrue);
    await tap(tester, find.text('Save'));
    expect(Prefs().userPrompts.single.allowTool, isFalse);
    expect(Prefs().userPrompts.single.enabled, isTrue);
    expect(Prefs().userPrompts.single.content, 'Draw an outline.');
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });
}
