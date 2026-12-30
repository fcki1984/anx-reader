import 'package:provider/provider.dart' as app;
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/widgets/settings/theme_mode.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('phone opens appearance directly, without duplicate shortcuts',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    await tester.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(app.ChangeNotifierProvider<Prefs>.value(
        value: Prefs(),
        child: ProviderScope(
            child: MaterialApp(
          navigatorKey: navigatorKey,
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('zh', 'CN'),
          home: const SettingsPage(),
        ))));
    await tester.pumpAndSettle();
    final l = L10n.of(tester.element(find.byType(SettingsPage)));
    expect(find.text(l.settingsMoreSettings), findsNothing);
    expect(find.byType(ChangeThemeMode), findsNothing);
    expect(find.byType(Switch), findsNothing);
    expect(find.text(l.settingsReading), findsOneWidget);
    expect(find.text(l.settingsSync), findsNothing);
    expect(find.text('Anx Cloud'), findsOneWidget);
    expect(
        find.text('${l.cloudConnect} • ${l.exportAndImport}'), findsOneWidget);
    await tester.tap(find.text(l.settingsAppearance));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPageBody), findsOneWidget);
    expect(find.byType(ChangeThemeMode), findsOneWidget);
  });
}
