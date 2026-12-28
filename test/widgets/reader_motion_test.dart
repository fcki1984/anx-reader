import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/widgets/context_menu/context_menu.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:anx_reader/widgets/settings/settings_route.dart';
import 'package:flutter/cupertino.dart' show CupertinoPageTransition;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    await L10n.delegate.load(const Locale('en'));
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  final grip = find.byKey(const ValueKey('reader-panel-grip'));
  final body = find.byKey(const ValueKey('panel-body'));

  Future<void> mount(WidgetTester t, bool chat, {bool reduced = false}) async {
    t.view.physicalSize = const Size(720, 1560);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    ReaderKeyboard.listen();
    addTearDown(() {
      ReaderKeyboard.channel.setMethodCallHandler(null);
      ReaderKeyboard.motion.value = null;
    });
    const child = SizedBox.expand(key: ValueKey('panel-body'));
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        builder: (context, content) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
            child: content!),
        home: Align(
            alignment: Alignment.bottomCenter,
            child: ReaderPanel(
                initial: chat ? .62 : .48,
                avoidKeyboard: !chat,
                child: chat ? const Scaffold(body: child) : child))));
    await t.pumpAndSettle();
  }

  Future<void> send(WidgetTester t, MethodChannel channel, String method,
      [Object? args]) async {
    final result = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, args)),
        null);
    expect(result, isNotNull);
    final reply = channel.codec.decodeEnvelope(result!);
    if (method == 'startBackGesture') expect(reply, isTrue);
  }

  testWidgets('Header drag covers the title and a fling docks without dismissing',
      (t) async {
    await mount(t, false);
    final top = t.getTopLeft(grip).dy;
    final header = find.byKey(const ValueKey('reader-panel-header'));
    expect(t.getSize(header).height, greaterThanOrEqualTo(48));
    await t.flingFrom(Offset(180, top + 55), const Offset(0, -85), 2000);
    await t.pump();
    final released = t.getTopLeft(grip).dy;
    expect(released, lessThan(top));
    for (final ms in [8, 16, 33, 8]) {
      final before = t.getTopLeft(grip).dy;
      await t.pump(Duration(milliseconds: ms));
      expect(t.getTopLeft(grip).dy, lessThan(before));
    }
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 0);
    await t.fling(grip, const Offset(0, 85), 2000);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, closeTo(top, .01));
  });

  testWidgets('Header does not block actions, selection, editing or horizontal dragging',
      (t) async {
    var taps = 0;
    var value = 0.0;
    final draft = TextEditingController(text: 'Unfinished words ' * 14);
    addTearDown(draft.dispose);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Material(
        child: Align(
          alignment: Alignment.bottomCenter,
          child: ReaderPanel(
            startExpanded: true,
            child: Column(children: [
              Row(children: [
                TextButton(onPressed: () => taps++, child: const Text('Action')),
                Expanded(child: Slider(value: value, onChanged: (v) => value = v)),
              ]),
              TextField(controller: draft, maxLines: 3),
              const SelectableText('Select words'),
            ]),
          ),
        ),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(find.text('Action'));
    await t.drag(find.byType(Slider), const Offset(140, 0));
    await t.pumpAndSettle();
    expect(taps, 1);
    expect(value, greaterThan(0));
    await t.drag(find.byType(TextField), const Offset(0, 130));
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 0);
    await t.longPress(find.text('Select words'));
    await t.pump();
    expect(t.getTopLeft(grip).dy, 0);
    expect(t.widgetList<EditableText>(find.byType(EditableText)).last.controller.selection.isCollapsed, isFalse);
    await t.fling(grip, const Offset(0, 105), 2000);
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, closeTo(260, .01));
    expect(draft.text, 'Unfinished words ' * 14);
  });

  testWidgets('Switching reduced motion settles an in-flight panel and still allows touch',
      (t) async {
    final reduced = ValueNotifier(false);
    addTearDown(reduced.dispose);
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      builder: (context, content) => ValueListenableBuilder<bool>(
        valueListenable: reduced,
        builder: (_, value, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: value),
          child: child!,
        ),
        child: content,
      ),
      home: const Align(
        alignment: Alignment.bottomCenter,
        child: ReaderPanel(child: SizedBox.expand()),
      ),
    ));
    await t.pumpAndSettle();
    await t.tap(grip);
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    expect(t.getTopLeft(grip).dy, inExclusiveRange(0, 260));
    reduced.value = true;
    await t.pump();
    expect(t.getTopLeft(grip).dy, 0);
    final finger = await t.startGesture(t.getCenter(grip));
    await finger.moveBy(const Offset(0, 22));
    await finger.moveBy(const Offset(0, 150));
    await t.pump();
    expect(t.getTopLeft(grip).dy, closeTo(150, .01));
    await finger.up();
    await t.pump();
    expect(t.getTopLeft(grip).dy, closeTo(260, .01));
    reduced.value = false;
    await t.pump();
    await t.tap(grip);
    await t.pump();
    await t.pump(const Duration(milliseconds: 8));
    expect(t.getTopLeft(grip).dy, inExclusiveRange(0, 260));
    await t.pumpAndSettle();
    expect(t.getTopLeft(grip).dy, 0);
  });

  for (final reverse in [false, true]) {
    testWidgets('A settings list hands only excess drag to its tool, reverse=$reverse',
        (t) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Align(
          alignment: Alignment.bottomCenter,
          child: ReaderPanel(
            startExpanded: true,
            isTool: true,
            child: ListView.builder(
              controller: controller,
              reverse: reverse,
              itemCount: 40,
              itemExtent: 60,
              itemBuilder: (_, i) => Text('Line $i'),
            ),
          ),
        ),
      ));
      await t.pumpAndSettle();
      final max = controller.position.maxScrollExtent;
      controller.jumpTo(reverse ? max - 104 : 104);
      await t.pump();
      final finger = await t.startGesture(const Offset(240, 150));
      await finger.moveBy(const Offset(0, 24));
      await finger.moveBy(const Offset(0, 40));
      await t.pump();
      expect(t.getTopLeft(grip).dy, 0);
      expect(controller.offset, closeTo(reverse ? max - 40 : 40, .1));
      await finger.moveBy(const Offset(0, 70));
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(30, .1));
      await finger.moveBy(const Offset(0, 155));
      await t.pump();
      expect(t.getTopLeft(grip).dy, closeTo(185, .1));
      await finger.up();
      await t.pumpAndSettle();
      final top = t.getTopLeft(grip).dy;
      expect(top, closeTo(260, .1));
      controller.jumpTo(reverse ? 0 : controller.position.maxScrollExtent);
      await t.pump();
      await t.fling(find.byType(ListView), const Offset(0, -100), 2000);
      await t.pumpAndSettle();
      expect(t.getTopLeft(grip).dy, 0);
    });
  }

  for (final chat in [true, false]) {
    testWidgets('Drag takes over during expansion and collapse, chat=$chat',
        (t) async {
      await mount(t, chat);
      for (final direction in [1.0, -1.0]) {
        await t.tap(grip);
        await t.pump();
        await t.pump(const Duration(milliseconds: 45));
        final before = t.getTopLeft(body).dy;
        final finger = await t.startGesture(t.getCenter(grip));
        await finger.moveBy(Offset(0, 25 * direction));
        await t.pump();
        expect(t.getTopLeft(body).dy, closeTo(before, .01));
        for (final delta in [12.0, -25.0, 16.0]) {
          final y = t.getTopLeft(body).dy;
          await finger.moveBy(Offset(0, delta * direction));
          await t.pump(const Duration(milliseconds: 16));
          expect(t.getTopLeft(body).dy, closeTo(y + delta * direction, .01));
        }
        final released = t.getTopLeft(body).dy;
        await finger.up();
        await t.pump();
        expect(t.getTopLeft(body).dy, closeTo(released, .01));
        await t.pumpAndSettle();
        final folded = 780 * (chat ? .38 : .52) + 28;
        final stop = released < (28 + folded) / 2 ? 28.0 : folded;
        expect(t.getTopLeft(body).dy, closeTo(stop, .01));
      }
    });

    testWidgets(
        'Android IME controls both edges, including reversal, chat=$chat',
        (t) async {
      await mount(t, chat);
      final initial = t.getRect(body);
      Future<void> inset(double value) async {
        t.view.viewInsets = FakeViewPadding(bottom: 2 * value);
        await t.pump(const Duration(milliseconds: 15));
        expect(t.getBottomLeft(body).dy, closeTo(780 - value, .01));
      }

      await send(t, ReaderKeyboard.channel, 'start', 600);
      for (final value in [10.0, 110.0, 180.0, 110.0, 10.0, 0.0]) {
        await inset(value);
        expect(t.getTopLeft(body).dy,
            closeTo(initial.top + (28 - initial.top) * value / 300, .01));
      }
      await send(t, ReaderKeyboard.channel, 'end', false);
      await t.pumpAndSettle();
      expect(t.getRect(body), initial);

      // AOSP android-17.0.0_r1 InsetsController, synchronous IME path.
      await send(t, ReaderKeyboard.channel, 'start', 600);
      double previous = initial.height;
      for (int i = 0; i <= 19; i++) {
        final value =
            (300 * const Cubic(.2, 0, 0, 1).transform(i / 19)).roundToDouble();
        await inset(value);
        final height = t.getSize(body).height;
        expect(
            height,
            closeTo(
                initial.height + (452 - initial.height) * value / 300, .01));
        expect(
            height,
            chat
                ? lessThanOrEqualTo(previous)
                : greaterThanOrEqualTo(previous));
        previous = height;
      }
      await send(t, ReaderKeyboard.channel, 'end', true);
      await send(t, ReaderKeyboard.channel, 'start', 600);
      // Once the first expansion completes, hiding and reversing the
      // keyboard move only the bottom edge of the usable content.
      for (final value in [270.0, 300.0, 90.0, 0.0]) {
        await inset(value);
        expect(t.getTopLeft(body).dy, 28);
      }
      await send(t, ReaderKeyboard.channel, 'end', false);
      await t.pumpAndSettle();
      expect(t.getRect(body), Rect.fromLTRB(initial.left, 28, initial.right, 780));
    });
  }

  testWidgets('A new drag wins even if Android reports the IME end later',
      (t) async {
    await mount(t, true);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pump();
    final finger = await t.startGesture(t.getCenter(grip));
    await finger.moveBy(const Offset(0, 25));
    await finger.moveBy(const Offset(0, 70));
    await t.pump();
    final y = t.getTopLeft(body).dy;
    await send(t, ReaderKeyboard.channel, 'end', false);
    t.view.viewInsets = const FakeViewPadding();
    await t.pumpAndSettle();
    expect(t.getTopLeft(body).dy, y);
    await finger.up();
    await t.pumpAndSettle();
    expect(t.getTopLeft(body).dy, closeTo(324.4, .01));
  });

  testWidgets('Reduced motion and quick repeated taps', (t) async {
    await mount(t, true, reduced: true);
    final original = t.getTopLeft(body);
    await t.tap(grip);
    await t.pump();
    expect(t.getTopLeft(body).dy, 28);
    await t.tap(grip);
    await t.pump();
    expect(t.getTopLeft(body), original);
  });

  testWidgets(
      'Rapid taps reverse the current motion without restarting the panel',
      (t) async {
    await mount(t, true);
    final initial = t.getTopLeft(body).dy;
    for (final delay in [46, 37, 73, 52]) {
      final before = t.getTopLeft(body).dy;
      await t.tap(grip);
      await t.pump();
      expect(t.getTopLeft(body).dy, closeTo(before, .01));
      await t.pump(Duration(milliseconds: delay));
      expect(t.getTopLeft(body).dy, inInclusiveRange(28, initial));
    }
    await t.pumpAndSettle();
    expect(t.getTopLeft(body).dy, closeTo(initial, .01));
  });

  Future<void> gesture(WidgetTester t, String name, [double? progress]) async {
    await send(
        t,
        SystemChannels.backGesture,
        name,
        progress == null
            ? null
            : {
                'touchOffset': [1 + 250 * progress, 200.0],
                'progress': progress,
                'swipeEdge': 0
              });
    await t.pump();
  }

  Future<void> keyboard(WidgetTester t, double inset) async {
    t.view.viewInsets = FakeViewPadding(bottom: 2 * inset);
    await t.pump(const Duration(milliseconds: 16));
  }

  for (final chat in [true, false]) {
    testWidgets('reopen from a partial hide, chat=$chat', (t) async {
      await mount(t, chat);
      await send(t, ReaderKeyboard.channel, 'start', 600);
      await keyboard(t, 300);
      await t.tap(grip);
      await t.pump();
      await t.pump(const Duration(milliseconds: 85));
      await keyboard(t, 120);
      final previous = t.getTopLeft(body).dy;
      await keyboard(t, 210);
      final mid = t.getTopLeft(body).dy;
      await keyboard(t, 300);
      await t.pumpAndSettle();
      expect(t.getTopLeft(body).dy, 28);
      expect(mid, closeTo((previous + 28) / 2, .1));
    });
  }
  testWidgets('inset is reported before host height', (t) async {
    await mount(t, true);
    await keyboard(t, 20);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await t.pump();
    final y = t.getTopLeft(body).dy;
    await keyboard(t, 160);
    expect(t.getTopLeft(body).dy, closeTo((y + 28) / 2, .1));
  });
  testWidgets('end notification two frames before cancelled inset reaches zero',
      (t) async {
    await mount(t, true);
    final origin = t.getRect(body);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await keyboard(t, 160);
    await keyboard(t, 40);
    await send(t, ReaderKeyboard.channel, 'end', false);
    await t.pump();
    await t.pump(const Duration(milliseconds: 16));
    await keyboard(t, 0);
    await t.pumpAndSettle();
    expect(t.getRect(body), origin);
  });
  testWidgets('simultaneous rotation and first IME frame uses new minimum',
      (t) async {
    await mount(t, false);
    await send(t, ReaderKeyboard.channel, 'start', 500);
    t.view.physicalSize = const Size(720, 1200);
    await keyboard(t, 125);
    expect(t.getTopLeft(body).dy, closeTo(158, .01));
  });

  for (final externallyClosed in [true, false]) {
    testWidgets(
        'Sheet follows the finger and ends with the route, external pop=$externallyClosed',
        (t) async {
      await mount(t, false);
      final context = t.element(body);
      final nav = Navigator.of(context);
      const child = SizedBox.expand(key: ValueKey('sheet-inner'));
      final inner = find.byKey(const ValueKey('sheet-inner'));
      showModalBottomSheet<void>(
          context: context,
          enableDrag: false,
          isScrollControlled: true,
          builder: (_) => const ReaderPanel(child: child));
      await t.pumpAndSettle();
      final y = t.getTopLeft(inner).dy;
      await gesture(t, 'startBackGesture', 0);
      await gesture(t, 'updateBackGestureProgress', .5);
      final progress = (t.getTopLeft(inner).dy - y) / (780 - y + 28);
      final started = nav.userGestureInProgress;
      for (final amount in [.8, .28, .5]) {
        await gesture(t, 'updateBackGestureProgress', amount);
        expect((t.getTopLeft(inner).dy - y) / (780 - y + 28),
            closeTo(amount, .003));
      }
      if (externallyClosed) {
        nav.pop();
      } else {
        await gesture(t, 'commitBackGesture');
      }
      await t.pump(const Duration(milliseconds: 12));
      final leaving = nav.userGestureInProgress;
      await t.pumpAndSettle();
      expect(started, isTrue);
      expect(progress, closeTo(.5, .003));
      expect(leaving, isTrue);
      expect(nav.userGestureInProgress, isFalse);
      expect(inner, findsNothing);
    });
  }
  testWidgets('A dialog interrupting Back leaves the sheet fully open',
      (t) async {
    await mount(t, false);
    final context = t.element(body);
    final nav = Navigator.of(context);
    const key = ValueKey('covered-body');
    final inner = find.byKey(key);
    showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        enableDrag: false,
        builder: (_) => const ReaderPanel(child: SizedBox.expand(key: key)));
    await t.pumpAndSettle();
    final before = t.getRect(inner);
    for (final end in ['cancelBackGesture', 'commitBackGesture']) {
      await gesture(t, 'startBackGesture', 0);
      await gesture(t, 'updateBackGestureProgress', .5);
      expect(t.getTopLeft(inner).dy, greaterThan(before.top));
      showDialog<void>(
          context: context,
          builder: (_) => const AlertDialog(title: Text('Confirm')));
      await t.pump();
      await gesture(t, end);
      await t.pumpAndSettle();
      expect(find.text('Confirm'), findsOneWidget);
      nav.pop();
      await t.pumpAndSettle();
      expect(t.getRect(inner), before);
      expect(nav.userGestureInProgress, isFalse);
    }
  });

  testWidgets(
      'Reader sheet back can reverse, keep a draft, then close only the sheet',
      (t) async {
    await mount(t, false);
    final context = t.element(body);
    final nav = Navigator.of(context);
    final origin = t.getRect(body);
    final draft = TextEditingController(text: 'Unfinished');
    addTearDown(draft.dispose);
    var exits = 0;
    showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            enableDrag: false,
            builder: (_) => ReaderPanel(child: TextField(controller: draft)))
        .then((_) => exits++);
    await t.pumpAndSettle();
    final field = find.byType(TextField);
    final originalTop = t.getTopLeft(field).dy;
    final state = t.state(field);
    for (final commit in [false, true]) {
      await gesture(t, 'startBackGesture', 0);
      await gesture(t, 'updateBackGestureProgress', .72);
      final low = t.getTopLeft(field).dy;
      expect(low, greaterThan(originalTop));
      await gesture(t, 'updateBackGestureProgress', .28);
      expect(t.getTopLeft(field).dy, lessThan(low));
      expect(t.getTopLeft(field).dy, greaterThan(originalTop));
      expect(exits, 0);
      await gesture(t, 'updateBackGestureProgress', .72);
      await gesture(t, commit ? 'commitBackGesture' : 'cancelBackGesture');
      if (commit) expect(t.getTopLeft(field).dy, greaterThanOrEqualTo(low));
      await t.pumpAndSettle();
      expect(nav.userGestureInProgress, isFalse);
      if (!commit) {
        expect(exits, 0);
        expect(t.getTopLeft(field).dy, originalTop);
        expect(t.state(field), same(state));
        expect(draft.text, 'Unfinished');
      }
    }
    expect(exits, 1);
    expect(t.getRect(body), origin);
    expect(nav.canPop(), isFalse);
    expect(t.takeException(), isNull);
  });

  testWidgets('A short sheet expands from its actual minimum height',
      (t) async {
    await mount(t, false);
    t.view.physicalSize = const Size(720, 1200);
    await t.pump();
    final top = t.getTopLeft(body).dy;
    expect(top, 288);
    await send(t, ReaderKeyboard.channel, 'start', 500);
    t.view.viewInsets = const FakeViewPadding(bottom: 250);
    await t.pump();
    expect(t.getTopLeft(body).dy, closeTo((top + 28) / 2, .01));
    t.view.viewInsets = const FakeViewPadding();
    await t.pumpAndSettle();
    expect(t.getTopLeft(body).dy, top);
  });

  testWidgets('Another dialog typing does not expand the panel underneath',
      (t) async {
    await mount(t, false);
    final origin = t.getRect(body);
    final context = t.element(body);
    final nav = Navigator.of(context);
    showDialog<void>(
        context: context,
        builder: (_) => const AlertDialog(content: TextField()));
    await t.pumpAndSettle();
    await send(t, ReaderKeyboard.channel, 'start', 600);
    t.view.viewInsets = const FakeViewPadding(bottom: 600);
    await t.pumpAndSettle();
    t.view.viewInsets = const FakeViewPadding();
    await send(t, ReaderKeyboard.channel, 'end', false);
    nav.pop();
    await t.pumpAndSettle();
    expect(t.getRect(body), origin);
  });

  testWidgets(
      'A late host end settles a mismatched inset and pins the panel on hide',
      (t) async {
    await mount(t, true);
    final initial = t.getRect(body);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await keyboard(t, 299);
    await send(t, ReaderKeyboard.channel, 'end', true);
    await t.pump();
    expect(t.getTopLeft(body).dy, 28);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await keyboard(t, 85);
    expect(t.getTopLeft(body).dy, 28);
    expect(t.getBottomLeft(body).dy, 695);
    await send(t, ReaderKeyboard.channel, 'end', false);
    await t.pump();
    expect(t.getTopLeft(body).dy, 28);
    await keyboard(t, 0);
    expect(t.getRect(body), Rect.fromLTRB(initial.left, 28, initial.right, 780));
    await send(t, ReaderKeyboard.channel, 'reset');
    expect(ReaderKeyboard.motion.value, isNull);
  });

  testWidgets(
      'A manual drag, partial hide and IME reversal resume at the displayed height',
      (t) async {
    await mount(t, false);
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await keyboard(t, 300);
    await send(t, ReaderKeyboard.channel, 'end', true);
    await t.drag(grip, const Offset(0, 320));
    await t.pump();
    final y = t.getTopLeft(body).dy;
    expect(y, greaterThan(250));
    await send(t, ReaderKeyboard.channel, 'start', 600);
    await keyboard(t, 120);
    final settling = t.getTopLeft(body).dy;
    expect(settling, inInclusiveRange(y, 433.6));
    await keyboard(t, 210);
    expect(t.getTopLeft(body).dy, closeTo((settling + 28) / 2, .01));
    await keyboard(t, 300);
    expect(t.getTopLeft(body).dy, 28);
  });

  Future<void> blockedBack(WidgetTester t, {bool cancel = false}) async {
    final channel = SystemChannels.backGesture;
    final result = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(const MethodCall('startBackGesture', {
          'touchOffset': [1.0, 200.0],
          'progress': 0.0,
          'swipeEdge': 0
        })),
        null);
    expect(channel.codec.decodeEnvelope(result!), isFalse);
    await gesture(t, cancel ? 'cancelBackGesture' : 'commitBackGesture');
    await t.pumpAndSettle();
  }

  testWidgets(
      'A source jump or external pop consumes the late commit only once',
      (t) async {
    await mount(t, false);
    final nav = Navigator.of(t.element(body));
    nav.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Previous'))));
    await t.pumpAndSettle();
    for (final jump in [false, true]) {
      final route = ReaderRoute<ReaderDestination>(
          builder: (_) => const Scaffold(body: Text('Book')),
          cover: const FlutterLogo());
      final result = nav.push(route);
      await t.pumpAndSettle();
      showModalBottomSheet<void>(
          context: t.element(find.text('Book')),
          isScrollControlled: true,
          enableDrag: false,
          builder: (_) => const ReaderPanel(child: Text('Sheet')));
      await t.pumpAndSettle();
      await gesture(t, 'startBackGesture', 0);
      await gesture(t, 'updateBackGestureProgress', .65);
      if (jump) {
        route.resumeCitation(
            Book.mock(),
            const BookPassage(
                text: 'Quote', chapter: 'One', locator: 'page-1'));
      } else {
        nav.pop();
      }
      await t.pumpAndSettle();
      expect(nav.userGestureInProgress, isFalse);
      await gesture(t, 'commitBackGesture');
      await t.pumpAndSettle();
      expect(find.text('Sheet'), findsNothing);
      expect(find.text(jump ? 'Previous' : 'Book'), findsOneWidget);
      if (!jump) nav.pop();
      await t.pumpAndSettle();
      expect((await result) != null, jump);
    }
    expect(nav.userGestureInProgress, isFalse);
  });

  testWidgets('Drawers and selection controls receive back before the route',
      (t) async {
    await mount(t, true);
    final nav = Navigator.of(t.element(body));
    final key = GlobalKey<ScaffoldState>();
    final show = ValueNotifier(true);
    addTearDown(show.dispose);
    final route = ReaderRoute<void>(
        cover: const FlutterLogo(),
        builder: (_) => Scaffold(
            key: key,
            drawer: const Drawer(child: Text('Chapters')),
            body: ValueListenableBuilder<bool>(
                valueListenable: show,
                builder: (ctx, selected, _) => Stack(children: [
                      const SizedBox.expand(),
                      if (selected)
                        Positioned.fill(
                            child: SelectionPopup(
                                viewport: Offset.zero & MediaQuery.sizeOf(ctx),
                                bounds: const Rect.fromLTRB(.18, .37, .93, .49),
                                quote: const AiReadingQuoteContext(
                                    selectedText: 'A phrase',
                                    cfi: 'manual',
                                    bookId: 1),
                                onClose: () => show.value = false))
                    ]))));
    nav.push(route);
    await t.pumpAndSettle();
    await t.tap(find.byKey(const ValueKey('selection-more')));
    await t.pumpAndSettle();
    await blockedBack(t);
    expect(show.value, isTrue);
    await blockedBack(t);
    expect(show.value, isFalse);
    key.currentState!.openDrawer();
    await t.pumpAndSettle();
    expect(key.currentState!.isDrawerOpen, isTrue);
    await blockedBack(t);
    expect(key.currentState!.isDrawerOpen, isFalse);
    expect(route.isCurrent, isTrue);
    final chatKey = GlobalKey<ScaffoldState>();
    showModalBottomSheet<void>(
        context: key.currentContext!,
        isScrollControlled: true,
        enableDrag: false,
        builder: (_) => ReaderPanel(
            avoidKeyboard: false,
            child: Scaffold(
                key: chatKey,
                drawer: const Drawer(child: Text('Conversations')),
                body: const Text('Draft'))));
    await t.pumpAndSettle();
    chatKey.currentState!.openDrawer();
    await t.pumpAndSettle();
    await blockedBack(t);
    expect(chatKey.currentState!.isDrawerOpen, isFalse);
    expect(find.text('Draft'), findsOneWidget);
    await gesture(t, 'startBackGesture', 0);
    await gesture(t, 'updateBackGestureProgress', .42);
    await gesture(t, 'commitBackGesture');
    await t.pumpAndSettle();
    expect(route.isCurrent, isTrue);
    expect(nav.userGestureInProgress, isFalse);
  });

  testWidgets(
      'Cancel during cover flight and paper wait preserves a single reader',
      (t) async {
    await mount(t, false);
    final nav = Navigator.of(t.element(body));
    final key = GlobalKey();
    final route = ReaderRoute<void>(
        cover: const FlutterLogo(),
        paper: Colors.white,
        builder: (_) => Scaffold(key: key, body: const Text('Chapter')));
    nav.push(route);
    await t.pump();
    await t.pump(const Duration(milliseconds: 55));
    expect(key.currentState, isNull);
    await blockedBack(t, cancel: true);
    final state = key.currentState;
    expect(state, isNotNull);
    final paper = find.byKey(const ValueKey('reader-opening-paper'));
    expect(paper, findsOneWidget);
    await gesture(t, 'startBackGesture', 0);
    await gesture(t, 'updateBackGestureProgress', .52);
    await gesture(t, 'cancelBackGesture');
    await t.pumpAndSettle();
    expect(key.currentState, same(state));
    expect(paper, findsOneWidget);
    route.revealReader();
    await t.pumpAndSettle();
    expect(paper, findsNothing);
    expect(key.currentState, same(state));
    expect(nav.userGestureInProgress, isFalse);
  });

  testWidgets('Windows keeps the existing slide for reader and details',
      (t) async {
    await mount(t, false);
    final nav = Navigator.of(t.element(body));
    for (final route in [
      ReaderRoute<void>(
          builder: (_) => const Text('Reader'), cover: const FlutterLogo()),
      readerDetailsRoute((_) => const Text('Details')),
    ]) {
      nav.push(route);
      await t.pump();
      await t.pump(const Duration(milliseconds: 72));
      expect(find.byType(CupertinoPageTransition), findsWidgets);
      nav.pop();
      await t.pumpAndSettle();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  for (final screen in ['reader', 'no cover', 'image', 'settings']) {
    testWidgets(
        'Android back can reverse, cancel, then commit once, $screen',
        (t) async {
      final key = GlobalKey();
      await t.pumpWidget(MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: const Scaffold(body: Text('Shelf'))));
      final nav = Navigator.of(t.element(find.text('Shelf')));
      final child = Scaffold(key: key, body: const Text('Content'));
      final route = switch (screen) {
        'reader' => ReaderRoute<void>(
            cover: const FlutterLogo(), builder: (_) => child),
        'no cover' => ReaderRoute<void>(
            paper: Colors.black, cover: null, builder: (_) => child)
          ..revealReader(),
        'image' => readerImageRoute(nav.context, (_) => child),
        _ => settingsRoute(child),
      };
      var exits = 0;
      nav.push(route).then((_) => exits++);
      await t.pumpAndSettle();
      final state = key.currentState;
      expect(state, isNotNull);
      expect(find.byType(CupertinoPageTransition), findsNothing);
      final fullWidth = t.getRect(find.byKey(key)).width;
      for (final commit in [false, true]) {
        await gesture(t, 'startBackGesture', 0);
        var previousWidth = fullWidth;
        for (final progress in [.2, .65, .25, .48]) {
          await gesture(t, 'updateBackGestureProgress', progress);
          expect(route.animation!.value, closeTo(1 - progress, .001));
          final bounds = t.getRect(find.byKey(key));
          if (route is ReaderRoute) {
            expect(bounds.width, fullWidth);
            expect(bounds.top, 0);
            expect(bounds.left, closeTo(progress * fullWidth, .01));
          } else {
            expect(bounds.width, progress == .25
                ? greaterThan(previousWidth)
                : lessThan(previousWidth));
          }
          previousWidth = bounds.width;
          expect(key.currentState, same(state));
          expect(exits, 0);
        }
        await gesture(t, commit ? 'commitBackGesture' : 'cancelBackGesture');
        await t.pumpAndSettle();
        expect(exits, commit ? 1 : 0);
        expect(nav.userGestureInProgress, isFalse);
        if (!commit) {
          expect(key.currentState, same(state));
          expect(t.getRect(find.byKey(key)).width, fullWidth);
        }
      }
      expect(find.text('Shelf'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
