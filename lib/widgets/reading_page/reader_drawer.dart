import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Scaffold reports "closed" when the closing fling *starts*. Keep the
/// reader inert until the actual drawer and scrim leave the render tree.
class ReaderDrawerGuard {
  ReaderDrawerGuard({this.onBlockedChanged});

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
