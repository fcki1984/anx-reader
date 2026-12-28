import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final (width, height, scale) in [
    (390.0, 810.0, 1.0),
    (390.0, 480.0, 1.0),
    (320.0, 480.0, 1.5)
  ]) {
    testWidgets(
        'phone comic defaults scroll at $width x $height and $scale text',
        (t) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, height);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: Scaffold(
            body: SettingsPageBuilder(
              isMobile: true,
              id: 1,
              selectedIndex: 0,
              setDetail: (_, __) {},
              icon: const Icon(Icons.book),
              title: 'Comic',
              sections: const ComicDefaultsPage(),
              subTitles: const ['mode'],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Comic'));
      await t.pumpAndSettle();
      expect(find.byType(ComicSettings), findsOneWidget);
      expect(t.takeException(), isNull);
      final control = find.byType(Slider);
      await t.ensureVisible(control);
      await t.pumpAndSettle();
      expect(control.hitTestable(), findsOneWidget);
      expect(t.widget<Slider>(control).min, 20);
      await t.tapAt(t.getTopLeft(control) + const Offset(2, 20));
      await t.pumpAndSettle();
      expect(t.takeException(), isNull);
      final savedWidth = Prefs().prefs.getInt('comicDefaultWidth');
      expect(savedWidth, 20);
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(
        MaterialApp(
          locale: const Locale('zh', 'CN'),
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Scaffold(
            body: SettingsPageBuilder(
              isMobile: true,
              id: 1,
              selectedIndex: 0,
              setDetail: (_, __) {},
              icon: const Icon(Icons.book),
              title: 'Comic',
              sections: const ComicDefaultsPage(),
              subTitles: const ['mode'],
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.text('Comic'));
      await t.pumpAndSettle();
      expect(t.widget<Slider>(find.byType(Slider)).value, savedWidth);
    });
  }
}
