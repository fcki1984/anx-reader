import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/settings_page/translate.dart';
import 'package:anx_reader/service/sync/v2/work_preferences_codec.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Reader extends Fake implements ActiveReaderBridge {
  @override
  final book = Book.mock().copyWith(id: 5, md5: 'a' * 32);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({'locale': 'fr'});
    await Prefs().initPrefs();
    Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  });

  test('legacy target Auto falls back without rewriting the original on read',
      () async {
    final prefs = Prefs();
    final old = {
      'translateFrom': 'auto',
      'translateTo': 'Auto',
      'fullTextTranslateFrom': 'ja',
      'fullTextTranslateTo': 'auto',
      'translationRequirements': 'Keep names.',
    };
    for (final entry in old.entries) {
      await prefs.prefs.setString(entry.key, entry.value);
    }
    expect(prefs.translateFrom, LangListEnum.auto);
    expect(prefs.translateTo, LangListEnum.french);
    expect(prefs.fullTextTranslateFrom, LangListEnum.japanese);
    expect(prefs.fullTextTranslateTo, LangListEnum.french);
    expect(prefs.prefs.get('translateTo'), 'Auto');
    expect(WorkPreferencesCodec.encode('translation', old), {
      'translateFrom': 'Auto',
      'fullTextTranslateFrom': 'ja',
      'translationRequirements': 'Keep names.',
    });
    final patch = WorkPreferencesCodec.decode('translation', old, {});
    expect(patch['translateTo'], isNull);
    expect(patch['fullTextTranslateTo'], isNull);
    expect(patch['translateFrom'], 'Auto');
    expect(WorkPreferencesCodec.encode('translation', {'translateTo': 'en-US'}),
        {'translateTo': 'en'});
    prefs.translateTo = LangListEnum.auto;
    expect(prefs.prefs.containsKey('translateTo'), isFalse);
    expect(prefs.translateTo, LangListEnum.french);
    await prefs.saveLocaleToPrefs('zh-TW');
    expect(prefs.translateTo, LangListEnum.traditionalChinese);
    await prefs.saveLocaleToPrefs('zh');
    expect(prefs.fullTextTranslateTo, LangListEnum.simplifiedChinese);
  });

  testWidgets('a local default follows the system language and script',
      (tester) async {
    final prefs = Prefs();
    await prefs.saveLocaleToPrefs('System');
    expect(prefs.locale, isNull);
    final platform = tester.binding.platformDispatcher;
    addTearDown(platform.clearLocaleTestValue);
    for (final (locale, expected) in const [
      (Locale('ja', 'JP'), LangListEnum.japanese),
      (Locale('zh', 'TW'), LangListEnum.traditionalChinese),
      (
        Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
        LangListEnum.traditionalChinese
      ),
      (Locale('zh', 'CN'), LangListEnum.simplifiedChinese),
      (Locale('zz'), LangListEnum.english),
    ]) {
      platform.localeTestValue = locale;
      expect(WidgetsBinding.instance.platformDispatcher.locale, locale);
      expect(prefs.prefs.containsKey('translateTo'), isFalse);
      expect(prefs.translateTo, expected);
      expect(prefs.fullTextTranslateTo, expected);
    }
  });

  Future<void> show(WidgetTester tester, Widget content, Locale locale) async {
    await tester.pumpWidget(MaterialApp(
      locale: locale,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(body: content),
    ));
    await tester.pumpAndSettle();
  }

  testWidgets(
      'all four language pickers clear only their own override in all four locales',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(340, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prefs = Prefs();
    Future<void> tap(String key) async {
      final item = find.byKey(ValueKey(key));
      await tester.ensureVisible(item);
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pumpAndSettle();
    }

    for (final locale in const [
      Locale('en'),
      Locale('zh'),
      Locale('zh', 'CN'),
      Locale('zh', 'TW')
    ]) {
      prefs.translateFrom = LangListEnum.german;
      prefs.translateTo = LangListEnum.japanese;
      prefs.fullTextTranslateFrom = LangListEnum.korean;
      prefs.fullTextTranslateTo = LangListEnum.english;
      await show(tester, const TranslateSetting(), locale);
      final l = L10n.of(tester.element(find.byType(TranslateSetting)));
      final keys = {
        'selection-language-from': 'translateFrom',
        'selection-language-to': 'translateTo',
        'full-language-from': 'fullTextTranslateFrom',
        'full-language-to': 'fullTextTranslateTo',
      };
      final remaining = keys.values.toSet();
      for (final item in keys.entries) {
        final source = item.key.endsWith('-from');
        await tap(item.key);
        final follow =
            find.byKey(const ValueKey('translation-language-default'));
        expect(
            find.descendant(
                of: follow,
                matching: find.text(l.settingsTranslateFollowDefault)),
            findsOneWidget);
        expect(
            find.descendant(
                of: follow,
                matching:
                    find.text(source ? l.settingsTranslateAuto : 'Français')),
            findsOneWidget);
        expect(find.byKey(const ValueKey('translation-language-Auto')),
            source ? findsOneWidget : findsNothing);
        await tap('translation-language-default');
        remaining.remove(item.value);
        expect(
            prefs.prefs.getKeys().intersection(keys.values.toSet()), remaining);
        expect(tester.takeException(), isNull);
      }
      await tap('selection-language-from');
      await tap('translation-language-Auto');
      expect(prefs.prefs.get('translateFrom'), 'Auto');
      expect(prefs.prefs.get('fullTextTranslateFrom'), isNull);
    }
  });

  testWidgets(
      'the selection menu restores defaults and can pin a matching language without a second request',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final prefs = Prefs();
    prefs.translateFrom = LangListEnum.japanese;
    prefs.translateTo = LangListEnum.english;
    final calls = <String>[];
    await show(
        tester,
        TranslationMenu(
          content: 'Cloud',
          mode: SelectionMode.translate,
          onCollapse: () {},
          request: (mode, content, {required from, required to, contextText}) {
            calls.add('${from.code}:${to.code}');
            return Stream.value(calls.last);
          },
        ),
        const Locale('en'));
    Future<void> select(String key, Finder item) async {
      await tester.tap(find.byKey(ValueKey(key)));
      await tester.pumpAndSettle();
      await tester.tap(item);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    await tester.pump(const Duration(milliseconds: 350));
    await select(
        'selection-to', find.byKey(const ValueKey('selection-default-to')));
    await select(
        'selection-from', find.byKey(const ValueKey('selection-default-from')));
    expect(calls, ['ja:en', 'ja:fr', 'Auto:fr']);
    expect(prefs.prefs.get('translateFrom'), isNull);
    expect(prefs.prefs.get('translateTo'), isNull);
    await select('selection-from', find.text('Auto').last);
    expect(prefs.prefs.get('translateFrom'), 'Auto');
    expect(calls, hasLength(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'selection memory cache follows the current book, target glossary and translation requirements',
      (tester) async {
    final reader = _Reader();
    ActiveReaderRegistry.attach(reader);
    addTearDown(() => ActiveReaderRegistry.detach(reader));
    final prefs = Prefs();
    prefs.translateService = TranslateService.ai;
    prefs.translateTo = LangListEnum.french;
    final state = GlobalKey<TranslationMenuState>();
    var requests = 0;
    Future<void> select(SelectionMode mode) async {
      await show(
          tester,
          TranslationMenu(
            key: state,
            bookId: reader.book.id,
            content: 'Cloud',
            mode: mode,
            onCollapse: () {},
            request: (mode, content,
                    {required from, required to, contextText}) =>
                Stream.value(mode == SelectionMode.explain
                    ? 'Explanation'
                    : 'Result ${++requests}'),
          ),
          const Locale('en'));
      await tester.pump(const Duration(milliseconds: 350));
    }

    Future<void> revisit(int expected) async {
      await select(SelectionMode.explain);
      await select(SelectionMode.translate);
      expect(state.currentState!.completedResult, 'Result $expected');
      expect(requests, expected);
    }

    await select(SelectionMode.translate);
    await revisit(1);
    prefs.translationRequirements = 'Keep names.';
    await revisit(2);
    final book = 'md5:${'a' * 32}';
    await prefs.saveBookGlossary(
        book, LangListEnum.english, {'Cloud': 'other language'});
    await prefs.saveBookGlossary(
        'md5:${'b' * 32}', LangListEnum.french, {'Cloud': 'other book'});
    await revisit(2);
    await prefs.saveBookGlossary(book, LangListEnum.french, {'Cloud': 'Nuage'});
    await revisit(3);
    await revisit(3);
  });
}
