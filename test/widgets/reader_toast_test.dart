import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  for (final reduced in [false, true]) {
    testWidgets(
        'Notice follows a moving keyboard and releases taps, reduced=$reduced',
        (t) async {
      final view = t.view;
      view.devicePixelRatio = 1;
      view.physicalSize = const Size(320, 640);
      addTearDown(view.resetDevicePixelRatio);
      addTearDown(view.resetPhysicalSize);
      addTearDown(view.resetViewInsets);
      int taps = 0;
      await t.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
              disableAnimations: reduced,
              textScaler: const TextScaler.linear(1.3)),
          child: child!,
        ),
        home: Builder(builder: (context) {
          AnxToast.init(context);
          return GestureDetector(
              onTap: () => taps++,
              behavior: HitTestBehavior.opaque,
              child: const SizedBox.expand());
        }),
      ));
      const message = '已保存到本书笔记，可在原文处继续讨论';
      AnxToast.show(message);
      await t.pump();
      final text = find.text(message);
      final original = t.getTopLeft(text).dy;
      await t.pump(const Duration(milliseconds: 200));
      expect(original - t.getTopLeft(text).dy, closeTo(reduced ? 0 : 7, .05));
      expect(t.getBottomLeft(text).dy, inInclusiveRange(590, 615));
      expect(t.getSize(text).height, greaterThan(48));
      view.viewInsets = const FakeViewPadding(bottom: 280);
      await t.pump();
      final box = t.getRect(text);
      expect(box.bottom, inInclusiveRange(265, 294));
      expect(box.top, greaterThan(0));
      await t.tapAt(box.center);
      expect(taps, 1);
      AnxToast.show('已复制');
      await t.pump();
      expect(text, findsNothing);
      expect(find.text('已复制'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 2200));
      await t.pumpAndSettle();
      expect(find.text('已复制'), findsNothing);
      expect(t.takeException(), isNull);
    });
  }
}
