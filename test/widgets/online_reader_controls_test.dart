import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/online/online_reader_controls.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const epub = [
  'compare',
  'translate',
  'focus',
  'search',
  'ai',
  'notes',
  'tts',
  'style',
  'toc',
  'more',
];
const pdf = [
  'zoomOut',
  'fit',
  'zoomIn',
  'layout',
  'rotate',
  'filter',
  'region',
  'bookmark',
  'tts',
  'ocr',
  'display',
  'ai',
  'toc',
  'thumbs',
  'search',
  'notes',
  'more',
];
const document = ValueKey('document');
Finder control(String action) => find.byKey(ValueKey(action));

void main() {
  late List<(String, double?)> calls;
  late int taps;
  late L10n t;
  late Map<String, dynamic> state;
  late StateSetter update;

  Future<void> mount(
    WidgetTester tester, {
    bool isPdf = false,
    double width = 390,
    double height = 750,
    double scale = 1,
    bool reduceMotion = false,
    bool dark = false,
    Locale locale = const Locale('en'),
    Map<String, dynamic> extra = const {},
  }) async {
    calls = [];
    taps = 0;
    state = {
      'format': isPdf ? 'pdf' : 'epub',
      'title': 'A long synthetic title · 一本用于测试大字与工具栏的书',
      'subtitle': '第九章 · 合成副标题，请使用阅读进度条',
      'visible': true,
      'busy': false,
      'color': dark ? '#e2dac7' : '#2c281e',
      'background': dark ? '#141311' : '#fff3d4',
      'canBack': true,
      'canForward': true,
      'alert': true,
      'progress': 0.42,
      'page': 6,
      'pages': 11,
      'actions': [...(isPdf ? pdf : epub).reversed, 'unknown', 'search'],
      'active': ['focus', 'bookmark'],
      ...extra,
    };
    // A second locale uses a separate deferred translation library.
    await tester.runAsync(() => L10n.delegate.load(locale));
    await tester.binding.setSurfaceSize(Size(width, height));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      locale: locale,
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      theme: dark ? ThemeData.dark() : ThemeData.light(),
      home: StatefulBuilder(builder: (context, redraw) {
        update = redraw;
        t = L10n.of(context);
        return MediaQuery(
          data: MediaQuery.of(context).copyWith(
              textScaler: TextScaler.linear(scale),
              disableAnimations: reduceMotion),
          child: Stack(fit: StackFit.expand, children: [
            GestureDetector(
              key: document,
              behavior: HitTestBehavior.opaque,
              onTap: () => taps++,
              child: const ColoredBox(color: Colors.white),
            ),
            OnlineReaderControls(
                state: state,
                onAction: (action, value) => calls.add((action, value))),
          ]),
        );
      }),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> change(WidgetTester tester, Map<String, dynamic> patch) async {
    update(() {
      state = {...state, ...patch};
    });
    await tester.pumpAndSettle();
  }

  for (final isPdf in [false, true]) {
    for (final width in [320.0, 390.0, 960.0, 1920.0]) {
      testWidgets(
          '${isPdf ? 'PDF' : 'EPUB'} at ${width.toInt()} keeps every tool reachable and the document intact',
          (tester) async {
        const height = 680.0;
        await mount(tester,
            width: width,
            height: height,
            isPdf: isPdf,
            scale: width < 960 ? 2 : 1,
            dark: width == 390 || width == 1920,
            reduceMotion: width == 320);
        expect(tester.takeException(), isNull);
        final expected = [
          'back',
          'historyBack',
          'historyForward',
          if (!isPdf) 'alert',
          for (final action in isPdf ? pdf : epub) ...[
            action,
            if (isPdf && action == 'search') 'alert',
          ],
          'prev',
          'next',
        ];
        expect(
            tester
                .widgetList<IconButton>(find.byType(IconButton))
                .map((button) => (button.key as ValueKey).value),
            expected);
        expect(control('unknown'), findsNothing);
        expect(control('seek'), findsOneWidget);
        final viewport = tester.getRect(find.byKey(document));
        expect(viewport.size, Size(width, height));
        for (final action in expected) {
          expect(control(action).hitTestable(), findsOneWidget, reason: action);
          final box = tester.getRect(control(action));
          expect(box.width, greaterThanOrEqualTo(48), reason: action);
          expect(box.height, greaterThanOrEqualTo(48), reason: action);
          expect(viewport.contains(box.center), isTrue);
          await tester.tap(control(action));
        }
        expect(calls, expected.map((a) => (a, null)).toList());
        await tester.tapAt(viewport.center);
        await tester.pumpAndSettle();
        expect(taps, 1);
        await change(tester, {'visible': false});
        expect(find.byType(IconButton), findsNothing);
        expect(find.byType(Slider), findsNothing);
        expect(tester.getRect(find.byKey(document)), viewport);
        await tester.tapAt(const Offset(24, 25));
        await tester.tapAt(const Offset(30, height - 25));
        expect(taps, 3);
      });
    }
  }

  testWidgets(
      'a short landscape pane scrolls its controls without covering the document',
      (tester) async {
    await mount(tester, isPdf: true, width: 390, height: 275, scale: 2.5);
    expect(tester.takeException(), isNull);
    expect(control('back').hitTestable(), findsOneWidget);
    expect(control('more').hitTestable(), findsNothing);
    await tester.drag(
        find.byType(SingleChildScrollView), const Offset(0, -260));
    await tester.pumpAndSettle();
    expect(control('more').hitTestable(), findsOneWidget);
    await tester.tap(control('more'));
    await tester.tapAt(tester.getCenter(find.byKey(document)));
    expect(taps, 1);
    expect(calls, [('more', null)]);
  });

  testWidgets('busy, absent and unsupported actions cannot be invoked',
      (tester) async {
    await mount(tester, extra: {
      'actions': ['search', 'search', 'region', 'bad'],
      'canBack': false,
      'canForward': false,
      'busy': true,
    });
    expect(control('search'), findsOneWidget);
    expect(control('region'), findsNothing);
    expect(control('historyBack'), findsNothing);
    expect(control('historyForward'), findsNothing);
    for (final action in ['search', 'prev', 'next', 'back', 'alert', 'seek']) {
      await tester.tap(control(action));
    }
    expect(calls, [('back', null), ('alert', null)]);
    await change(tester, {'busy': false, 'canBack': true, 'alert': false});
    expect(control('alert'), findsNothing);
    await tester.tap(control('historyBack'));
    await tester.tap(control('historyForward'));
    await tester.tap(control('search'));
    expect(calls.skip(2), [('historyBack', null), ('search', null)]);
  });

  testWidgets(
      'EPUB mouse and touch seeks preview locally and commit once per release',
      (tester) async {
    await mount(tester, width: 960);
    expect(find.text('42% · 6/11'), findsOneWidget);
    final rect = tester.getRect(control('seek'));
    final finger =
        await tester.startGesture(Offset(rect.left + 25, rect.center.dy));
    await finger.moveTo(rect.center);
    await tester.pump();
    expect(calls, isEmpty);
    expect(find.text('42% · 6/11'), findsNothing);
    await finger.moveBy(const Offset(160, 0));
    await tester.pump();
    expect(calls, isEmpty);
    await finger.up();
    await tester.pumpAndSettle();
    expect(calls.single.$1, 'seek');
    expect(calls.single.$2, inInclusiveRange(0.65, 0.9));
    await tester.tapAt(rect.center, kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(calls, hasLength(2));
    expect(calls.last.$2, closeTo(0.5, 0.015));
    expect(taps, 0);
  });

  testWidgets(
      'cancelling a seek or hiding controls during a gesture never commits',
      (tester) async {
    await mount(tester);
    final rect = tester.getRect(control('seek'));
    final finger = await tester.startGesture(rect.center);
    await finger.moveBy(const Offset(50, 0));
    await tester.pump();
    await finger.cancel();
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    expect(find.text('42% · 6/11'), findsOneWidget);
    final next = await tester.startGesture(rect.center);
    await next.moveBy(const Offset(-37, 0));
    await tester.pump();
    await change(tester, {'visible': false});
    await next.up();
    await change(tester, {'visible': true, 'progress': 0.63});
    expect(calls, isEmpty);
    expect(find.text('63% · 6/11'), findsOneWidget);
  });

  testWidgets(
      'one-based PDF page entry validates its range and maps both ends and middle',
      (tester) async {
    await mount(tester, width: 320, isPdf: true, scale: 2, dark: true);
    expect(find.text('6 / 11'), findsOneWidget);
    expect(tester.widget<Slider>(control('seek')).value, 0.5);
    await tester.tap(control('jump'));
    await tester.pumpAndSettle();
    for (final invalid in ['', '0', '12']) {
      await tester.enterText(find.byType(TextField), invalid);
      await tester.pump();
      await tester.tap(find.byTooltip(t.comicJump));
      await tester.pump();
      expect(calls, isEmpty);
      expect(find.byType(TextField), findsOneWidget);
    }
    for (final page in [1, 6, 11]) {
      if (page != 1) {
        await tester.tap(control('jump'));
        await tester.pumpAndSettle();
      }
      await tester.enterText(find.byType(TextField), '$page');
      await tester.pump();
      if (page == 6) {
        await tester.testTextInput.receiveAction(TextInputAction.go);
      } else {
        await tester.tap(find.byTooltip(t.comicJump));
      }
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
    }
    expect(calls, [('seek', 0.0), ('seek', 0.5), ('seek', 1.0)]);
    expect(tester.takeException(), isNull);
    await change(tester, {'page': 1});
    await tester.tap(control('prev'));
    await change(tester, {'page': 11});
    await tester.tap(control('next'));
    await change(tester, {'page': 1, 'pages': 1});
    for (final action in ['prev', 'next', 'jump', 'seek']) {
      await tester.tap(control(action));
    }
    expect(calls, hasLength(3));
  });

  testWidgets(
      'keyboard paging is scoped to the controls and leaves arrows to a focused slider',
      (tester) async {
    await mount(tester, width: 960, isPdf: true, reduceMotion: true);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    expect(calls, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(calls, [
      ('next', null),
      ('prev', null),
      ('historyBack', null),
      ('historyForward', null),
      ('back', null)
    ]);
    tester.widget<Slider>(control('seek')).focusNode!.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(calls.last.$1, 'seek');
    expect(calls.last.$2, closeTo(0.6, 0.001));
    expect(calls, hasLength(6));
    await tester.tap(control('jump'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    expect(calls, hasLength(6));
  });

  testWidgets(
      'theme ink, paper, translated labels and selected tools follow live state',
      (tester) async {
    await mount(tester,
        isPdf: true,
        locale: const Locale('zh', 'CN'),
        dark: true,
        reduceMotion: true);
    expect(t.localeName, 'zh_CN');
    expect(find.byTooltip(t.onlineRemoveBookmark), findsOneWidget);
    expect(find.byTooltip(t.onlinePdfLayout), findsOneWidget);
    expect(find.byTooltip(t.onlineOcrReview), findsOneWidget);
    expect(find.byTooltip(t.onlinePdfRegion), findsOneWidget);
    final bars = find.descendant(
        of: find.byType(OnlineReaderControls), matching: find.byType(Material));
    expect(
        tester
            .widgetList<Material>(bars)
            .where((bar) => bar.color == const Color(0xff141311)),
        hasLength(2));
    expect(tester.widget<IconButton>(control('search')).color,
        const Color(0xffe2dac7));
    expect(
        tester.widget<IconButton>(control('bookmark')).style?.backgroundColor,
        isNotNull);
    expect(tester.widget<IconButton>(control('search')).style?.backgroundColor,
        isNull);
    await change(
        tester, {'active': [], 'color': '#ffffff', 'background': '#ffffff'});
    expect(find.byTooltip(t.readingPageBookmark), findsOneWidget);
    expect(tester.widget<IconButton>(control('search')).color, Colors.black);
    await change(tester, {
      'pages': null,
      'progress': double.nan,
      'background': 'bad',
      'color': 17
    });
    expect(tester.takeException(), isNull);
    expect(tester.widget<Slider>(control('seek')).value, 0);
  });

  testWidgets(
      'large type keeps the chapter and percentage legible and exposes labels',
      (tester) async {
    await mount(tester, width: 320, scale: 2.5, dark: true, reduceMotion: true);
    expect(find.text('42%\n6/11'), findsOneWidget);
    expect(find.byTooltip(t.onlineHistoryBack), findsOneWidget);
    expect(find.byTooltip(t.readerFocus), findsOneWidget);
    expect(find.byTooltip(t.onlineReaderStyle), findsOneWidget);
    expect(Theme.of(tester.element(control('focus'))).splashFactory,
        NoSplash.splashFactory);
    await change(tester, {'pages': 0, 'page': 0, 'progress': 1.2});
    expect(find.text('100%'), findsOneWidget);
    expect(tester.widget<Slider>(control('seek')).value, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'a page input is discarded on document change and cannot seek the next reader',
      (tester) async {
    await mount(tester, isPdf: true);
    await tester.tap(control('jump'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '10');
    await change(tester, {'title': 'Second', 'pages': 99, 'page': 2});
    expect(find.byType(TextField), findsNothing);
    expect(find.text('2 / 99'), findsOneWidget);
    expect(calls, isEmpty);
    await tester.tap(control('jump'));
    await tester.pumpAndSettle();
    expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text, '2');
    await tester.tapAt(tester.getCenter(find.byKey(document)));
    await tester.pumpAndSettle();
    expect(taps, 1);
    expect(find.byType(TextField), findsNothing);
    expect(calls, isEmpty);
  });
}
