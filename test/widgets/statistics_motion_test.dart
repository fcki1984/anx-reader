import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/common/async_skeleton_wrapper.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_base.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:heroine/heroine.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:skeletonizer/skeletonizer.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_detail_view.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/tiles/books_total_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Tile extends BooksTotalTile {
  @override
  Widget buildTile(BuildContext context, WidgetRef ref) =>
      const ColoredBox(color: Colors.blue, child: SizedBox.expand());

  @override
  Size flipSize(BuildContext context) => const Size(300, 220);

  @override
  Widget buildFlipSide(BuildContext context, WidgetRef ref) => const SizedBox(
      width: 300,
      height: 220,
      child: ColoredBox(key: ValueKey('tile'), color: Colors.red));
}

void main() {
  final tile = find.byKey(const ValueKey('tile'));
  late ValueNotifier<bool> reduced;
  Future<Offset> open(WidgetTester t) async {
    reduced = ValueNotifier(false);
    addTearDown(reduced.dispose);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            home: const Scaffold(),
            builder: (context, child) => ValueListenableBuilder<bool>(
                valueListenable: reduced,
                builder: (context, value, _) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(disableAnimations: value),
                    child: child!)))));
    Navigator.of(t.element(find.byType(Scaffold))).push(PageRouteBuilder(
        opaque: false,
        pageBuilder: (_, __, ___) =>
            DashboardTileDetailView(tile: _Tile(), heroTag: 'stat')));
    await t.pumpAndSettle();
    return t.getCenter(tile);
  }

  testWidgets('dashboard route and loading feedback follow live motion changes',
      (t) async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final card = _Tile();
    reduced = ValueNotifier(true);
    addTearDown(reduced.dispose);
    await t.pumpWidget(ProviderScope(
        child: MaterialApp(
            builder: (context, child) => ValueListenableBuilder<bool>(
                valueListenable: reduced,
                builder: (context, value, _) => MediaQuery(
                    data: MediaQuery.of(context)
                        .copyWith(disableAnimations: value),
                    child: child!)),
            home: Scaffold(
                body: Column(children: [
              AsyncSkeletonWrapper<int>(
                asyncValue: const AsyncLoading(),
                builder: (_, __) => const Text('placeholder'),
              ),
              const RefreshProgress(),
              SizedBox(
                  width: 120,
                  height: 100,
                  child: DashboardTileShell(
                    tile: card,
                    tileType: StatisticsDashboardTileType.booksTotal,
                    buildContent: card.buildContent,
                  )),
            ])))));
    await t.pumpAndSettle();
    for (final value in [true, false]) {
      reduced.value = value;
      await t.pump();
      expect(find.byType(Heroine), value ? findsNothing : findsOneWidget);
      expect(find.byIcon(Icons.hourglass_top),
          value ? findsOneWidget : findsNothing);
      final skeleton = t.widget<Skeletonizer>(find.bySubtype<Skeletonizer>());
      expect(skeleton.effect?.duration == Duration.zero, value);
      await t.tap(find.byType(DashboardTileShell));
      await t.pump();
      final route = ModalRoute.of(
          t.element(find.byKey(const ValueKey('tile'), skipOffstage: false)))!;
      expect(route.animation!.isCompleted, value);
      if (!value) {
        await t.pump(const Duration(milliseconds: 350));
        reduced.value = true;
        await t.pump();
      }
      await t.tapAt(const Offset(10, 450));
      await t.pump();
      await t.pump();
      expect(tile, findsNothing);
    }
  });

  for (final inward in [true, false]) {
    testWidgets('statistics fast ${inward ? 'inward' : 'outward'} release',
        (t) async {
      final origin = await open(t);
      final g = await t.startGesture(origin);
      var time = Duration.zero;
      for (final dy in inward
          ? [30, 30, 30, 30, 25, 25, 25, -20, -20, -20, -20, -20, -20, -20]
          : [30, 14, 14, 14, 14]) {
        time += const Duration(milliseconds: 10);
        await g.moveBy(Offset(0, dy.toDouble()), timeStamp: time);
        await t.pump(const Duration(milliseconds: 10));
      }
      expect((t.getCenter(tile) - origin).dy, inExclusiveRange(0, 100));
      await g.up(timeStamp: time + const Duration(milliseconds: 5));
      await t.pumpAndSettle();
      if (inward) {
        expect(t.getCenter(tile), origin);
      } else {
        expect(tile, findsNothing);
      }
    });
  }

  for (final step in [8, 16, 43]) {
    testWidgets('statistics regrab and cancel at ${step}ms', (t) async {
      final origin = await open(t);
      final first = await t.startGesture(origin);
      await first.moveBy(const Offset(0, 40));
      await first.moveBy(const Offset(0, 30));
      await t.pump();
      await first.up();
      await t.pump();
      await t.pump(Duration(milliseconds: step));
      final visible = t.getCenter(tile);
      expect(visible.dy, inExclusiveRange(origin.dy, origin.dy + 70));
      final second = await t.startGesture(visible);
      await t.pump(Duration(milliseconds: step));
      expect(t.getCenter(tile), visible);
      await second.moveBy(const Offset(5, 0));
      await t.pump();
      expect(t.getCenter(tile), visible + const Offset(5, 0));
      await second.cancel();
      await t.pumpAndSettle();
      expect(t.getCenter(tile), origin);
    });
  }

  testWidgets(
      'system cancel restores a card even beyond the dismissal threshold',
      (t) async {
    final origin = await open(t);
    final g = await t.startGesture(origin);
    await g.moveBy(const Offset(0, 140));
    await t.pump();
    expect(t.getCenter(tile).dy - origin.dy, greaterThan(100));
    await g.cancel();
    await t.pumpAndSettle();
    expect(t.getCenter(tile), origin);
  });

  testWidgets('reduced motion stops a running return, retains direct dragging',
      (t) async {
    final origin = await open(t);
    for (final value in [false, true, false]) {
      reduced.value = value;
      await t.pump();
      final g = await t.startGesture(origin);
      await g.moveBy(const Offset(0, 40));
      await g.moveBy(const Offset(0, 30));
      await t.pump();
      expect(t.getCenter(tile).dy, origin.dy + 70);
      await g.up();
      await t.pump();
      await t.pump(const Duration(milliseconds: 16));
      if (!value) {
        expect(t.getCenter(tile).dy, greaterThan(origin.dy));
        reduced.value = true;
        await t.pump();
      }
      expect(t.getCenter(tile), origin);
      expect(find.byType(BackdropFilter), findsNothing);
    }
  });
}
