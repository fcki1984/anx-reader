import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Scaffold reports "closed" when the closing fling *starts*. Keep the
/// reader inert until the actual drawer and scrim leave the render tree.
class ReaderDrawerGuard {
  ReaderDrawerGuard({this.onBlockedChanged});

  /// Keep the usual 20 logical pixels *outside* Android's system gesture
  /// area. Neither the system nor an edge tap should open the drawer.
  static double? edgeWidth(BuildContext context) {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    final start = Directionality.of(context) == TextDirection.ltr;
    final insets = MediaQuery.systemGestureInsetsOf(context);
    final padding = MediaQuery.paddingOf(context);
    final edge = start ? insets.left : insets.right;
    final cutout = start ? padding.left : padding.right;
    return edge <= cutout ? null : 20 + edge;
  }

  final ValueChanged<bool>? onBlockedChanged;
  bool _blocked = false;
  bool get blocked => _blocked;
  int _surfaces = 0;
  final _down = <int>{};

  void _block(bool value) {
    if (_blocked == value) return;
    _blocked = value;
    onBlockedChanged?.call(value);
  }

  /// Cancel an existing pointer only on an explicit open. Cancelling the
  /// edge recognizer's own pointer on a partial drawer drag stops the drawer.
  void open(VoidCallback show) {
    for (final pointer in _down.toList()) {
      GestureBinding.instance.cancelPointer(pointer);
    }
    _down.clear();
    show();
  }

  /// Lock immediately, including before the first frame of openDrawer().
  /// Edge drags under 50% are covered by the surface's mount below.
  void onDrawerChanged(bool opening) {
    if (opening) {
      _block(true);
    } else if (_surfaces == 0) {
      // Open followed by close before a single frame has been painted.
      _block(false);
    }
  }

  Widget protect(Widget child) => _ReaderInput(this, child);

  Widget surface(Widget child, {required bool modal}) => _DrawerLifetime(
      this, modal ? child : PopScope(canPop: false, child: child));
}

class _DrawerLifetime extends StatefulWidget {
  const _DrawerLifetime(this.guard, this.child);
  final ReaderDrawerGuard guard;
  final Widget child;

  @override
  State<_DrawerLifetime> createState() => _DrawerLifetimeState();
}

class _DrawerLifetimeState extends State<_DrawerLifetime> {
  @override
  void initState() {
    super.initState();
    widget.guard._surfaces++;
    widget.guard._block(true);
  }

  @override
  void dispose() {
    widget.guard._surfaces--;
    if (widget.guard._surfaces == 0) widget.guard._block(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Read the lock at hit test time, without rebuilding a WebView. A pointer
/// beginning behind the barrier stays there even if the drawer unmounts
/// before pointer-up. The next pointer never waits for a debounce timer.
class _ReaderInput extends SingleChildRenderObjectWidget {
  const _ReaderInput(this.guard, Widget child) : super(child: child);
  final ReaderDrawerGuard guard;

  @override
  _RenderReaderInput createRenderObject(BuildContext context) =>
      _RenderReaderInput(guard);

  @override
  void updateRenderObject(
      BuildContext context, _RenderReaderInput renderObject) {
    renderObject.guard = guard;
  }
}

class _RenderReaderInput extends RenderProxyBox {
  _RenderReaderInput(this.guard);
  ReaderDrawerGuard guard;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      guard.blocked
          ? size.contains(position)
          : super.hitTest(result, position: position);

  @override
  void handleEvent(PointerEvent event, covariant BoxHitTestEntry entry) {
    if (event is PointerDownEvent) {
      guard._down.add(event.pointer);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      guard._down.remove(event.pointer);
    }
  }
}

/// Win only horizontal touch drags that start in Android's Back strips.
/// A translucent target ahead of the Scaffold joins the arena first, leaving
/// taps, selection long presses and vertical scrolling to the actual reader.
class ReaderBackEdges extends StatelessWidget {
  const ReaderBackEdges({super.key, required this.child});

  // Raw pointer listeners (the comic pager) do not join the gesture arena.
  static bool contains(BuildContext context, PointerDownEvent event) {
    if (defaultTargetPlatform != TargetPlatform.android ||
        event.kind != PointerDeviceKind.touch) {
      return false;
    }
    final edges = MediaQuery.systemGestureInsetsOf(context);
    final x = event.position.dx;
    return x < edges.left ||
        x >= MediaQuery.sizeOf(context).width - edges.right;
  }

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final edges = MediaQuery.systemGestureInsetsOf(context);
    Widget strip(double width, {required bool left}) => Positioned(
          top: 0,
          bottom: 0,
          left: left ? 0 : null,
          right: left ? null : 0,
          width: width,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            excludeFromSemantics: true,
            supportedDevices: const {PointerDeviceKind.touch},
            onHorizontalDragStart: (_) {},
          ),
        );
    return Stack(fit: StackFit.expand, children: [
      child,
      if (edges.left > 0) strip(edges.left, left: true),
      if (edges.right > 0) strip(edges.right, left: false),
    ]);
  }
}
