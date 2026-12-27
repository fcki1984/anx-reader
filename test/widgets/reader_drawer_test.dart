import 'package:anx_reader/widgets/reading_page/reader_drawer.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Drawer lifetime owns the return gesture until a new contact',
      (t) async {
    final scaffold = GlobalKey<ScaffoldState>();
    final states = <bool>[];
    final guard = ReaderDrawerGuard(onBlockedChanged: states.add);
    var up = 0, cancelled = 0, taps = 0;
    await t.pumpWidget(MaterialApp(
      theme: ThemeData(platform: TargetPlatform.android),
      home: Builder(
          builder: (context) => PopScope(
                onPopInvokedWithResult: (popped, _) {
                  if (!popped &&
                      ModalRoute.of(context)!.willHandlePopInternally) {
                    Navigator.pop(context);
                  }
                },
                child: Scaffold(
                  key: scaffold,
                  onDrawerChanged: guard.onDrawerChanged,
                  drawer: guard.surface(
                      const Drawer(width: 240, child: Text('Directory')),
                      modal: false),
                  body: guard.protect(Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerUp: (_) => up++,
                    onPointerCancel: (_) => cancelled++,
                    child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => taps++,
                        child: const SizedBox.expand()),
                  )),
                ),
              )),
    ));
    final app = scaffold.currentState!;
    void open() => guard.open(app.openDrawer);
    const outside = Offset(680, 300);

    final held = await t.startGesture(outside);
    open();
    expect(guard.blocked, isTrue);
    // No rendered scrim yet.
    await t.tapAt(outside);
    await t.pumpAndSettle();
    expect(cancelled, 1);
    expect(states, [true]);
    expect(find.text('Directory'), findsOneWidget);
    final heldOnScrim = await t.startGesture(outside);
    await t.binding.handlePopRoute();
    await t.pump();
    await t.pump(const Duration(milliseconds: 36));
    expect(guard.blocked, isTrue);
    await t.pumpAndSettle();
    expect(guard.blocked, isFalse);
    await heldOnScrim.up();
    await held.up();
    await t.pumpAndSettle();
    expect(up, 0);
    await t.tapAt(outside);
    expect(up, 1);

    // Interrupted exit, then cancelled drag starting on the open drawer.
    open();
    await t.pumpAndSettle();
    app.closeDrawer();
    await t.pump();
    await t.pump(const Duration(milliseconds: 56));
    open();
    await t.pumpAndSettle();
    expect(states, [true, false, true]);
    final cancel = await t.startGesture(const Offset(150, 300));
    await cancel.moveBy(const Offset(-35, 0));
    await t.pump();
    await cancel.moveBy(const Offset(-28, 0));
    await t.pump();
    await cancel.cancel();
    await t.pumpAndSettle();
    expect(guard.blocked, isTrue);
    expect(find.text('Directory'), findsOneWidget);
    await t.tapAt(outside);
    await t.pumpAndSettle();
    expect(up, 1);
    expect(states, [true, false, true, false]);

    open();
    app.closeDrawer();
    await t.pumpAndSettle();
    expect(guard.blocked, isFalse);
    expect(find.text('Directory'), findsNothing);
    // An edge swipe mounts the drawer before onDrawerChanged(true).
    final edge = await t.startGesture(const Offset(3, 300));
    await edge.moveBy(const Offset(40, 0));
    await t.pump();
    await edge.moveBy(const Offset(70, 0));
    await t.pump();
    expect(guard.blocked, isTrue);
    await edge.moveBy(const Offset(160, 0));
    await t.pump();
    await edge.up();
    await t.pumpAndSettle();
    expect(find.text('Directory'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(guard.blocked, isFalse);
    // The preexisting translucent platform edge supplies raw events to
    // both surfaces. Only the drawer can recognize that gesture.
    expect(taps, 1);
    await t.tapAt(outside);
    expect(taps, 2);
    expect(t.takeException(), isNull);
  });
}
