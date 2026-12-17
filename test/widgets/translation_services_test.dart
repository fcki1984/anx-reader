import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/page/settings_page/reading_cache.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
      'existing choices survive migration and removal is scoped to an unused service',
      () async {
    SharedPreferences.setMockInitialValues({
      'translateService': 'googleWeb',
      'fullTextTranslateService': 'microsoft',
      'translateServiceConfig_deepl': '{"api_key":"old"}',
    });
    final p = Prefs();
    await p.initPrefs();
    expect(
        p.translationServices,
        unorderedEquals([
          TranslateService.googleWeb,
          TranslateService.microsoftApi,
          TranslateService.deepl
        ]));
    expect(p.removeTranslationService(TranslateService.googleWeb), isFalse);
    expect(p.removeTranslationService(TranslateService.microsoftApi), isFalse);
    p.addTranslationService(TranslateService.bingWeb);
    p.addTranslationService(TranslateService.bingWeb);
    expect(p.translationServices, hasLength(4));
    expect(
        p.getTranslateServiceConfig(TranslateService.deepl)?['api_key'], 'old');
    expect(p.removeTranslationService(TranslateService.deepl), isTrue);
    expect(p.getTranslateServiceConfig(TranslateService.deepl), isNull);
    expect(p.translateService, TranslateService.googleWeb);
  });

  testWidgets(
      'only configured services are listed, full text excludes websites, cancel leaves no credentials',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await t.binding.setSurfaceSize(const Size(340, 750));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(const MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: Locale('zh', 'CN'),
        home: Scaffold(body: TranslateSetting())));
    await t.pumpAndSettle();
    final ctx = t.element(find.byType(TranslateSetting));
    final p = Prefs();
    const google = TranslateService.googleWeb;
    const deepl = TranslateService.deepl;
    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.tap(f);
      await t.pumpAndSettle();
    }

    expect(find.byType(ReadingCacheTile), findsOneWidget);
    expect(find.text(deepl.getLabel(ctx)), findsNothing);
    expect(p.translationServices, isEmpty);
    await tap(find.text('添加服务'));
    await tap(find.text(deepl.getLabel(ctx)));
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(p.translationServices, isEmpty);
    await tap(find.text('添加服务'));
    await tap(find.text(google.getLabel(ctx)));
    expect(find.byKey(const ValueKey(google)), findsOneWidget);
    expect(p.translateService, TranslateService.bingWeb);
    await tap(find.text(TranslateService.bingWeb.getLabel(ctx)));
    await tap(find.descendant(
        of: find.byType(BottomSheet),
        matching: find.text(google.getLabel(ctx))));
    expect(find.text(google.getLabel(ctx)), findsNWidgets(2));
    expect(find.text(TranslateService.bingWeb.getLabel(ctx)), findsNothing);
    p.translateService = TranslateService.bingWeb;
    await t.pumpAndSettle();
    expect(find.text(google.getLabel(ctx)), findsOneWidget);
    await tap(find.text(p.fullTextTranslateService.getLabel(ctx)));
    expect(
        find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text(google.getLabel(ctx))),
        findsNothing);
    await tap(find.descendant(
        of: find.byType(BottomSheet), matching: find.text('添加服务')));
    expect(
        find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text(TranslateService.bingWeb.getLabel(ctx))),
        findsNothing);
    await tap(find.text(deepl.getLabel(ctx)));
    await tap(find.widgetWithText(FilledButton, '添加服务'));
    expect(p.fullTextTranslateService, deepl);
    expect(find.byKey(const ValueKey(deepl)), findsOneWidget);
    await tap(find.byKey(const ValueKey(google)));
    await tap(find.text('移除'));
    await tap(find.widgetWithText(TextButton, '移除').last);
    expect(p.translationServices,
        unorderedEquals([TranslateService.bingWeb, deepl]));
  });
  testWidgets('AI translation displays its effective scene model', (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().saveAiProviders(const [
      AiProvider(
          id: 'test',
          title: 'Test',
          model: 'global',
          models: ['translation'],
          protocol: AiProtocol.openai,
          url: 'https://translate.invalid',
          apiKeys: [AiApiKey(id: 'k', key: 'secret')])
    ]);
    await setAiRoute(AiScenario.translate,
        const AiRoute(providerId: 'test', model: 'translation'));
    Prefs().translateService = TranslateService.ai;
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            locale: Locale('zh', 'CN'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(body: TranslateSetting()))));
    await t.pumpAndSettle();
    expect(find.text('Test · translation'), findsOneWidget);
    expect(find.textContaining('global'), findsNothing);
    await t.tap(find.text('Test · translation'));
    await t.pumpAndSettle();
    expect(find.byKey(const ValueKey(AiScenario.translate)), findsOneWidget);
    expect(find.byKey(const ValueKey(AiScenario.ocr)), findsNothing);
    await t.tap(find.byKey(const ValueKey('scene-translate')));
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(TranslateSetting)));
    expect(find.text(l.aiSceneOff), findsOneWidget);
    await setAiScenarioEnabled(AiScenario.translate, true);
    await t.tap(find.byKey(const ValueKey(TranslateService.ai)));
    await t.pumpAndSettle();
    expect(
        find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('Test · translation')),
        findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
  });

  testWidgets('an unconfigured AI translation links to provider setup',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    Prefs().translateService = TranslateService.ai;
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            locale: Locale('zh', 'CN'),
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            home: Scaffold(body: TranslateSetting()))));
    await t.pumpAndSettle();
    final action = find.textContaining('前往配置');
    await t.ensureVisible(action);
    await t.pumpAndSettle();
    await t.tap(action);
    await t.pumpAndSettle();
    expect(find.text('供应商配置中心'), findsOneWidget);
    expect(find.byKey(const ValueKey(AiScenario.translate)), findsOneWidget);
  });
}
