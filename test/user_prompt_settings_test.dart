import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/settings_page/ai.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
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
    expect(AiToolRegistry.byId('saved_prompt'), isNull);
    expect(Prefs().prefs.getString('userPrompts'), oldPrompts);
  });

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await Scrollable.ensureVisible(tester.element(finder), alignment: 0.5);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  testWidgets('legacy templates are export only with no public prompt settings',
      (tester) async {
    const original = '[{"name":"old","content":"a draft"}]';
    await Prefs().prefs.setString('userPrompts', original);
    String? copied;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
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
    final copy = find.text('Copy my old templates');
    await tester.scrollUntilVisible(copy, 350,
        scrollable: find.byType(Scrollable).first);
    expect(find.text('Add Prompt'), findsNothing);
    expect(find.text('AI Prompts'), findsNothing);
    await tap(tester, copy);
    expect(Prefs().prefs.getString('userPrompts'), original);
    expect(copied, original);
    expect(Prefs().prefs.getBool('legacyTemplatesCopied'), isTrue);
    await tester.pumpAndSettle();
    expect(copy, findsNothing);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
  });

  test('only recoverable templates offer a copy and empty data stays intact',
      () async {
    expect(legacyTemplatesToCopy(), isNull);
    for (final raw in [
      ' [ ] ',
      'null',
      '[]',
      '{}',
      'broken',
      '[{"content":" "}]'
    ]) {
      await Prefs().prefs.setString('userPrompts', raw);
      expect(legacyTemplatesToCopy(), isNull);
      expect(Prefs().prefs.getString('userPrompts'), raw);
    }
    const raw = '[{"content":"draft","legacy":true}]';
    await Prefs().prefs.setString('userPrompts', raw);
    expect(legacyTemplatesToCopy(), raw);
    await Prefs().prefs.setBool('legacyTemplatesCopied', true);
    expect(legacyTemplatesToCopy(), isNull);
    expect(Prefs().prefs.getString('userPrompts'), raw);
  });
}
