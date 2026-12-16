import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/widgets/reading_page/progress_notice.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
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
