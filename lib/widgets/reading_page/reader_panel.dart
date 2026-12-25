import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/ai/chat_scroll.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart' show PredictiveBackEvent;

/// The keyboard moves the composer, never the top of an expanded panel.
/// Chat's Scaffold consumes its own insets. Other panels consume them here.
class ReaderPanel extends StatefulWidget {
  const ReaderPanel({
    super.key,
    required this.child,
    this.initial = .48,
    this.minimumHeight = 340,
    this.startExpanded = false,
    this.avoidKeyboard = true,
  });

  final Widget child;
  final double initial;
  final double minimumHeight;
  final bool startExpanded;
  final bool avoidKeyboard;

  @override
  State<ReaderPanel> createState() => _ReaderPanelState();
}

class _ReaderPanelState extends State<ReaderPanel>
    with SingleTickerProviderStateMixin {
  late final _extent = AnimationController(
    vsync: this,
    value: widget.startExpanded ? 1 : widget.initial,
  );
  late double _target = _extent.value;
  late double _displayed = _extent.value;
  bool _dragging = false;
  double _lastInset = 0;
  bool _hiding = false;
  ({double extent, double inset, double upper})? _opening;
  KeyboardMotion? _lastMotion;

  @override
  void initState() {
    super.initState();
    _SheetBack.instance.panels.add(this);
  }

  ModalBottomSheetRoute<dynamic>? get _backRoute {
    if (!mounted ||
        _dragging ||
        _lastInset > 0 ||
        MediaQuery.disableAnimationsOf(context)) {
      return null;
    }
    final route = ModalRoute.of(context);
    return route is ModalBottomSheetRoute &&
            route.isCurrent &&
            route.popGestureEnabled
        ? route
        : null;
  }

  // Only taps and releases animate. IME frames use the current constraints
  // directly, without notifying controller listeners during layout.
  static final _spring =
      SpringDescription.withDampingRatio(mass: 1, stiffness: 1500);
  double? _keyboardExtent;
  double get _value => _keyboardExtent ?? _extent.value;
  BuildContext? _listDrag;

  void _place(double value) {
    _extent.stop();
    _keyboardExtent = value;
  }

  void _moveTo(double target, {double? velocity}) {
    _opening = null;
    _target = target;
    final start = velocity == null ? _displayed : _extent.value;
    _keyboardExtent = null;
    if (MediaQuery.disableAnimationsOf(context) || start == target) {
      _extent.value = target;
      return;
    }
    final speed = velocity ?? _extent.velocity;
    _extent.animateWith(SpringSimulation(
        _spring, start, target, speed * (target - start) > 0 ? speed : 0,
        snapToEnd: true,
        tolerance: const Tolerance(distance: .0003, velocity: .01)));
  }

  void _startDrag() {
    _dragging = true;
    _opening = null;
    _keyboardExtent = null;
    _extent.value = _target = _displayed;
    FocusScope.of(context).unfocus();
  }

  void _drag(double delta, double max, double collapsed) {
    _extent.value = _target = (_extent.value - delta / max).clamp(collapsed, 1.0);
  }

  void _release(double velocity, double max, double collapsed) {
    if (!_dragging) return;
    _dragging = false;
    _listDrag = null;
    // A fling chooses its destination even if it ended near the other stop.
    // Dragging down only folds the panel, so a draft cannot be dismissed.
    final expand = velocity.abs() >= 700
        ? velocity < 0
        : _extent.value > (1 + collapsed) / 2;
    _moveTo(expand ? 1 : collapsed, velocity: -velocity / max);
  }

  bool _onScroll(ScrollNotification n, double max, double collapsed) {
    if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
    final source = n.context;
    if (source == null || (_dragging && _listDrag != source)) return false;
    if (n is ScrollEndNotification && _listDrag == source) {
      _release(n.dragDetails?.primaryVelocity ?? 0, max, collapsed);
    } else if (n is OverscrollNotification && n.dragDetails != null) {
      // Only a list can hand off. Editors, composer scroll views, drawers
      // and inertial scrolling keep their normal native behaviour.
      if (_listDrag == null &&
          (source.findAncestorWidgetOfExactType<EditableText>() != null ||
           source.findAncestorWidgetOfExactType<SingleChildScrollView>() != null ||
           source.findAncestorWidgetOfExactType<ComposerScrollView>() != null ||
           source.findAncestorWidgetOfExactType<Drawer>() != null)) {
        return false;
      }
      final dy = n.metrics.axisDirection == AxisDirection.up
          ? n.overscroll
          : -n.overscroll;
      if (_listDrag == null) {
        if (dy > 0 ? _displayed <= collapsed : _displayed >= 1) return false;
        _listDrag = source;
        _startDrag();
      }
      _drag(dy, max, collapsed);
    }
    return false;
  }

  // Run with this frame's constraints. The animation channel and Flutter's
  // window metrics are independent, and either may deliver the final frame first.
  void _syncKeyboard(double inset, double minimum, KeyboardMotion? motion,
      double dpr, bool current, bool reduced) {
    final was = _lastInset;
    final reversed = _hiding && inset > was;
    if (inset != was) _hiding = inset < was;
    final changed = motion != _lastMotion;
    _lastInset = inset;
    _lastMotion = motion;
    if (!current) {
      _opening = null;
      return;
    }
    if (_dragging) return;
    if (reduced && _extent.isAnimating) _place(_target);

    final upper =
        motion != null && motion.visible == null ? motion.upper / dpr : 0.0;
    if (inset > 0 &&
        (was == 0 || reversed) &&
        _opening == null &&
        (_value < 1 || _target < 1)) {
      final start = (reversed ? _displayed : _value).clamp(minimum, 1.0);
      _place(start);
      _target = 1;
      _opening = (extent: start, inset: was, upper: upper);
      if (upper <= was) {
        // Wait one frame for late bounds. Without them, expand once instead
        // of running a competing spring while the IME is still moving.
        final opening = _opening;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _opening != opening || _lastInset <= 0) return;
          setState(() => _place(1));
        });
      }
    }
    final from = _opening;
    if (from == null) return;
    if (inset == 0 || (changed && motion?.visible == false)) {
      _opening = null;
      if (from.upper == 0 && _value == 1 && inset == 0 && !changed) {
        return;
      }
      _target = from.extent;
      _place(_target);
      return;
    }
    if (changed && motion?.visible == true) {
      // The final metric can be smaller than the reported Android maximum.
      _opening = null;
      _place(_target = 1);
      return;
    }
    if (changed && motion == null) {
      _opening = null;
      _place(_target = _hiding ? from.extent : 1);
      return;
    }
    if (changed && upper > was && upper != from.upper) {
      // Late bounds take over at the last displayed position, not at zero.
      _opening =
          (extent: _displayed.clamp(minimum, 1.0), inset: was, upper: upper);
    }
    final start = _opening!;
    if (start.upper <= start.inset) return;
    final progress =
        ((inset - start.inset) / (start.upper - start.inset)).clamp(0.0, 1.0);
    final origin = start.extent.clamp(minimum, 1.0);
    _place(origin + (1 - origin) * progress);
    if (progress >= 1) _opening = null;
  }

  @override
  void dispose() {
    _SheetBack.instance.detach(this);
    _extent.dispose();
    super.dispose();
  }

  _PanelScrollPhysics? _physics;

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    final platform = behavior.getScrollPhysics(context);
    if (_physics?.parent != platform) {
      _physics = _PanelScrollPhysics(parent: platform);
    }
    return ScrollConfiguration(
      behavior: behavior.copyWith(physics: _physics),
      child: ValueListenableBuilder<KeyboardMotion?>(
        valueListenable: ReaderKeyboard.motion,
        builder: (context, motion, _) => _buildPanel(context, motion),
      ),
    );
  }

  Widget _buildPanel(BuildContext context, KeyboardMotion? motion) {
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    final l = L10n.of(context);
    final current = ModalRoute.isCurrentOf(context) != false;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final reduced = MediaQuery.disableAnimationsOf(context);
    final route = widget.startExpanded ? ModalRoute.of(context) : null;
    final bottomPadding = widget.avoidKeyboard
        ? (inset > bottom ? inset : bottom)
        : MediaQuery.paddingOf(context).bottom;
    return LayoutBuilder(builder: (context, constraints) {
      final max = constraints.maxHeight;
      if (max == 0) return const SizedBox.shrink();
      final min = widget.minimumHeight.clamp(0.0, max);
      _syncKeyboard(
          inset, min / max, motion, dpr, current, reduced);

      void toggle() {
        final expanded = _target >= .85;
        if (expanded) FocusScope.of(context).unfocus();
        _moveTo(expanded ? widget.initial : 1);
      }

      final collapsed = widget.initial.clamp(min / max, 1.0);
      Widget content = RepaintBoundary(child: widget.child);
      if (route is ModalBottomSheetRoute && route.animation != null) {
        // Direct writing starts the IME while the modal itself is still
        // translating up. Exclude its off-screen portion from the editor's
        // layout, keeping the input immediately above the keyboard.
        final entry = route.animation!;
        final curve = route.sheetAnimationStyle?.curve ?? Easing.legacyDecelerate;
        content = AnimatedBuilder(
          animation: entry,
          child: content,
          builder: (_, child) {
            final offset = entry.status == AnimationStatus.forward
                ? max * (1 - curve.transform(entry.value))
                : 0.0;
            final available = (max - bottomPadding - 28 - 56).clamp(0.0, max);
            return Padding(
              padding: EdgeInsets.only(bottom: offset.clamp(0.0, available)),
              child: child,
            );
          },
        );
      }
      return AnimatedBuilder(
        animation: _extent,
        builder: (context, body) {
          final height = (max * _value).clamp(min, max);
          _displayed = height / max;
          return SizedBox(
            height: height,
            child: Stack(fit: StackFit.expand, children: [
              Column(children: [
                if (max > min)
                  Semantics(
                    button: true,
                    label: _target >= .85
                        ? l.readerPanelShrink
                        : l.readerPanelExpand,
                    child: GestureDetector(
                      key: const ValueKey('reader-panel-grip'),
                      behavior: HitTestBehavior.opaque,
                      onTap: toggle,
                      child: SizedBox(
                        width: double.infinity,
                        height: 28,
                        child: Center(
                          child: Container(
                            width: 42,
                            height: 4,
                            decoration: BoxDecoration(
                                color: Theme.of(context).colorScheme.outlineVariant,
                                borderRadius: BorderRadius.circular(4)),
                          ),
                        ),
                      ),
                    ),
                  ),
                Expanded(child: body!),
              ]),
              // The translucent drag target includes the title without
              // adding padding or blocking taps on title actions.
              if (max > min)
                Positioned(
                  top: 0, left: 0, right: 0,
                  height: 28 + kMinInteractiveDimension,
                  child: GestureDetector(
                    key: const ValueKey('reader-panel-header'),
                    behavior: HitTestBehavior.translucent,
                    excludeFromSemantics: true,
                    onVerticalDragStart: (_) => _startDrag(),
                    onVerticalDragUpdate: (event) =>
                        _drag(event.delta.dy, max, collapsed),
                    onVerticalDragEnd: (event) =>
                        _release(event.primaryVelocity ?? 0, max, collapsed),
                    onVerticalDragCancel: () => _release(0, max, collapsed),
                  ),
                ),
            ]),
          );
        },
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) => max > min && _onScroll(n, max, collapsed),
          child: Padding(
            padding: EdgeInsets.only(bottom: bottomPadding),
            child: content,
          ),
        ),
      );
    });
  }
}

// Shrinking a bottom-anchored list moves its *upper* boundary. Keep that
// boundary under the finger so the next drag isn't consumed scrolling back
// to the same edge. Preserve the platform physics everywhere else.
class _PanelScrollPhysics extends ScrollPhysics {
  const _PanelScrollPhysics({super.parent});

  @override
  _PanelScrollPhysics applyTo(ScrollPhysics? ancestor) =>
      _PanelScrollPhysics(parent: buildParent(ancestor));

  @override
  double adjustPositionForNewDimensions({
    required ScrollMetrics oldPosition,
    required ScrollMetrics newPosition,
    required bool isScrolling,
    required double velocity,
  }) {
    if (isScrolling &&
        velocity == 0 &&
        oldPosition.axisDirection == AxisDirection.up &&
        newPosition.pixels == oldPosition.maxScrollExtent &&
        newPosition.viewportDimension < oldPosition.viewportDimension) {
      return newPosition.maxScrollExtent;
    }
    return super.adjustPositionForNewDimensions(
        oldPosition: oldPosition,
        newPosition: newPosition,
        isScrolling: isScrolling,
        velocity: velocity);
  }
}

// Keep one observer alive across sheet disposal. Flutter removes disposed
// observers from the active gesture and would deliver a late commit as a
// second, ordinary Back to the reader underneath.
class _SheetBack with WidgetsBindingObserver {
  _SheetBack() {
    WidgetsBinding.instance.addObserver(this);
  }

  static final instance = _SheetBack();
  final panels = <_ReaderPanelState>{};
  ModalBottomSheetRoute<dynamic>? _route;
  _ReaderPanelState? _owner;
  AnimationController? _sheetController;

  // The sheet already applies a deceleration curve. Undo it during direct
  // manipulation only, leaving normal opening and closing unchanged.
  double _position(double progress) {
    if (progress == 0 || progress == 1) return 1 - progress;
    final curve = _route!.sheetAnimationStyle?.curve ?? Easing.legacyDecelerate;
    double lo = 0, hi = 1;
    for (var i = 0; i < 13; i++) {
      final mid = (lo + hi) / 2;
      if (curve.transform(mid) < 1 - progress) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) / 2;
  }

  @override
  bool handleStartBackGesture(PredictiveBackEvent event) {
    if (event.isButtonEvent || _route != null) return false;
    for (final panel in panels) {
      final route = panel._backRoute;
      if (route == null) continue;
      _owner = panel;
      _route = route;
      _sheetController = panel.context
          .findAncestorWidgetOfExactType<BottomSheet>()
          ?.animationController;
      route.handleStartBackGesture(progress: _position(event.progress));
      return true;
    }
    return false;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent event) {
    _route?.handleUpdateBackGestureProgress(
        progress: _position(event.progress));
  }

  @override
  void handleCancelBackGesture() {
    final route = _route;
    // Flutter restores only the current route. If a dialog covered the
    // sheet mid-gesture, finish opening it underneath without popping either.
    if (route != null && route.isActive && !route.isCurrent) {
      _sheetController?.forward();
    }
    _sheetController = null;
    _owner = null;
    _route = null;
    route?.handleCancelBackGesture();
  }

  @override
  void handleCommitBackGesture() {
    final route = _route;
    if (route == null) return;
    if (!route.isCurrent ||
        route.willHandlePopInternally ||
        route.popDisposition != RoutePopDisposition.pop) {
      handleCancelBackGesture();
      return;
    }
    // A normal page commit rewinds to 1 before animating out. Resume the
    // bottom sheet from its current offset and end the gesture after disposal.
    _finishAfterExit(route);
    route.navigator!.pop();
  }

  void detach(_ReaderPanelState panel) {
    panels.remove(panel);
    if (_owner != panel) return;
    final route = _route!;
    if (route.isActive) {
      // The widget was replaced, but the route still belongs to the stack.
      handleCancelBackGesture();
    } else {
      _finishAfterExit(route);
    }
  }

  void _finishAfterExit(ModalBottomSheetRoute<dynamic> route) {
    _sheetController = null;
    _owner = null;
    _route = null;
    final nav = route.navigator;
    if (nav == null) return;
    route.completed.then((_) {
      if (nav.mounted) nav.didStopUserGesture();
    });
  }
}
