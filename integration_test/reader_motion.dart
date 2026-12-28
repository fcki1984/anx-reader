import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Observe each native metric. Polling the test UI or waiting for the host's
/// adb round trip can miss the IME's entire opening transition.
class _ImeFrames with WidgetsBindingObserver {
  _ImeFrames(this.observe);
  final VoidCallback observe;

  @override
  void didChangeMetrics() => observe();
}

/// Uses the system keyboard on disposable Android AVDs. Run first, while
/// android_smoke_test.sh has system animations enabled.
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
        home: const Scaffold(
            resizeToAvoidBottomInset: false,
            body: Align(
                alignment: Alignment.bottomCenter, child: Text('Book')))));
    await t.pumpAndSettle();
    final context = t.element(find.text('Book'));
    final book = t.getRect(find.text('Book'));
    const draft = 'A draft\nSecond line\nThird line';
    final input = TextEditingController(text: draft);
    addTearDown(input.dispose);
    final nav = Navigator.of(context);
    var closes = 0;
    var taps = 0;
    showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        enableDrag: false,
        builder: (_) => ReaderPanel(
            child: Align(
                alignment: Alignment.bottomCenter,
                child: TextField(
                    controller: input,
                    maxLines: 3,
                    onTapAlwaysCalled: true,
                    onTap: () => taps++)))).then((_) => closes++);
    await t.pumpAndSettle();
    final grip = find.byKey(const ValueKey('reader-panel-grip'));
    final top = t.getTopLeft(grip).dy;
    final field = find.byType(TextField);
    final view = View.of(t.element(field));
    final editorState = t.state(field);
    final focus = t.widget<EditableText>(find.byType(EditableText)).focusNode;
    expect(view.viewInsets.bottom, 0);
    expect(focus.hasFocus, isFalse);
    // The portrait AVDs have room for a half-height sheet below the status bar.
    final halfway = (view.physicalSize.height + view.padding.top) /
        (2 * view.devicePixelRatio);
    expect(top, closeTo(halfway, 2));

    Future<void> tapEditor(String phase, {int? offset}) async {
      final before = taps;
      final wasFocused = focus.hasPrimaryFocus;
      expect(field.hitTestable(), findsOneWidget);
      if (offset == null) {
        await t.tap(field);
      } else {
        // Repeated taps at the same point are a word-selection gesture.
        // Recover by placing a caret inside the first line of the draft.
        final editor = t.state<EditableTextState>(find.byType(EditableText));
        final render = editor.renderEditable;
        final caret = render.getLocalRectForCaret(TextPosition(offset: offset));
        await t.tapAt(render.localToGlobal(caret.center));
      }
      expect(taps, before + 1, reason: 'Editor did not receive tap: $phase');
      debugPrint('ANX IME tap=$phase count=$taps focusedBefore=$wasFocused '
          'focusedAfter=${focus.hasPrimaryFocus} inset=${view.viewInsets.bottom}');
    }

    void checkRestored(double target, [String expectedDraft = draft]) {
      expect(field, findsOneWidget);
      expect(t.state(field), same(editorState));
      expect(input.text, expectedDraft);
      expect(closes, 0);
      expect(t.getTopLeft(grip).dy, closeTo(target, 2));
      expect(t.getRect(find.text('Book')), book);
    }

    Future<void> waitForIme(bool visible,
        {List<double>? samples, double? fixedTop}) async {
      for (var i = 0; i < 160; i++) {
        await t.pump(const Duration(milliseconds: 50));
        if (fixedTop != null) {
          expect(t.getTopLeft(grip).dy, closeTo(fixedTop, 2),
              reason: 'An already expanded panel must stay at the same top');
        }
        if (events.isNotEmpty &&
            events.last.visible == visible &&
            (view.viewInsets.bottom > 0) == visible) {
          break;
        }
      }
      final state = 'taps=$taps focused=${focus.hasPrimaryFocus} '
          'inset=${view.viewInsets.bottom} motion=${ReaderKeyboard.motion.value} '
          'events=$events samples=$samples closes=$closes';
      expect(events.any((e) => e.visible == null && e.upper > 0), isTrue,
          reason: 'Missing native IME callback. $state');
      expect(events.last.visible, visible, reason: state);
      await t.pump();
      expect(field, findsOneWidget);
      expect(view.viewInsets.bottom > 0, visible, reason: state);
      if (visible) expect(focus.hasPrimaryFocus, isTrue, reason: state);
      debugPrint('ANX IME visible=$visible bounds=${events.last.upper} '
          'Flutter=${view.viewInsets.bottom} top=${t.getTopLeft(grip).dy}');
    }

    // 1. Open IME cleanly, confirm panel expansion and editor alignment.
    await tapEditor('initial');
    await waitForIme(true);
    final expanded = t.getTopLeft(grip).dy;
    expect(expanded, closeTo(view.padding.top / view.devicePixelRatio, 2));
    expect(expanded, lessThan(top));
    expect(
        t.getBottomLeft(field).dy,
        closeTo(
            (view.physicalSize.height - view.viewInsets.bottom) /
                view.devicePixelRatio,
            2));
    events.clear();
    debugPrint('ANX_PANEL_HIDE_IME');
    await waitForIme(false, fixedTop: expanded);
    checkRestored(expanded);

    // Reverse the real IME while 0 < inset < upper. Exercise both an IME
    // request and the path where Android delivers Back to Flutter itself.
    // A real Back can leave the connection attached or close it. Tap the
    // same editor in either case. Forcing unfocus here sends a second
    // clearClient/hide just as Android is about to show the keyboard again.
    for (final viaBack in [false, true]) {
      if (viaBack) {
        // Test a fresh, incomplete expansion as well as a reversal while
        // already expanded. Shrinking a hidden IME must not send another hide.
        await t.tap(grip);
        await t.pumpAndSettle();
        checkRestored(top);
      }
      events.clear();
      Future<bool>? back;
      Future<void>? hide;
      bool? focusedAtReversal;
      final samples = <double>[];
      void observe() {
        final height = view.viewInsets.bottom;
        final motion = ReaderKeyboard.motion.value;
        samples.add(height);
        if (back != null ||
            hide != null ||
            motion == null ||
            motion.visible != null ||
            height <= 0 ||
            height >= motion.upper) {
          return;
        }
        focusedAtReversal = focus.hasPrimaryFocus;
        debugPrint('ANX IME reverse viaBack=$viaBack partial=$height '
            'upper=${motion.upper}');
        // Platform callbacks can run outside the tester's active pump zone.
        // Reverse on this exact frame and check the result after pump returns.
        if (viaBack) {
          back = nav.maybePop();
        } else {
          hide = SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
        }
      }

      final frames = _ImeFrames(observe);
      t.binding.addObserver(frames);
      ReaderKeyboard.motion.addListener(observe);
      try {
        await tapEditor(viaBack ? 'reverseBack' : 'reverseHide');
        await waitForIme(false,
            samples: samples, fixedTop: viaBack ? null : expanded);
        expect(back ?? hide, isNotNull,
            reason: 'No intermediate Android IME frame: $samples, $events');
        expect(focusedAtReversal, isTrue);
        if (viaBack) {
          expect(await back, isTrue,
              reason: 'Back must be handled by the panel');
        } else {
          await hide;
        }
        checkRestored(viaBack ? top : expanded);
        debugPrint('ANX IME reversed viaBack=$viaBack '
            'top=${t.getTopLeft(grip).dy} initial=$top expanded=$expanded '
            'events=$events insets=$samples');
      } finally {
        ReaderKeyboard.motion.removeListener(observe);
        t.binding.removeObserver(frames);
      }
    }

    // Recover by opening IME again and hiding cleanly.
    events.clear();
    const insertion = 3;
    await tapEditor('recovery', offset: insertion);
    await waitForIme(true);
    expect(t.getTopLeft(grip).dy, closeTo(expanded, 2));
    expect(
        t.getBottomLeft(field).dy,
        closeTo(
            (view.physicalSize.height - view.viewInsets.bottom) /
                view.devicePixelRatio,
            2));
    expect(input.text, draft);
    expect(input.selection.isCollapsed, isTrue);
    expect(input.selection.extentOffset, insertion);
    var restoredDraft = draft;
    if (const bool.fromEnvironment('TEST_READER_MOTION')) {
      // The AVD sends KEYCODE_X to the active editor. Verify the actual
      // insertion point and both untouched sides of the multiline draft.
      final cursor = input.selection;
      expect(cursor.isValid && cursor.isCollapsed, isTrue);
      final before = cursor.textBefore(draft);
      final after = cursor.textAfter(draft);
      debugPrint('ANX_PANEL_TYPE_IME');
      for (var i = 0; i < 160 && input.text == draft; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      expect(input.text, anyOf('${before}x$after', '${before}X$after'),
          reason: 'Android input must arrive at offset ${cursor.start}');
      expect(input.selection.isCollapsed, isTrue);
      expect(input.selection.extentOffset, cursor.start + 1);
      restoredDraft = input.text;
      expect(focus.hasPrimaryFocus, isTrue);
      expect(view.viewInsets.bottom, greaterThan(0));
      debugPrint('ANX IME input restored at offset=${cursor.start}');
    }
    final selection = input.selection;
    events.clear();
    debugPrint('ANX_PANEL_HIDE_IME');
    await waitForIme(false, fixedTop: expanded);
    checkRestored(expanded, restoredDraft);
    expect(input.selection, selection);

    // The following, distinct system Back must close exactly the panel.
    debugPrint('ANX_PANEL_CLOSE_SHEET');
    for (var i = 0; i < 160 && field.evaluate().isNotEmpty; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
    await t.pumpAndSettle();
    expect(field, findsNothing);
    expect(closes, 1);
    expect(nav.canPop(), isFalse);
    expect(t.getRect(find.text('Book')), book);

    // 3. In gesture mode, verify real system back gestures close only the topmost
    // window/layer (TopDialog -> Layer -> Book) while logging window focus.
    if (const bool.fromEnvironment('TEST_BACK_GESTURE')) {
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
      debugPrint('ANX Android back gesture top-layer stack: PASS');
    }

    debugPrint('ANX_PANEL_IME_DONE');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
