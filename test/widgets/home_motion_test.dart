import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/settings_page/settings_page.dart';
import 'package:anx_reader/service/vibration_service.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  testWidgets('Android settings have a Material title', (t) async {
    await t.pumpWidget(const MaterialApp(
        home: SettingsPageBody(
            title: 'Settings', isMobile: true, sections: Text('content'))));
    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byType(CupertinoSliverNavigationBar), findsNothing);
  });

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    testWidgets('settings transitions follow motion changes on $platform',
        (t) async {
      const page = Scaffold(body: Text('Settings child'));
      for (final reduce in [false, true, false]) {
        await t.pumpWidget(MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(disableAnimations: reduce),
            child: const Text('Home'),
          ),
        ));
        final context = t.element(find.text('Home'));
        final route = settingsRoute(page, context: context);
        if (reduce) {
          expect(route.transitionDuration, Duration.zero);
          expect(route.reverseTransitionDuration, Duration.zero);
        } else if (platform == TargetPlatform.windows) {
          expect(route, isA<PageRouteBuilder<void>>());
          expect(route.transitionDuration, greaterThan(Duration.zero));
          expect(route.reverseTransitionDuration, greaterThan(Duration.zero));
        } else {
          expect(route, isA<MaterialPageRoute<void>>());
        }
        Navigator.of(context).push(route);
        await t.pumpAndSettle();
        expect(find.text('Settings child'), findsOneWidget);
        await t.binding.handlePopRoute();
        await t.pumpAndSettle();
        expect(find.text('Home'), findsOneWidget);
      }
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('selection feedback uses one system click and respects opt out',
      (t) async {
    final clicks = <Object?>[];
    final messenger = t.binding.defaultBinaryMessenger;
    for (final name in ['vibration', 'haptic_feedback']) {
      final channel = MethodChannel(name);
      messenger.setMockMethodCallHandler(channel, (_) async => false);
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') clicks.add(call.arguments);
      return null;
    });
    addTearDown(() =>
        messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await VibrationService.selection();
    Prefs().reduceVibrationFeedback = true;
    await VibrationService.selection();
    expect(clicks, ['HapticFeedbackType.selectionClick']);
  });

  for (final reduce in [false, true]) {
    testWidgets('bottom bar and body move together, reduce=$reduce', (t) async {
      final child = find.byType(ListView);
      final bar = find.byType(NavigationBar);
      await t.pumpWidget(MaterialApp(
        supportedLocales: L10n.supportedLocales,
        localizationsDelegates: L10n.localizationsDelegates,
        home: MediaQuery(
          data: MediaQueryData(disableAnimations: reduce),
          child: MobileHomeFrame(
            autoHide: true,
            selected: 0,
            destinations: const [
              NavigationDestination(icon: Icon(Icons.book), label: 'Shelf'),
              NavigationDestination(icon: Icon(Icons.settings), label: 'Other')
            ],
            onSelect: (_) {},
            body: (controller) => ListView.builder(
                controller: controller,
                itemCount: 100,
                itemExtent: 64,
                itemBuilder: (_, i) => Text('Row $i')),
          ),
        ),
      ));
      await t.pumpAndSettle();
      final start = t.getBottomLeft(child).dy;
      final gesture = await t.startGesture(t.getCenter(child));
      await gesture.moveBy(const Offset(0, -150));
      await gesture.moveBy(const Offset(0, -90));
      await t.pump();
      if (reduce) {
        expect(bar, findsNothing);
        expect(t.getBottomLeft(child).dy, 600);
      } else {
        for (final ms in [8, 16, 35]) {
          await t.pump(Duration(milliseconds: ms));
          expect(bar, findsOneWidget);
          expect(t.getBottomLeft(child).dy, inExclusiveRange(start, 600));
          expect(t.getTopLeft(bar).dy,
              closeTo(t.getBottomLeft(child).dy + 4, .01));
        }
      }
      final before = t.getBottomLeft(child).dy;
      await gesture.moveBy(const Offset(0, 60));
      await t.pump();
      await t.pump(const Duration(milliseconds: 16));
      expect(t.getBottomLeft(child).dy, lessThan(before));
      await gesture.up();
      await t.pumpAndSettle();
      expect(t.getBottomLeft(child).dy, start);
    });
  }
}
