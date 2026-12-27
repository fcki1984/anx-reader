import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/ai/chat_scroll.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
  });

  final grip = find.byKey(const ValueKey('reader-panel-grip'));
  final sheet = find.byType(ReaderPanel);
  final field = find.byType(TextField);
  final original = find.text('Original line');
  const draft = 'Start\nSecond line\nThird line\nFourth line\nLast line';

  Future<BuildContext> reader(
    WidgetTester t, {
    Size size = const Size(400, 800),
    bool reduced = false,
    TargetPlatform platform = TargetPlatform.android,
    double scale = 1,
  }) async {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    addTearDown(() => ReaderKeyboard.motion.value = null);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: ThemeData(platform: platform),
      builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale), disableAnimations: reduced),
          child: child!),
      home: const Scaffold(
          resizeToAvoidBottomInset: false,
          body: Align(
              alignment: Alignment.bottomCenter, child: Text('Original line'))),
    ));
    await t.pumpAndSettle();
    return t.element(original);
  }

  Future<void> open(BuildContext context, {bool chat = false, Widget? child}) {
    const editor = Align(
        alignment: Alignment.bottomCenter,
        child: TextField(minLines: 1, maxLines: 3));
    return showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        enableDrag: false,
        useSafeArea: true,
        builder: (_) => ReaderPanel(
            avoidKeyboard: !chat,
            child: child ?? (chat ? const Scaffold(body: editor) : editor)));
  }

  Future<void> inset(WidgetTester t, double value, {int ms = 16}) async {
    t.view.viewInsets = FakeViewPadding(bottom: value);
    await t.pump(Duration(milliseconds: ms));
  }

  for (final chat in [false, true]) {
    testWidgets('Half screen, multiline IME and two Back actions, chat=$chat',
        (t) async {
      final context = await reader(t);
      final book = t.getRect(original);
      var closed = 0;
      open(context, chat: chat).then((_) => closed++);
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, 400);
      expect(t.testTextInput.isVisible, isFalse);
      final state = t.state(field);
      await t.enterText(field, draft);
      await t.pump();
      expect(t.getTopLeft(grip).dy, 400);
      ReaderKeyboard.motion.value = (upper: 300, visible: null);
      for (final value in [10.0, 100.0, 170.0, 270.0, 300.0]) {
        await inset(t, value);
        expect(t.getTopLeft(grip).dy, closeTo(400 * (1 - value / 300), .1));
        expect(t.getBottomLeft(field).dy, closeTo(800 - value, .1));
        expect(t.getRect(original), book);
      }
      ReaderKeyboard.motion.value = (upper: 300, visible: true);
      await t.pump();
      await t.binding.handlePopRoute();
      await t.pump();
      expect(sheet, findsOneWidget);
      expect(t.testTextInput.isVisible, isFalse);
      ReaderKeyboard.motion.value = (upper: 300, visible: null);
      for (final value in [283.0, 220.0, 110.0, 40.0, 0.0]) {
        await inset(t, value, ms: 8);
        expect(t.getTopLeft(grip).dy, closeTo(400 * (1 - value / 300), .1));
        expect(t.getBottomLeft(field).dy, closeTo(800 - value, .1));
        expect(t.state(field), same(state));
        expect(t.getRect(original), book);
      }
      ReaderKeyboard.motion.value = (upper: 300, visible: false);
      await t.pumpAndSettle();
      expect(find.text(draft), findsOneWidget);
      expect(closed, 0);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(closed, 1);
      expect(sheet, findsNothing);
      expect(t.getRect(original), book);
      expect(Navigator.of(context).canPop(), isFalse);
    });
  }

  testWidgets(
      'Back during Android IME start keeps the only sheet and the draft',
      (t) async {
    final context = await reader(t);
    open(context);
    await t.pumpAndSettle();
    final initial = t.getRect(sheet);
    for (final opening in [0.0, 116.0]) {
      await t.enterText(field, draft);
      ReaderKeyboard.motion.value = (upper: 300, visible: null);
      // For zero, dispatch Back in the same event turn as the native start.
      if (opening > 0) await inset(t, opening);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(sheet, findsOneWidget);
      expect(t.testTextInput.isVisible, isFalse);
      ReaderKeyboard.motion.value = (upper: 300, visible: false);
      await inset(t, 0);
      expect(t.getRect(sheet), initial);
      expect(find.text(draft), findsOneWidget);
    }
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
  });

  testWidgets(
      'Short entry and reversed close preserve the original tool height',
      (t) async {
    final context = await reader(t);
    const key = ValueKey('plain-tool');
    final body = find.byKey(key);
    showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => const SizedBox(
            key: key,
            width: double.infinity,
            height: 245,
            child: ColoredBox(color: Colors.white)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 8));
    final start = t.getTopLeft(body).dy;
    expect(start, inExclusiveRange(555, 590));
    expect(t.getSize(body).height, 245);
    final barrier = find.byType(AnimatedModalBarrier);
    double alpha() =>
        t.widget<AnimatedModalBarrier>(barrier.last).color.value!.a;
    final first = alpha();
    expect(first, greaterThan(0));
    await t.pump(const Duration(milliseconds: 33));
    final middle = t.getTopLeft(body).dy;
    expect(middle, inExclusiveRange(555, start));
    expect(alpha(), greaterThan(first));
    await t.pumpAndSettle();
    expect(t.getTopLeft(body).dy, 555);
    final full = alpha();
    await t.tapAt(const Offset(20, 20));
    await t.pump();
    await t.pump(const Duration(milliseconds: 70));
    expect(t.getTopLeft(body).dy, inExclusiveRange(555, 590));
    expect(alpha(), inExclusiveRange(0, full));
    await t.pumpAndSettle();
    expect(body, findsNothing);
    expect(barrier, findsNothing);
  });

  testWidgets('A cancelled pull past halfway keeps a regular reader tool',
      (t) async {
    final context = await reader(t);
    const key = ValueKey('plain-tool');
    final body = find.byKey(key);
    var closes = 0;
    showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => const SizedBox(
            key: key,
            width: double.infinity,
            height: 245,
            child: ColoredBox(color: Colors.white))).then((_) => closes++);
    await t.pumpAndSettle();
    final rect = t.getRect(body);
    expect(rect.width, 400);
    final drag = await t.startGesture(rect.topCenter + const Offset(0, 15));
    await drag.moveBy(const Offset(0, 24));
    await drag.moveBy(const Offset(0, 160));
    await t.pump();
    expect(t.getTopLeft(body).dy, greaterThan(rect.top + rect.height / 2));
    await drag.moveBy(const Offset(0, -180));
    await t.pump();
    expect(t.getTopLeft(body).dy, closeTo(rect.top, .1));
    await drag.moveBy(const Offset(0, 155));
    await t.pump();
    expect(t.getTopLeft(body).dy, closeTo(rect.top + 155, .1));
    await drag.cancel();
    await t.pumpAndSettle();
    expect(closes, 0);
    expect(t.getRect(body), rect);
    await t.fling(body, const Offset(0, 160), 1800);
    await t.pumpAndSettle();
    expect(body, findsNothing);
    expect(closes, 1);
    expect(find.byType(AnimatedModalBarrier), findsNothing);
  });

  testWidgets(
      'A downward drag follows the finger, cancels and then closes once',
      (t) async {
    final context = await reader(t);
    var closed = 0;
    open(context).then((_) => closed++);
    await t.pumpAndSettle();
    final top = t.getTopLeft(grip).dy;
    final gesture = await t.startGesture(t.getCenter(grip));
    await gesture.moveBy(const Offset(0, 24));
    for (final y in [40.0, 170.0, 90.0, 216.0]) {
      final now = t.getTopLeft(grip).dy;
      await gesture.moveBy(Offset(0, top + y - now));
      await t.pump(const Duration(milliseconds: 8));
      expect(t.getTopLeft(grip).dy, closeTo(top + y, .05));
    }
    await gesture.cancel();
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, top);
    expect(closed, 0);
    await t.fling(grip, const Offset(0, 160), 1800);
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(closed, 1);
    expect(original, findsOneWidget);
    expect(Navigator.of(context).canPop(), isFalse);
  });

  Future<bool?> predictive(WidgetTester t, String method,
      [double? progress]) async {
    const channel = SystemChannels.backGesture;
    final result = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(MethodCall(
          method,
          progress == null
              ? null
              : {
                  'touchOffset': [1 + 280 * progress, 200.0],
                  'progress': progress,
                  'swipeEdge': 0,
                })),
      null,
    );
    await t.pump();
    return channel.codec.decodeEnvelope(result!) as bool?;
  }

  testWidgets(
      'Predictive Back tracks the real surface and a late commit consumes one route',
      (t) async {
    final context = await reader(t);
    final nav = Navigator.of(context);
    var closes = 0;
    for (final external in [false, true]) {
      open(context).then((_) => closes++);
      await t.pumpAndSettle();
      final initial = t.getRect(sheet);
      final state = t.state(field);
      for (final cancel in [true, false]) {
        expect(await predictive(t, 'startBackGesture', 0), isTrue);
        expect(nav.userGestureInProgress, isTrue);
        for (final progress in [.7, .35, .58]) {
          await predictive(t, 'updateBackGestureProgress', progress);
          expect(t.getTopLeft(sheet).dy,
              closeTo(initial.top + initial.height * progress, .05));
        }
        if (cancel) {
          await predictive(t, 'cancelBackGesture');
          await t.pumpAndSettle();
          expect(t.getRect(sheet), initial);
          expect(t.state(field), same(state));
        } else {
          if (external) {
            nav.pop();
            await t.pumpAndSettle();
          }
          await predictive(t, 'commitBackGesture');
          await t.pumpAndSettle();
          expect(field, findsNothing);
          expect(original, findsOneWidget);
        }
        expect(nav.userGestureInProgress, isFalse);
      }
    }
    expect(closes, 2);
    expect(nav.canPop(), isFalse);
  });

  testWidgets(
      'Cancel on an expanded sheet keeps the focused multiline editor and its caret',
      (t) async {
    final context = await reader(t);
    open(context);
    await t.pumpAndSettle();
    await t.enterText(field, draft);
    ReaderKeyboard.motion.value = (upper: 295, visible: null);
    await inset(t, 295);
    ReaderKeyboard.motion.value = (upper: 295, visible: true);
    await t.pumpAndSettle();
    final rect = t.getRect(sheet);
    final text = t.state<EditableTextState>(find.byType(EditableText));
    final editable = text.renderEditable;
    final caret =
        editable.getLocalRectForCaret(TextPosition(offset: draft.length));
    expect(
        editable.localToGlobal(caret.bottomCenter).dy, lessThanOrEqualTo(505));
    expect(text.widget.focusNode.hasFocus, isTrue);
    final drag = await t.startGesture(t.getCenter(grip));
    await drag.moveBy(const Offset(0, 24));
    await drag.moveBy(const Offset(0, 270));
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getTopLeft(sheet).dy, closeTo(rect.top + 270, .1));
    expect(t.getSize(sheet), rect.size);
    expect(text.widget.focusNode.hasFocus, isTrue);
    await drag.cancel();
    await t.pumpAndSettle();
    expect(t.getRect(sheet), rect);
    expect(t.state<EditableTextState>(find.byType(EditableText)), same(text));
    expect(t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
        isTrue);
    expect(find.text(draft), findsOneWidget);
    expect(t.getBottomLeft(field).dy, 505);
    expect(await predictive(t, 'startBackGesture', 0), isFalse);
    await predictive(t, 'cancelBackGesture');
    expect(t.getRect(sheet), rect);
    expect(find.text(draft), findsOneWidget);
    await t.binding.handlePopRoute();
    ReaderKeyboard.motion.value = (upper: 295, visible: false);
    await inset(t, 0);
    expect(t.getTopLeft(grip).dy, 400);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
  });

  testWidgets(
      'A committed pull while typing respects a draft guard then closes once',
      (t) async {
    final context = await reader(t);
    final saved = ValueNotifier(false);
    addTearDown(saved.dispose);
    var vetoes = 0;
    var pops = 0;
    open(context,
            child: ValueListenableBuilder<bool>(
                valueListenable: saved,
                builder: (_, canPop, child) => PopScope<Object?>(
                      canPop: canPop,
                      onPopInvokedWithResult: (didPop, _) {
                        if (!didPop) vetoes++;
                      },
                      child: child!,
                    ),
                child: const Align(
                    alignment: Alignment.bottomCenter,
                    child: TextField(maxLines: 3))))
        .then((_) => pops++);
    await t.pumpAndSettle();
    await t.enterText(field, draft);
    ReaderKeyboard.motion.value = (upper: 295, visible: null);
    await inset(t, 295);
    ReaderKeyboard.motion.value = (upper: 295, visible: true);
    await t.pumpAndSettle();
    final rect = t.getRect(sheet);
    await t.fling(grip, const Offset(0, 340), 1350);
    await t.pumpAndSettle();
    expect(vetoes, 1);
    expect(pops, 0);
    expect(t.getRect(sheet), rect);
    expect(find.text(draft), findsOneWidget);
    expect(t.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
        isTrue);
    saved.value = true;
    await t.pump();
    await t.fling(grip, const Offset(0, 340), 1350);
    await t.pumpAndSettle();
    expect(vetoes, 1);
    expect(pops, 1);
    expect(sheet, findsNothing);
    expect(original, findsOneWidget);
    expect(find.byType(AnimatedModalBarrier), findsNothing);
  });

  testWidgets(
      'A child draft veto is honored for drag and barrier and never dismisses twice',
      (t) async {
    final context = await reader(t);
    final saved = ValueNotifier(false);
    addTearDown(saved.dispose);
    var vetoes = 0;
    var pops = 0;
    open(context,
            child: ValueListenableBuilder<bool>(
                valueListenable: saved,
                builder: (_, canPop, child) => PopScope<Object?>(
                      canPop: canPop,
                      onPopInvokedWithResult: (didPop, _) {
                        if (!didPop) vetoes++;
                      },
                      child: child!,
                    ),
                child: const Center(child: Text('Draft'))))
        .then((_) => pops++);
    await t.pumpAndSettle();
    final rect = t.getRect(sheet);
    await t.fling(grip, const Offset(0, 140), 1200);
    await t.pumpAndSettle();
    expect(vetoes, 1);
    expect(pops, 0);
    expect(t.getRect(sheet), rect);
    await t.tapAt(const Offset(5, 5));
    await t.pumpAndSettle();
    expect(vetoes, 2);
    expect(pops, 0);
    saved.value = true;
    await t.pump();
    await t.fling(grip, const Offset(0, 140), 1200);
    await t.pumpAndSettle();
    expect(pops, 1);
    expect(sheet, findsNothing);
    expect(original, findsOneWidget);
  });

  testWidgets(
      'Interrupted dismissal and repeated reopen leave no scrim or live field',
      (t) async {
    final context = await reader(t);
    final nav = Navigator.of(context);
    var closes = 0;
    for (final ms in [8, 16, 33, 75, 110, 180]) {
      open(context).then((_) => closes++);
      await t.pump();
      await t.pump(Duration(milliseconds: ms));
      expect(sheet, findsOneWidget);
      final before = t.getTopLeft(grip).dy;
      nav.pop();
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(before, .01));
      // Reopen while the previous reverse animation is still running.
      open(context).then((_) => closes++);
      await t.pumpAndSettle();
      expect(sheet, findsOneWidget);
      expect(t.getTopLeft(grip).dy, 400);
      expect(find.byType(AnimatedModalBarrier), findsOneWidget);
      nav.pop();
      await t.pumpAndSettle();
      expect(field, findsNothing);
      expect(find.byType(AnimatedModalBarrier), findsNothing);
      expect(nav.canPop(), isFalse);
      expect(t.takeException(), isNull);
    }
    expect(closes, 12);
  });

  testWidgets('Rapid reopen can reuse the reader chat GlobalKey during exit',
      (t) async {
    final context = await reader(t);
    final nav = Navigator.of(context);
    final key = GlobalKey();
    void show() {
      open(context,
          child: Align(
              alignment: Alignment.bottomCenter,
              child: TextField(key: key, maxLines: 3)));
    }

    show();
    await t.pumpAndSettle();
    expect(key.currentState, isNotNull);
    nav.pop();
    await t.pump();
    await t.pump(const Duration(milliseconds: 32));
    show();
    await t.pump();
    expect(t.takeException(), isNull);
    await t.pumpAndSettle();
    expect(sheet, findsOneWidget);
    expect(find.byKey(key), findsOneWidget);
    await t.enterText(field, draft);
    await t.pumpAndSettle();
    expect(find.text(draft), findsOneWidget);
    nav.pop();
    await t.pumpAndSettle();
    expect(nav.canPop(), isFalse);
    expect(find.byType(AnimatedModalBarrier), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets(
      'Reduced motion settles in one frame and keeps touch and accessible controls',
      (t) async {
    final context = await reader(t, reduced: true, scale: 1.8);
    open(context);
    await t.pump();
    expect(t.getTopLeft(grip).dy, 400);
    expect(find.bySemanticsLabel('Expand panel'), findsOneWidget);
    final drag = await t.startGesture(t.getCenter(grip));
    await drag.moveBy(const Offset(0, 24));
    await drag.moveBy(const Offset(0, 105));
    await t.pump();
    expect(t.getTopLeft(grip).dy, closeTo(505, .1));
    await drag.cancel();
    await t.pump();
    expect(t.getTopLeft(grip).dy, 400);
    await t.tap(grip);
    await t.pump();
    expect(t.getTopLeft(grip).dy, 0);
    expect(find.bySemanticsLabel('Shrink panel'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
  });

  testWidgets(
      'Windows hardware input can expand, edit and return without synthetic IME height',
      (t) async {
    final context = await reader(t,
        size: const Size(1024, 800), platform: TargetPlatform.windows);
    open(context);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 400);
    expect(t.getSize(grip).width, lessThanOrEqualTo(680));
    await t.enterText(field, draft);
    await t.pumpAndSettle();
    expect(t.view.viewInsets.bottom, 0);
    expect(t.getTopLeft(grip).dy, 0);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 400);
    expect(find.text(draft), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(original, findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets(
      'Short landscape window and live rotation keep the editor and draft visible',
      (t) async {
    final context = await reader(t, size: const Size(640, 320), scale: 1.6);
    open(context);
    await t.pumpAndSettle();
    final fieldState = t.state(field);
    await t.enterText(field, draft);
    ReaderKeyboard.motion.value = (upper: 213, visible: null);
    for (final height in [17.0, 126.0, 213.0]) {
      await inset(t, height);
      expect(t.getBottomLeft(field).dy, closeTo(320 - height, .1));
      expect(find.text(draft), findsOneWidget);
      expect(t.takeException(), isNull);
    }
    t.view.physicalSize = const Size(400, 800);
    ReaderKeyboard.motion.value = (upper: 213, visible: false);
    await inset(t, 0);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 400);
    expect(t.state(field), same(fieldState));
    expect(t.takeException(), isNull);
  });

  for (final chat in [false, true]) {
    testWidgets(
        'Focusing during short entry keeps the editor at the keyboard, chat=$chat',
        (t) async {
      final context = await reader(t);
      open(context, chat: chat);
      await t.pump();
      await t.pump(const Duration(milliseconds: 16));
      await t.enterText(field, draft);
      ReaderKeyboard.motion.value = (upper: 300, visible: null);
      for (final height in [17.0, 40.0, 70.0, 162.0, 260.0, 300.0]) {
        await inset(t, height, ms: 8);
        expect(t.getBottomLeft(field).dy, closeTo(800 - height, .1));
      }
      await t.pumpAndSettle();
      expect(t.getBottomLeft(field).dy, 500);
    });
  }

  for (final tap in [false, true]) {
    testWidgets(
        'Windows focus from a button to the editor protects the first Escape, tap=$tap',
        (t) async {
      final context = await reader(t,
          size: const Size(1024, 800), platform: TargetPlatform.windows);
      final button = FocusNode();
      final input = FocusNode();
      addTearDown(button.dispose);
      addTearDown(input.dispose);
      var closes = 0;
      open(context,
          child: Column(children: [
            TextButton(
                focusNode: button,
                onPressed: () {},
                child: const Text('Action')),
            TextField(focusNode: input, maxLines: 3),
          ])).then((_) => closes++);
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.tab);
      await t.pumpAndSettle();
      expect(button.hasPrimaryFocus, isTrue);
      expect(t.getTopLeft(grip).dy, 400);
      if (tap) {
        await t.tap(field);
      } else {
        await t.sendKeyEvent(LogicalKeyboardKey.tab);
      }
      await t.pumpAndSettle();
      expect(input.hasPrimaryFocus, isTrue);
      await t.enterText(field, draft);
      await t.pumpAndSettle();
      final top = t.getTopLeft(grip).dy;
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect((top, closes), (0.0, 0));
      expect(input.hasFocus, isFalse);
      expect(find.text(draft), findsOneWidget);
      expect(t.getTopLeft(grip).dy, 400);

      // Moving back to a button in the same panel must remove the editor's
      // keyboard guard. An ordinary Escape can now dismiss this route.
      input.requestFocus();
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, 0);
      button.requestFocus();
      await t.pumpAndSettle();
      expect(button.hasPrimaryFocus, isTrue);
      expect(t.getTopLeft(grip).dy, 400);
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
      await t.pumpAndSettle();
      expect(closes, 1);
      expect(sheet, findsNothing);
      expect(original, findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }

  testWidgets('Windows ignores another editor in the same route or a dialog',
      (t) async {
    final context = await reader(t, platform: TargetPlatform.windows);
    const outside = ValueKey('outside-editor');
    const dialog = ValueKey('dialog-editor');
    showReaderSheet<void>(
        context: context,
        isScrollControlled: true,
        enableDrag: false,
        builder: (_) => const Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(key: outside),
              Flexible(
                  child: ReaderPanel(
                      child: Align(
                          alignment: Alignment.bottomCenter,
                          child: TextField()))),
            ]));
    await t.pumpAndSettle();
    final initial = t.getRect(sheet);
    await t.enterText(find.byKey(outside), 'a different editor');
    await t.pumpAndSettle();
    expect(t.getRect(sheet), initial);
    showDialog<void>(
        context: t.element(sheet),
        builder: (_) => const AlertDialog(content: TextField(key: dialog)));
    await t.pumpAndSettle();
    await t.enterText(find.byKey(dialog), 'a different route');
    await t.pumpAndSettle();
    expect(t.getRect(sheet), initial);
    Navigator.of(t.element(find.byKey(dialog))).pop();
    await t.pumpAndSettle();
    expect(t.getRect(sheet), initial);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(original, findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final reverse in [false, true]) {
    for (final typing in [false, true]) {
      testWidgets(
          'Scrolling history into the top cannot close a draft, reverse=$reverse, typing=$typing',
          (t) async {
        final context = await reader(t);
        final scroll = reverse ? ChatScrollController() : ScrollController();
        addTearDown(scroll.dispose);
        var closes = 0;
        final contents = Column(children: [
          Expanded(
              child: ListView.builder(
                  controller: scroll,
                  itemExtent: 60,
                  itemCount: 60,
                  reverse: reverse,
                  shrinkWrap: reverse,
                  itemBuilder: (_, i) {
                    final row = Text('History $i');
                    return i == 0 && scroll is ChatScrollController
                        ? ChatTail(anchor: scroll.anchor, child: row)
                        : row;
                  })),
          const TextField(maxLines: 3),
        ]);
        open(context,
                chat: reverse,
                child: reverse ? Scaffold(body: contents) : contents)
            .then((_) => closes++);
        await t.pumpAndSettle();
        await t.enterText(field, draft);
        if (typing) {
          ReaderKeyboard.motion.value = (upper: 295, visible: null);
          await inset(t, 295);
          ReaderKeyboard.motion.value = (upper: 295, visible: true);
        } else {
          FocusManager.instance.primaryFocus?.unfocus();
        }
        await t.pumpAndSettle();
        final rect = t.getRect(sheet);
        final state = t.state(field);
        final edge = reverse ? scroll.position.maxScrollExtent : 0.0;
        final direction = reverse ? -1.0 : 1.0;
        scroll.jumpTo(edge + direction * 80);
        await t.pump();
        final start =
            t.getTopLeft(find.byType(ListView)) + const Offset(120, 82);
        final gesture = await t.startGesture(start);
        await gesture.moveBy(const Offset(0, 24));
        await gesture.moveBy(Offset(0, 56 + rect.height * .4));
        await t.pump(const Duration(milliseconds: 16));
        expect(scroll.offset, closeTo(edge, .1));
        expect(t.getTopLeft(grip).dy, closeTo(rect.top + rect.height * .4, .1));
        await gesture.moveBy(Offset(0, -rect.height * .05));
        await t.pump(const Duration(milliseconds: 16));
        expect(
            t.getTopLeft(grip).dy, closeTo(rect.top + rect.height * .35, .1));
        await gesture.up();
        await t.pumpAndSettle();
        expect(closes, 0);
        expect(t.getRect(sheet), rect);
        expect(t.state(field), same(state));
        expect(find.text(draft), findsOneWidget);
        expect(t.testTextInput.isVisible, typing);
        expect(scroll.offset, closeTo(edge, .1));

        // A separate pull beginning at the visual top can dismiss the sheet.
        await t.flingFrom(start, Offset(0, rect.height * .45), 1600);
        await t.pumpAndSettle();
        expect(closes, 1);
        expect(sheet, findsNothing);
        expect(original, findsOneWidget);
      });
    }
  }

  for (final reverse in [false, true]) {
    testWidgets(
        'A list hands only excess motion to the modal and can reverse, reverse=$reverse',
        (t) async {
      final context = await reader(t);
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      open(context,
          child: ListView.builder(
              controller: scroll,
              itemExtent: 60,
              itemCount: 60,
              reverse: reverse,
              itemBuilder: (_, i) => Text('Row $i')));
      await t.pumpAndSettle();
      final origin = t.getTopLeft(grip).dy;
      final edge = reverse ? scroll.position.maxScrollExtent : 0.0;
      final direction = reverse ? -1.0 : 1.0;
      scroll.jumpTo(edge + direction * 80);
      await t.pump();
      final gesture = await t.startGesture(const Offset(170, 555));
      await gesture.moveBy(const Offset(0, 24));
      await gesture.moveBy(const Offset(0, 32));
      await t.pump();
      expect(t.getTopLeft(grip).dy, origin);
      expect(scroll.offset, closeTo(edge + direction * 24, .1));
      await gesture.moveBy(const Offset(0, 96));
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(origin + 72, .1));
      expect(scroll.offset, closeTo(edge, .1));
      await gesture.moveBy(const Offset(0, -37));
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(origin + 35, .1));
      expect(scroll.offset, closeTo(edge, .1));
      await gesture.moveBy(const Offset(0, -50));
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(origin, .1));
      expect(scroll.offset, closeTo(edge + direction * 15, .1));
      await gesture.cancel();
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, closeTo(origin, .1));
      expect(sheet, findsOneWidget);
    });
  }
}
