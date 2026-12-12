import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final hide in [false, true]) {
    testWidgets(
        'status and gesture insets stay outside the navigation bar (auto hide $hide)',
        (tester) async {
      SharedPreferences.setMockInitialValues({});
      await Prefs().initPrefs();
      tester.view.physicalSize = const Size(440, 968);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      int selected = -1;
      for (final top in [0.0, 56.0]) {
        tester.view.padding = FakeViewPadding(top: top, bottom: 32);
        tester.view.viewPadding = FakeViewPadding(top: top, bottom: 32);
        await tester.pumpWidget(MaterialApp(
            home: MobileHomeFrame(
          autoHide: hide,
          selected: 0,
          onSelect: (v) => selected = v,
          destinations: [
            for (final name in ['Books', 'Stats', 'AI', 'Notes', 'Settings'])
              NavigationDestination(icon: const Icon(Icons.book), label: name)
          ],
          body: (controller) => ListView.builder(
              controller: controller,
              itemCount: 30,
              itemExtent: 64,
              itemBuilder: (_, i) => Text('book $i')),
        )));
        await tester.pumpAndSettle();
        final rect = tester.getRect(find.byType(NavigationBar));
        expect(rect.height, 66);
        expect(rect.bottom, lessThanOrEqualTo(968 - 32));
        expect(
            tester.getCenter(find.text('Books')).dy - rect.top, lessThan(61));
        if (!hide)
          expect(tester.getBottomLeft(find.byType(ListView)).dy,
              lessThanOrEqualTo(rect.top));
        await tester.tap(find.text('Settings'));
        expect(selected, 4);
        expect(tester.takeException(), isNull);
      }
      if (!hide) {
        await tester.drag(find.byType(ListView), const Offset(0, -2300));
        await tester.pumpAndSettle();
        expect(tester.getBottomLeft(find.text('book 29')).dy,
            lessThan(tester.getTopLeft(find.byType(NavigationBar)).dy));
      }
    });
  }
}
