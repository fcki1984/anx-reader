import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('reading settings dialog opens, switches tabs and closes',
      (tester) async {
    tester.view.physicalSize = const Size(800, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    Prefs().useBookStyles = true;
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigatorKey,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showMoreSettings(ReadingSettings.style),
            child: const Text('Open reading settings'),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    for (var i = 0; i < 4; i++) {
      await tester.tap(find.text('Open reading settings'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('Controlled by the book’s CSS'), findsOneWidget);
      await tester.tap(find.text('Other').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('Swap Page Turn Area'), findsOneWidget);
      final hover = find.text('Mouse Hover to Show Menu');
      expect(hover, findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(80, 90));
      await tester.pump();
      expect(hover, findsOneWidget);
      await mouse.removePointer();
      await tester.pump();
      expect(hover, findsNothing);
      expect(Prefs().showMenuOnHover, isTrue);
      navigatorKey.currentState!.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.byType(Dialog), findsNothing);
      expect(find.text('Open reading settings'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
  });
}
