import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/more_settings.dart';
import 'package:anx_reader/widgets/reading_page/progress_widget.dart';
import 'package:anx_reader/widgets/reading_page/tts_fab.dart';
import 'package:anx_reader/widgets/show_loading.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  Future<void> start(WidgetTester t, Widget home,
      {bool reduced = false}) async {
    t.view.physicalSize = const Size(400, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
          child: child!,
        ),
        home: Scaffold(body: home),
      ),
    ));
    await t.pumpAndSettle();
  }

  for (final step in [8, 16]) {
    testWidgets('settings follows the latest tap and drag at ${step}ms',
        (t) async {
      await start(t, const SizedBox());
      showMoreSettings(ReadingSettings.style);
      await t.pumpAndSettle();
      final tabs = find.byType(Tab);
      final view = find.byType(PageView);
      double page() => t.widget<PageView>(view).controller!.page!;
      int index() => t.widget<TabBar>(find.byType(TabBar)).controller!.index;
      for (final gap in [0, 40, 70, 120, 190]) {
        await t.tap(tabs.at(2));
        if (gap != 0) await t.pump();
        for (var i = 0; i < gap; i += step) {
          await t.pump(Duration(milliseconds: (gap - i).clamp(1, step)));
        }
        var previous = page();
        await t.tap(tabs.at(1));
        await t.pump();
        for (var i = 0; i < 350; i += step) {
          await t.pump(Duration(milliseconds: step * (i == step * 2 ? 5 : 1)));
          expect(page(), lessThanOrEqualTo(previous + .001),
              reason: 'gap=$gap at $i');
          previous = page();
        }
        expect(page(), closeTo(1, .001));
        expect(index(), 1);
      }
      await t.flingFrom(t.getTopLeft(view) + const Offset(285, 34),
          const Offset(-175, 0), 750);
      await t.pump(const Duration(milliseconds: 24));
      await t.tap(tabs.at(1));
      await t.pumpAndSettle();
      expect(page(), 1);
      expect(index(), 1);
    });
  }

  testWidgets(
      'seek holds target through older replies and calibrates at page start',
      (t) async {
    final replies = <Completer<void>>[];
    double progress = .15;
    late StateSetter update;
    await start(t, StatefulBuilder(builder: (_, set) {
      update = set;
      return ReaderProgressBar(
          chapter: 'A',
          progress: progress,
          onPrevious: null,
          onNext: null,
          onSeek: (v) async {
            final reply = Completer<void>();
            replies.add(reply);
            await reply.future;
          });
    }));
    final slider = find.byType(Slider);
    double value() => t.widget<Slider>(slider).value;
    Future<double> seek(double delta) async {
      final gesture = await t.startGesture(t.getCenter(slider));
      await gesture.moveBy(Offset(delta, 0));
      await t.pump();
      final target = value();
      await gesture.up();
      await t.pump(const Duration(milliseconds: 16));
      expect(value(), target);
      return target;
    }

    final first = await seek(90);
    final second = await seek(-85);
    expect(second, lessThan(first));
    update(() => progress = first - .04);
    replies.first.complete();
    await t.pump();
    expect(value(), second);
    update(() => progress = second - .03);
    replies.last.complete();
    await t.pump();
    expect(value(), progress);
    await seek(75);
    replies.last.completeError(StateError('seek failed'));
    await t.pump();
    await t.pump();
    expect(value(), progress);
    expect(t.takeException(), isNull);
  });

  testWidgets('TTS can reverse mid-expansion and respects reduced motion',
      (t) async {
    final player = TtsHandler();
    player.ttsStateNotifier.value = TtsStateEnum.playing;
    addTearDown(() => player.ttsStateNotifier.value = TtsStateEnum.stopped);
    await start(t, const Center(child: TtsFab()));
    final fab = find.byType(FloatingActionButton);
    double width() => t.getSize(find.byType(TtsFab)).width;
    final startWidth = width();
    await t.tap(fab);
    await t.pump();
    await t.pump(const Duration(milliseconds: 64));
    final expanding = width();
    await t.tap(fab);
    await t.pump();
    await t.pump(const Duration(milliseconds: 32));
    expect(expanding, greaterThan(startWidth));
    expect(width(), lessThan(expanding));
    await t.pumpAndSettle();
    expect(width(), closeTo(startWidth, .1));
    await start(t, const Center(child: TtsFab()), reduced: true);
    await t.tap(fab);
    await t.pump();
    final expanded = width();
    expect(expanded, greaterThan(startWidth));
    await t.pumpAndSettle();
    expect(width(), expanded);
  });

  testWidgets(
      'ReaderTabs survives bouncing overscroll and showLoading renders label on Material',
      (t) async {
    t.view.physicalSize = const Size(800, 800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      child: MaterialApp(
        navigatorKey: navigatorKey,
        scrollBehavior: const MaterialScrollBehavior()
            .copyWith(physics: const BouncingScrollPhysics()),
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: const Scaffold(body: SizedBox()),
      ),
    ));
    await t.pumpAndSettle();
    showMoreSettings(ReadingSettings.theme);
    await t.pumpAndSettle();
    final view = find.byType(PageView);
    final beforeHeight = t.getSize(view).height;
    // Overscroll past the first tab (page < 0) under Windows BouncingScrollPhysics.
    final g = await t.startGesture(t.getCenter(view));
    await g.moveBy(const Offset(260, 0));
    await t.pump();
    expect(t.takeException(), isNull);
    expect(t.getSize(view).height, closeTo(beforeHeight, 1));
    await g.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    // Overscroll past the last tab (page > length - 1) as well.
    await t.tap(find.byType(Tab).last);
    await t.pumpAndSettle();
    final lastHeight = t.getSize(view).height;
    final g2 = await t.startGesture(t.getCenter(view));
    await g2.moveBy(const Offset(-260, 0));
    await t.pump();
    expect(t.takeException(), isNull);
    expect(t.getSize(view).height, closeTo(lastHeight, 1));
    await g2.up();
    await t.pumpAndSettle();
    expect(t.takeException(), isNull);

    // Verify showLoading(label:) provides a Material ancestor for text styling.
    final dismiss = showLoading(label: 'Saving...');
    await t.pump();
    expect(find.text('Saving...'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('Saving...'), matching: find.byType(Material)),
      findsWidgets,
    );
    dismiss();
    await t.pumpAndSettle();
    expect(find.text('Saving...'), findsNothing);
    expect(t.takeException(), isNull);
  });
}
