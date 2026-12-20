import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/appearance.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('main reader languages have matching keys and ICU variables', () {
    Map<String, Set<String>> entries(String locale) {
      final values =
          jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
              as Map<String, dynamic>;
      // Match variable names, including nested variables in plural bodies.
      final variable = RegExp(r'\{([A-Za-z_]\w*)\s*[,}]');
      return {
        for (final e in values.entries)
          if (!e.key.startsWith('@'))
            e.key:
                variable.allMatches(e.value as String).map((m) => m[1]!).toSet()
      };
    }

    final base = entries('en');
    for (final name in ['zh', 'zh-CN', 'zh-TW']) {
      final localized = entries(name);
      expect(localized.keys.toSet(), base.keys.toSet(), reason: name);
      for (final key in base.keys) {
        expect(localized[key], base[key], reason: '$name $key');
      }
    }
  });
  testWidgets('System preference stays stable and uses localized labels',
      (t) async {
    SharedPreferences.setMockInitialValues({'locale': 'System'});
    await Prefs().initPrefs();
    expect(Prefs().locale, isNull);
    for (final entry in {
      const Locale('en'): 'Follow system',
      const Locale('zh', 'CN'): '跟随系统',
      const Locale('zh', 'TW'): '跟隨系統'
    }.entries) {
      await t.runAsync(() => L10n.delegate.load(entry.key));
      await t.pumpWidget(MaterialApp(
          locale: entry.key,
          supportedLocales: L10n.supportedLocales,
          localizationsDelegates: L10n.localizationsDelegates,
          home: Builder(
              builder: (context) =>
                  Text(languageOptions(context).first.keys.first))));
      await t.pumpAndSettle();
      expect(find.text(entry.value), findsOneWidget);
      final context = t.element(find.text(entry.value));
      expect(languageOptions(context).first.values.first, 'System');
      if (entry.key.countryCode == 'TW') {
        final l = L10n.of(context);
        expect(l.notesJsonImportSuccess(3), contains('3 則筆記'));
        expect(l.settingsAdvancedHttpProxyPort, contains('連接埠'));
        expect(l.searchDefaultEngine, contains('搜尋引擎'));
        expect(l.aiToolReadingHistoryName, '閱讀紀錄');
      }
    }
  });
}
