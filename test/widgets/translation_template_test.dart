import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('a single translation template allows a draft, save and reset',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'aiPrompt_fullTextTranslate': 'Original preference',
      'translateTo': 'fr',
    });
    await Prefs().initPrefs();
    await tester.binding.setSurfaceSize(const Size(340, 650));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('zh', 'CN'),
      home: const Scaffold(body: TranslateSetting()),
    ));
    await tester.pumpAndSettle();
    Future<void> tap(String text) async {
      final item = find.text(text);
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    await tester.scrollUntilVisible(find.text('翻译模板'), 260);
    expect(find.text('AI 提示词'), findsNothing);
    await tap('翻译模板');
    expect(find.textContaining('只输出译文'), findsOneWidget);
    expect(find.text('Original preference'), findsOneWidget);
    expect(find.text('测试翻译'), findsOneWidget);
    final testButton = tester.widget<FilledButton>(find.ancestor(
        of: find.text('测试翻译'), matching: find.bySubtype<FilledButton>()));
    expect(testButton.onPressed, isNull);
    await tester.enterText(find.byType(TextField).first, '新译法');
    expect(Prefs().translationRequirements, 'Original preference');
    await tap('保存');
    expect(Prefs().translationRequirements, '新译法');
    await tap('翻译模板');
    await tap('恢复默认');
    expect(find.text('新译法'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(Prefs().translationRequirements, '新译法');
    await tap('翻译模板');
    await tap('恢复默认');
    await tap('保存');
    expect(Prefs().translationRequirements, isEmpty);
    expect(tester.takeException(), isNull);
  });
}
