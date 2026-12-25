import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

/// Uses the real Android IME and system back gestures, not TestTextInput or
/// synthetic window metrics. Run first, while android_smoke_test.sh has
/// animations enabled on disposable API 34/36 AVDs.
void registerReaderMotionTest() {
  testWidgets('Reader panel follows the Android IME, reversal and recovery',
      (t) async {
    expect(t.testTextInput.isRegistered, isFalse);
    final events = <KeyboardMotion>[];
    void collect() {
      final motion = ReaderKeyboard.motion.value;
      if (motion != null) events.add(motion);
    }

    ReaderKeyboard.listen();
    ReaderKeyboard.motion.addListener(collect);
    addTearDown(() {
      ReaderKeyboard.motion.removeListener(collect);
      ReaderKeyboard.channel.setMethodCallHandler(null);
      ReaderKeyboard.motion.value = null;
    });
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: const Scaffold(body: Text('Book'))));
    await t.pumpAndSettle();
    final context = t.element(find.text('Book'));
    showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        builder: (_) => const ReaderPanel(
            child:
                Align(alignment: Alignment.bottomCenter, child: TextField())));
    await t.pumpAndSettle();
    final grip = find.byKey(const ValueKey('reader-panel-grip'));
    final top = t.getTopLeft(grip).dy;
    final field = find.byType(TextField);
    final view = View.of(t.element(field));

    Future<void> waitForIme(bool visible) async {
      for (var i = 0; i < 160; i++) {
        await t.pump(const Duration(milliseconds: 50));
        if (events.isNotEmpty &&
            events.last.visible == visible &&
            (view.viewInsets.bottom > 0) == visible) {
          break;
        }
      }
      expect(events.any((e) => e.visible == null && e.upper > 0), isTrue,
          reason: 'Missing native IME callback. Events $events');
      expect(events.last.visible, visible, reason: 'Events $events');
      await t.pump(const Duration(milliseconds: 200));
      expect(view.viewInsets.bottom > 0, visible);
      debugPrint('ANX IME visible=$visible bounds=${events.last.upper} '
          'Flutter=${view.viewInsets.bottom} top=${t.getTopLeft(grip).dy}');
    }

    // 1. Open IME cleanly, confirm panel expansion and editor alignment.
    await t.tap(field);
    await waitForIme(true);
    final expanded = t.getTopLeft(grip).dy;
    expect(expanded, lessThan(top));
    expect(
        t.getBottomLeft(field).dy,
        closeTo(
            (view.physicalSize.height - view.viewInsets.bottom) /
                view.devicePixelRatio,
            2));
    events.clear();
    debugPrint('ANX_PANEL_HIDE_IME');
    await waitForIme(false);
    expect(t.getTopLeft(grip).dy, closeTo(expanded, 1));
    expect(field, findsOneWidget);

    // 2. Collapse back to initial height, then trigger a mid-open reversal and
    // verify the panel recovers cleanly on the next open.
    await t.tap(grip);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, closeTo(top, 2));
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
    events.clear();
    await t.tap(field);
    for (var i = 0; i < 160; i++) {
      await t.pump(const Duration(milliseconds: 25));
      if (events.any((e) => e.visible == null && e.upper > 0) ||
          view.viewInsets.bottom > 0) {
        break;
      }
    }
    expect(events.isNotEmpty || view.viewInsets.bottom > 0, isTrue,
        reason: 'IME did not start opening before reversal check');
    debugPrint('ANX_PANEL_REVERSE_IME');
    for (var i = 0; i < 160; i++) {
      await t.pump(const Duration(milliseconds: 50));
      if (view.viewInsets.bottom == 0 &&
          events.isNotEmpty &&
          events.last.visible == false) {
        break;
      }
    }
    await t.pump(const Duration(milliseconds: 200));
    expect(events.isNotEmpty && events.last.visible == false, isTrue,
        reason: 'IME reversal did not settle to hidden. Events $events');
    expect(view.viewInsets.bottom, 0);
    expect(field, findsOneWidget);
    expect(find.text('Book'), findsOneWidget);
    debugPrint('ANX IME reversed top=${t.getTopLeft(grip).dy} '
        'initial=$top expanded=$expanded events=$events');

    // Recover by opening IME again and hiding cleanly.
    FocusManager.instance.primaryFocus?.unfocus();
    await t.pumpAndSettle();
    events.clear();
    await t.tap(field);
    await waitForIme(true);
    expect(t.getTopLeft(grip).dy, closeTo(expanded, 2));
    expect(
        t.getBottomLeft(field).dy,
        closeTo(
            (view.physicalSize.height - view.viewInsets.bottom) /
                view.devicePixelRatio,
            2));
    events.clear();
    debugPrint('ANX_PANEL_HIDE_IME');
    await waitForIme(false);
    expect(t.getTopLeft(grip).dy, closeTo(expanded, 1));

    Navigator.of(context).pop();
    await t.pumpAndSettle();
    expect(find.text('Book'), findsOneWidget);

    // 3. On API 36, verify real system back gestures close only the topmost
    // window/layer (TopDialog -> Layer -> Book) while logging window focus.
    if (const bool.fromEnvironment('TEST_BACK_GESTURE')) {
      final nav = Navigator.of(context);
      nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('Layer'))),
      ));
      await t.pumpAndSettle();
      expect(find.text('Layer'), findsOneWidget);
      showDialog<void>(
        context: t.element(find.text('Layer')),
        builder: (_) => const AlertDialog(
          title: Text('TopDialog'),
          content: Text('Only this dialog should close first.'),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text('TopDialog'), findsOneWidget);

      final x1 = (view.physicalSize.width * 0.01).round().clamp(4, 24);
      final x2 = (view.physicalSize.width * 0.45).round();
      final y = (view.physicalSize.height * 0.5).round();

      Future<void> waitUntilGone(Finder target, String stage) async {
        for (var i = 0; i < 120; i++) {
          await t.pump(const Duration(milliseconds: 50));
          if (target.evaluate().isEmpty) return;
        }
        fail('Expected $stage to dismiss via system back gesture');
      }

      debugPrint('ANX_BACK_SWIPE $x1 $y $x2 $y dialog');
      await waitUntilGone(find.text('TopDialog'), 'TopDialog');
      await t.pumpAndSettle();
      expect(find.text('Layer'), findsOneWidget);

      debugPrint('ANX_BACK_SWIPE $x1 $y $x2 $y layer');
      await waitUntilGone(find.text('Layer'), 'Layer');
      await t.pumpAndSettle();
      expect(find.text('Book'), findsOneWidget);
      debugPrint('ANX API36 back gesture top-layer stack: PASS');
    }

    debugPrint('ANX_PANEL_IME_DONE');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
