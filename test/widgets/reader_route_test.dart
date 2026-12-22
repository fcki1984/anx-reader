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

  for (final hasCover in [true, false]) {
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
