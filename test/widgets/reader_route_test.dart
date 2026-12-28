import 'dart:ui' as ui;

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/widgets/reading_page/progress_notice.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUpAll(() async {
    // Load the deferred libraries before the widget tests' fake clock.
    await L10n.delegate.load(const Locale('en'));
    await L10n.delegate.load(const Locale('zh', 'CN'));
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
  });

  Future<BuildContext> shelf(WidgetTester tester,
      {bool reducedMotion = false}) async {
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      builder: (context, child) => MediaQuery(
          data:
              MediaQuery.of(context).copyWith(disableAnimations: reducedMotion),
          child: child!),
      home: const Scaffold(body: Hero(tag: 'cover', child: Text('Shelf'))),
    ));
    await tester.pumpAndSettle();
    return tester.element(find.text('Shelf'));
  }

  Future<dynamic> gesture(WidgetTester t, String method,
      {int edge = 0, double progress = 0}) async {
    const channel = SystemChannels.backGesture;
    final result = await t.binding.defaultBinaryMessenger.handlePlatformMessage(
        channel.name,
        channel.codec.encodeMethodCall(MethodCall(method, {
          'touchOffset': [edge == 0 ? 1.0 : 799.0, 200.0],
          'progress': progress,
          'swipeEdge': edge,
        })),
        null);
    await t.pump();
    return channel.codec.decodeEnvelope(result!);
  }

  testWidgets(
      'Android reveals only the side of the live source, including reversal and commit',
      (t) async {
    const frame = ValueKey('reader-edge-frame');
    const page = ValueKey('reader-edge-paper');
    const paper = Color(0xff171e21);
    const source = Color(0xffeee6d4);
    final scroll = ScrollController(initialScrollOffset: 156);
    addTearDown(scroll.dispose);
    await t.pumpWidget(RepaintBoundary(
        key: frame, child: const MaterialApp(home: Text('Shelf'))));
    final nav = Navigator.of(t.element(find.text('Shelf')));
    nav.push(MaterialPageRoute<void>(
        builder: (_) => ColoredBox(
            color: source,
            child: ListView(
                controller: scroll,
                children: const [SizedBox(height: 2000)]))));
    await t.pumpAndSettle();
    final route = ReaderRoute<void>(
        cover: null,
        paper: paper,
        builder: (_) => const ColoredBox(key: page, color: paper))
      ..revealReader();
    var exits = 0;
    nav.push(route).then((_) => exits++);
    await t.pumpAndSettle();
    final original = t.getRect(find.byKey(page));
    final node = t.renderObject<RenderRepaintBoundary>(find.byKey(frame));
    for (final (edge, commit) in [(0, false), (1, false), (0, true)]) {
      expect(await gesture(t, 'startBackGesture', edge: edge), isTrue);
      for (final progress in [.17, .73, .22, .58]) {
        await gesture(t, 'updateBackGestureProgress',
            edge: edge, progress: progress);
        final rect = t.getRect(find.byKey(page));
        expect(rect.top, 0);
        expect(rect.size, original.size);
        expect(rect.left,
            closeTo((edge == 0 ? 1 : -1) * original.width * progress, .01));
        final pixels = await t.runAsync(() async {
          final image = await node.toImage(pixelRatio: .1);
          try {
            final bytes =
                (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
            return [
              for (final y in [0, image.height ~/ 2, image.height - 1])
                for (final x in [1, image.width - 2])
                  bytes.getUint32((y * image.width + x) * 4)
            ];
          } finally {
            image.dispose();
          }
        });
        expect(pixels, [
          for (var row = 0; row < 3; row++)
            ...(edge == 0 ? [0xeee6d4ff, 0x171e21ff] : [0x171e21ff, 0xeee6d4ff])
        ]);
        expect(scroll.offset, 156);
        expect(exits, 0);
      }
      final before = t.getRect(find.byKey(page)).left.abs();
      await gesture(t, commit ? 'commitBackGesture' : 'cancelBackGesture',
          edge: edge);
      expect(t.getRect(find.byKey(page)).left.abs(), closeTo(before, .01));
      await t.pump(const Duration(milliseconds: 32));
      expect(t.getRect(find.byKey(page)).left.abs(),
          commit ? greaterThan(before) : lessThan(before));
      await t.pumpAndSettle();
      expect(nav.userGestureInProgress, isFalse);
      expect(exits, commit ? 1 : 0);
      if (!commit) expect(t.getRect(find.byKey(page)), original);
    }
    expect(find.text('Shelf'), findsNothing);
    expect(scroll.offset, 156);
  });

  testWidgets('New swipes can reverse a cancellation before the book settles',
      (t) async {
    final nav = Navigator.of(await shelf(t));
    const page = ValueKey('interrupt-cancel');
    final route = ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => const ColoredBox(key: page, color: Colors.white))
      ..revealReader();
    nav.push(route);
    await t.pumpAndSettle();
    double x() => t.getRect(find.byKey(page)).left;
    expect(await gesture(t, 'startBackGesture'), isTrue);
    await gesture(t, 'updateBackGestureProgress', progress: .62);
    for (final edge in [0, 1, 0]) {
      await gesture(t, 'cancelBackGesture');
      await t.pump(const Duration(milliseconds: 16));
      final before = x();
      expect(before.abs(), greaterThan(0));
      expect(await gesture(t, 'startBackGesture', edge: edge), isTrue);
      expect(x(), closeTo(before, .01));
      await gesture(t, 'updateBackGestureProgress', edge: edge, progress: .75);
      expect(edge == 0 ? x() : -x(), greaterThan(0));
      expect(nav.userGestureInProgress, isTrue);
    }
    await gesture(t, 'cancelBackGesture');
    await t.pumpAndSettle();
    expect(x(), 0);
    expect(nav.userGestureInProgress, isFalse);
    nav.pop();
    await t.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
  });

  testWidgets('A new dialog or external pop owns the reader before late commit',
      (t) async {
    final nav = Navigator.of(await shelf(t));
    nav.push(MaterialPageRoute<void>(builder: (_) => const Text('Results')));
    await t.pumpAndSettle();
    final route = ReaderRoute<void>(
        cover: null, paper: Colors.white, builder: (_) => const Text('Reader'))
      ..revealReader();
    nav.push(route);
    await t.pumpAndSettle();
    for (final dialog in [true, false]) {
      expect(await gesture(t, 'startBackGesture'), isTrue);
      await gesture(t, 'updateBackGestureProgress', progress: .5);
      if (dialog) {
        showDialog<void>(
            context: t.element(find.text('Reader')),
            builder: (_) => const AlertDialog(title: Text('Confirm')));
      } else {
        nav.pop();
      }
      await t.pumpAndSettle();
      await gesture(t, 'commitBackGesture');
      await t.pumpAndSettle();
      expect(nav.userGestureInProgress, isFalse);
      if (dialog) {
        expect(find.text('Confirm'), findsOneWidget);
        nav.pop();
        await t.pumpAndSettle();
        expect(route.animation!.isCompleted, isTrue);
      } else {
        expect(find.text('Results'), findsOneWidget);
      }
    }
  });

  for (final hasCover in [true, false]) {
    testWidgets('Android fades onto the original surface, cover=$hasCover',
        (tester) async {
      const frame = ValueKey('reader-frame');
      const paper = Color(0xff171e21);
      const surface = Color(0xffeee6d4);
      await tester.pumpWidget(RepaintBoundary(
        key: frame,
        child: MaterialApp(
          theme: ThemeData(platform: TargetPlatform.android),
          home: const Scaffold(
            backgroundColor: surface,
            body: Hero(tag: 'cover', child: Text('Shelf')),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final nav = Navigator.of(tester.element(find.text('Shelf')));
      final route = ReaderRoute<void>(
        cover: hasCover ? const Hero(tag: 'cover', child: FlutterLogo()) : null,
        paper: paper,
        builder: (_) => const Scaffold(
          backgroundColor: paper,
          body: Text('Chapter'),
        ),
      );
      nav.push(route);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 36));
      expect(find.text('Chapter'), findsOneWidget);
      expect(find.byType(FlutterLogo), findsNothing);
      expect(
          find.byKey(const ValueKey('reader-opening-paper')), findsOneWidget);
      route.revealReader();
      await tester.pumpAndSettle();
      nav.pop();
      await tester.pump();
      final node =
          tester.renderObject<RenderRepaintBoundary>(find.byKey(frame));
      // Check real composited colours. The default Material fallback can
      // expose its own surface even when the route controller is still moving.
      for (var i = 0; i <= 5; i++) {
        if (i != 0) await tester.pump(const Duration(milliseconds: 36));
        final rgb = await tester.runAsync(() async {
          final image = await node.toImage(pixelRatio: .1);
          try {
            final data =
                (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
            final offset = (image.width * image.height - 1) * 4;
            return List.generate(3, (n) => data.getUint8(offset + n));
          } finally {
            image.dispose();
          }
        });
        expect(rgb![0], closeTo(23 + 215 * i / 5, 2));
        expect(rgb[1], closeTo(30 + 200 * i / 5, 2));
        expect(rgb[2], closeTo(33 + 179 * i / 5, 2));
      }
      await tester.pumpAndSettle();
      expect(find.text('Shelf'), findsOneWidget);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('216 paper remains through EPUB positioning, cover=$hasCover',
        (tester) async {
      final context = await shelf(tester);
      final route = ReaderRoute<void>(
          paper: const Color(0xff152122),
          cover:
              hasCover ? const Hero(tag: 'cover', child: FlutterLogo()) : null,
          builder: (_) => const Scaffold(body: Text('Visible chapter')));
      Navigator.of(context).push(route);
      await tester.pumpAndSettle();
      final paper = find.byKey(const ValueKey('reader-opening-paper'));
      expect(tester.widget<ColoredBox>(paper).color, const Color(0xff152122));
      expect(find.text('Visible chapter'), findsOneWidget);
      route.revealReader();
      await tester.pumpAndSettle();
      expect(paper, findsNothing);
      expect(find.text('Visible chapter'), findsOneWidget);
      Navigator.of(context).pop();
      await tester.pumpAndSettle();
    });
  }
  testWidgets('reduced motion also skips a paper-backed exit and image fade',
      (tester) async {
    final context = await shelf(tester, reducedMotion: true);
    final nav = Navigator.of(context);
    final reader = ReaderRoute<void>(
      paper: Colors.black,
      cover: null,
      builder: (_) => const Text('Reader'),
    );
    nav.push(reader);
    reader.revealReader();
    await tester.pumpAndSettle();
    final image = readerImageRoute(
        tester.element(find.text('Reader')), (_) => const Text('Illustration'));
    expect(image.transitionDuration, Duration.zero);
    expect(image.reverseTransitionDuration, Duration.zero);
    nav.push(image);
    await tester.pump();
    expect(find.text('Illustration'), findsOneWidget);
    nav.pop();
    await tester.pump();
    expect(find.text('Reader'), findsOneWidget);
    nav.pop();
    await tester.pump();
    expect(find.text('Reader'), findsNothing);
    expect(find.text('Shelf'), findsOneWidget);
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('216 a failed load cannot trap the user behind the cover',
      (tester) async {
    final context = await shelf(tester);
    final route = ReaderRoute<void>(
        paper: Colors.black,
        cover: null,
        builder: (_) => const Text('Load error'));
    Navigator.of(context).push(route);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 9));
    expect(find.byKey(const ValueKey('reader-opening-paper')), findsNothing);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    route.revealReader();
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  for (final sheet in [false, true]) {
    testWidgets('cross-book reading detaches the old reader, sheet=$sheet',
        (tester) async {
      final context = await shelf(tester);
      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      final current = scope.read(currentReadingProvider.notifier);
      final a = Book.mock().copyWith(lastReadPosition: 'source-p3');
      final b = Book.mock().copyWith(id: 2, lastReadPosition: 'destination-p8');
      final key = GlobalKey();
      final nav = Navigator.of(context);
      final route = ReaderRoute<ReaderDestination>(
          cover: const Hero(tag: 'cover', child: FlutterLogo()),
          builder: (_) => Scaffold(key: key, body: const Text('A')));
      current.start(CurrentReadingState(book: a),
          resumeCitation: route.resumeCitation);
      final next = nav.push(route);
      await tester.pumpAndSettle();
      if (sheet) {
        showModalBottomSheet<void>(
            context: key.currentContext!,
            builder: (_) => const Text('Conversation'));
        await tester.pumpAndSettle();
      }
      const passage = BookPassage(
          text: 'actual quote', chapter: 'Two', locator: 'destination-p12');
      current.resumeCitation!(b, passage);
      await tester.pumpAndSettle();
      final change = await next;
      current.finish();
      expect(current.resumeCitation, isNull);
      await route.completed;
      expect(key.currentState, isNull);
      expect(find.text('Conversation'), findsNothing);
      expect(a.lastReadPosition, 'source-p3');
      expect(change!.book.id, b.id);
      expect(change.book.lastReadPosition, 'destination-p8');
      expect(change.passage, same(passage));
      nav.push(ReaderRoute<ReaderDestination>(
          cover: null,
          builder: (_) => Scaffold(key: key, body: const Text('B'))));
      await tester.pumpAndSettle();
      expect(find.text('B'), findsOneWidget);
      expect(tester.takeException(), isNull);
      nav.pop();
      await tester.pumpAndSettle();
      expect(find.text('Shelf'), findsOneWidget);
    });
  }

  testWidgets('Only the cover flies, then the reader mounts exactly once',
      (tester) async {
    final context = await shelf(tester);
    var mounts = 0;
    expect(animateBookOpening(context), isTrue);
    Navigator.of(context).push(ReaderRoute<void>(
      cover: const Hero(tag: 'cover', child: FlutterLogo()),
      builder: (context) => Scaffold(
        body: Builder(builder: (_) {
          mounts++;
          return const Text('Reader');
        }),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    expect(mounts, 0);
    expect(find.byType(FlutterLogo), findsOneWidget);
    await tester.pumpAndSettle();
    expect(mounts, 1);
    expect(find.byType(FlutterLogo), findsNothing);
    expect(find.ancestor(of: find.text('Reader'), matching: find.byType(Hero)),
        findsNothing);
    Navigator.pop(tester.element(find.text('Reader')));
    await tester.pumpAndSettle();
    expect(mounts, 1);
  });

  testWidgets('Closing during the flight never starts the reader',
      (tester) async {
    final context = await shelf(tester);
    final navigator = Navigator.of(context);
    navigator.push(ReaderRoute<void>(
      cover: const Hero(tag: 'cover', child: FlutterLogo()),
      builder: (context) => Builder(
          builder: (_) => fail('The reader mounted on an abandoned opening')),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    navigator.pop();
    await tester.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Animation preferences and system motion settings are honored',
      (tester) async {
    final context = await shelf(tester);
    Prefs().openBookAnimation = false;
    expect(animateBookOpening(context), isFalse);
    Prefs().openBookAnimation = true;
    final reduced = await shelf(tester, reducedMotion: true);
    expect(animateBookOpening(reduced), isFalse);
    final route = ReaderRoute<void>(
        cover: null, builder: (_) => const Scaffold(body: Text('Reader')));
    expect(route.transitionDuration, Duration.zero);
    expect(route.reverseTransitionDuration, Duration.zero);
    Navigator.of(reduced).push(route);
    await tester.pump();
    expect(find.text('Reader'), findsOneWidget);
    Navigator.pop(tester.element(find.text('Reader')));
    await tester.pumpAndSettle();
    Prefs().eInkMode = true;
    expect(animateBookOpening(await shelf(tester)), isFalse);
  });

  ProgressJumpNotice notice(int index) => ProgressJumpNotice(
      bookKey: 'book',
      bookTitle: 'Title',
      previousPosition: 'old-$index',
      previousPercentage: .2,
      syncedPosition: 'new-$index',
      syncedPercentage: .6,
      sourceDeviceName: 'Device-$index',
      recordedAtIso: DateTime.utc(2026, 1, index).toIso8601String());

  Future<BuildContext> reader(WidgetTester tester) async {
    final context = await shelf(tester);
    Navigator.of(context).push(ReaderRoute<void>(
        cover: null, builder: (_) => const Scaffold(body: Text('Reader'))));
    await tester.pumpAndSettle();
    return tester.element(find.text('Reader'));
  }

  for (final (locale, explanation) in const [
    (
      Locale('en'),
      'the next sync will update your other devices to that position'
    ),
    (Locale('zh'), '下次同步会用原位置更新其他设备的进度'),
    (Locale('zh', 'CN'), '下次同步会用原位置更新其他设备的进度'),
    (Locale('zh', 'TW'), '下次同步會用原位置更新其他裝置的進度'),
  ]) {
    testWidgets(
        'EPUB and PDF explain the next sync and keep the shortcut, $locale',
        (tester) async {
      tester.view.physicalSize = const Size(320, 520);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: locale,
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(1.4)),
            child: child!),
        home: const Scaffold(body: Text('Book')),
      ));
      await tester.pumpAndSettle();
      final context = tester.element(find.text('Book'));
      final l = L10n.of(context);
      const epub = 'epubcfi(/6/4[chapter]!/4/2/6:12)';
      final pdf = PdfLocator.encodePageCfi(7);
      final notices = ReaderProgressNotice();
      for (final (index, previous) in [epub, pdf].indexed) {
        final update = ProgressJumpNotice.fromJson({
          ...notice(index + 1).toJson(),
          'previousPosition': previous,
        });
        String? reverted;
        notices.show(context, update, (position) => reverted = position);
        await tester.pumpAndSettle();
        expect(find.textContaining(explanation), findsOneWidget);
        expect(find.textContaining(update.sourceDeviceName), findsOneWidget);
        expect(find.textContaining('60.0%'), findsOneWidget);
        expect(find.text(l.syncProgressRevertAction('20.0%')), findsOneWidget);
        final bar = tester.widget<SnackBar>(find.byType(SnackBar));
        expect(bar.duration, const Duration(seconds: 5));
        expect(bar.persist, isFalse);
        expect(bar.dismissDirection, DismissDirection.down);
        await tester.tap(find.byType(SnackBarAction));
        await tester.pumpAndSettle();
        expect(reverted, previous);
        if (previous == pdf) {
          expect(PdfLocator.extractPageNumber(reverted!, maxPage: 20), 7);
        }
        expect(find.byType(SnackBar), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets('Undo expires after five seconds even with an action',
      (tester) async {
    final context = await reader(tester);
    final notices = ReaderProgressNotice();
    notices.show(context, notice(1), (_) => fail('Unexpected revert'));
    await tester.pumpAndSettle();
    final bar = tester.widget<SnackBar>(find.byType(SnackBar));
    expect(bar.persist, isFalse);
    expect(bar.duration, const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 4));
    notices.show(context, notice(1), (_) => fail('Unexpected revert'));
    expect(find.textContaining('Device-1'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Keep the latest notice and undo only that position',
      (tester) async {
    final context = await reader(tester);
    String? reverted;
    final notices = ReaderProgressNotice();
    for (final index in [1, 2, 1]) {
      notices.show(context, notice(index), (position) => reverted = position);
      await tester.pumpAndSettle();
    }
    expect(find.textContaining('Device-1'), findsNothing);
    expect(find.textContaining('Device-2'), findsOneWidget);
    await tester.tap(find.byType(SnackBarAction));
    await tester.pumpAndSettle();
    expect(reverted, 'old-2');
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('Swipe dismisses the notice and leaving clears the next notice',
      (tester) async {
    final context = await reader(tester);
    final notices = ReaderProgressNotice();
    notices.show(context, notice(1), (_) {});
    await tester.pumpAndSettle();
    await tester.drag(find.byType(SnackBar), const Offset(0, 130));
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
    notices.show(context, notice(2), (_) {});
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsOneWidget);
    Navigator.pop(context);
    await tester.pumpAndSettle();
    expect(find.text('Shelf'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });
}
