import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/providers/total_reading_time.dart';
import 'package:anx_reader/utils/color_scheme.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:provider/provider.dart' as app;
import 'package:anx_reader/widgets/statistic/statistics_dashboard_title.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Time extends TotalReadingTime {
  @override
  Future<int> build() async => 12345678;
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('Pine and Indigo share type, control sizes and dialog surfaces',
      (tester) async {
    await tester.pumpWidget(const SizedBox());
    final context = tester.element(find.byType(SizedBox));
    for (final preset in [ReaderPalette.pine, ReaderPalette.indigo]) {
      SharedPreferences.setMockInitialValues({'themeColor': preset.seed});
      await Prefs().initPrefs();
      for (final brightness in Brightness.values) {
        final theme = colorSchema(Prefs(), context, brightness);
        expect(theme.colorScheme.primary.toARGB32(),
            brightness == Brightness.dark ? preset.nightPrimary : preset.seed);
        expect(theme.appBarTheme.titleTextStyle!.fontSize, 24);
        expect(theme.dialogTheme.titleTextStyle!.fontSize, 20);
        expect(theme.dialogTheme.backgroundColor,
            theme.colorScheme.surfaceContainer);
        expect(theme.textTheme.titleMedium!.fontSize, 18);
        expect(theme.listTileTheme.titleTextStyle!.fontSize, 16);
        expect(theme.textTheme.bodySmall!.fontSize, 14);
        expect(theme.textTheme.labelSmall!.fontSize, 12);
        expect(theme.iconButtonTheme.style!.minimumSize!.resolve({}),
            const Size.square(48));
        expect(theme.navigationRailTheme.selectedIconTheme!.size, 24);
        expect(theme.appBarTheme.actionsIconTheme!.size, 22);
        expect(theme.textButtonTheme.style!.iconSize!.resolve({}), 18);
      }
    }
  });

  for (final width in [320.0, 960.0]) {
    testWidgets('Settings and reading totals support large text at $width',
        (tester) async {
      tester.view.physicalSize = Size(width, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      Future<void> open(Widget child) async {
        await tester.pumpWidget(ProviderScope(
          overrides: [totalReadingTimeProvider.overrideWith(_Time.new)],
          child: Builder(
            builder: (context) => MaterialApp(
              theme: colorSchema(Prefs(), context, Brightness.dark),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: const TextScaler.linear(1.8)),
                child: child!,
              ),
              home: child,
            ),
          ),
        ));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await open(app.ChangeNotifierProvider<Prefs>.value(
          value: Prefs(), child: const SettingsPage()));
      expect(tester.getSize(find.byType(SettingsPageBuilder).first).height,
          greaterThanOrEqualTo(48));
      expect(
          find.descendant(
              of: find.byType(SettingsPageBuilder),
              matching: find.byType(Switch)),
          findsNothing);
      expect(find.byType(SettingsPageBody),
          width > 600 ? findsOneWidget : findsNothing);
      await open(const Scaffold(body: TotalReadTime()));
      expect(find.byType(TotalReadTime), findsOneWidget);
    });
  }
}
