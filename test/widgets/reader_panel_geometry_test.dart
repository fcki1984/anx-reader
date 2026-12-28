import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
  });
  for (final chat in [true, false]) {
    testWidgets(
        'No Android bounds: one expansion and stable top on hide, chat=$chat',
        (tester) async {
      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const content = SizedBox.expand(key: ValueKey('body'));
      await tester.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          home: Align(
              alignment: Alignment.bottomCenter,
              child: ReaderPanel(
                  initial: chat ? 0.62 : .48,
                  avoidKeyboard: !chat,
                  child: chat ? const Scaffold(body: content) : content))));
      await tester.pumpAndSettle();
      final body = find.byKey(const ValueKey('body'));
      final top = tester.getTopLeft(body).dy;
      expect(top, closeTo(780 * (chat ? 0.38 : .52) + 28, .01));
      tester.view.viewInsets = const FakeViewPadding(bottom: 1);
      await tester.pump();
      expect(tester.getTopLeft(body).dy, closeTo(top, .01));
      await tester.pumpAndSettle();
      for (final inset in [1.0, 180.0, 300.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pump();
        expect(tester.getTopLeft(body).dy, 28);
        expect(tester.getBottomLeft(body).dy, 780 - inset);
      }
      // Without Android animation bounds, keep the single completed expansion.
      for (final inset in [180.0, 1.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: inset);
        await tester.pump();
        expect(tester.getTopLeft(body).dy, 28);
        expect(tester.getBottomLeft(body).dy, 780 - inset);
      }
      tester.view.physicalSize = const Size(780, 360);
      tester.view.viewInsets = const FakeViewPadding(bottom: 190);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, 28);
      expect(tester.getBottomLeft(body).dy, 170);
      tester.view.physicalSize = const Size(360, 780);
      tester.view.viewInsets = const FakeViewPadding();
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, 28);
      await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, closeTo(top, .01));
      await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, 28);
      await tester.tap(find.byKey(const ValueKey('reader-panel-grip')));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(body).dy, closeTo(top, .01));
    });
  }
}
