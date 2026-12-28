import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/reading_page/reader_keyboard.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart' show PredictiveBackEvent;

part 'reader_sheet.dart';

/// A discussion expands with its first IME opening. Once fully open, the
/// header stays put until the reader deliberately resizes or closes it.
/// Chat's Scaffold consumes its own insets. Other panels consume them here.
class ReaderPanel extends StatefulWidget {
  const ReaderPanel({
    super.key,
    required this.child,
    this.initial = .5,
    this.minimumHeight = 340,
    this.startExpanded = false,
    this.avoidKeyboard = true,
    this.isTool = false,
  });

  final Widget child;
  final double initial;
  final double minimumHeight;
  final bool startExpanded;
  final bool avoidKeyboard;

  /// Short settings panels can resize at a list boundary and return to their
  /// original height with the keyboard. Discussion history scrolls on its own.
  final bool isTool;

  /// Whether this panel protects an active hardware-keyboard editor on Escape.
  static bool handlesDesktopInput(BuildContext context) {
    final panel = context.findAncestorStateOfType<_ReaderPanelState>();
    return panel?._trackDesktopFocus ?? false;
  }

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
  double _dragOrigin = 0;
  double _dragDistance = 0;
  ModalBottomSheetRoute<dynamic>? _route;
  _ReaderSheetRoute<dynamic>? get _sheet {
    final route = _route;
    return route is _ReaderSheetRoute ? route : null;
  }

  late final _keyboardBack = _KeyboardBack(() {
    if (mounted && _route?.isCurrent == true) {
      // A late Android show-end can follow an already accepted Back. Remember
      // the height at the time of cancellation, even before the first inset.
      if (ReaderKeyboard.moving && !_dragging) {
        final start = _opening?.extent ?? (_lastInset == 0 ? _displayed : 1.0);
        if (start < 1) _restoreAfterHide ??= start;
      }
      // Keep focus inside the modal route so the next Escape can dismiss it.
      FocusManager.instance.primaryFocus?.unfocus();
    }
  });
  bool _trackDesktopFocus = false;
  bool _desktopEditing = false;
  bool _insetVisible = false;
  double _lastInset = 0;
  bool _hiding = false;
  double? _restoreAfterHide;
  ({double extent, double inset, double upper})? _opening;
  KeyboardMotion? _lastMotion;

  @override
  void initState() {
    super.initState();
    _SheetBack.instance.panels.add(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    final sheet = route is ModalBottomSheetRoute ? route : null;
    if (_route != sheet) {
      _route?.unregisterPopEntry(_keyboardBack);
      ReaderKeyboard.motion.removeListener(_syncBack);
      _route = sheet;
      if (sheet != null) {
        // A previous route's IME may still be closing when a fresh panel
        // mounts. Only a new rise should expand this discussion.
        if (!widget.isTool) {
          _lastInset = MediaQuery.viewInsetsOf(context).bottom;
        }
        ReaderKeyboard.motion.addListener(_syncBack);
        sheet.registerPopEntry(_keyboardBack);
      }
    }
    final trackFocus = sheet != null &&
        switch (Theme.of(context).platform) {
          TargetPlatform.windows ||
          TargetPlatform.linux ||
          TargetPlatform.macOS =>
            true,
          _ => false,
        };
    if (_trackDesktopFocus != trackFocus) {
      _trackDesktopFocus = trackFocus;
      if (trackFocus) {
        FocusManager.instance.addListener(_syncDesktopFocus);
      } else {
        FocusManager.instance.removeListener(_syncDesktopFocus);
        _desktopEditing = false;
      }
    }
    if (sheet != null) {
      _insetVisible = MediaQuery.viewInsetsOf(context).bottom > 0;
      _syncBack();
    }
  }

  // A button and the editor share the same focus ancestors. Moving between
  // them changes primaryFocus without toggling an outer Focus.hasFocus.
  void _syncDesktopFocus() {
    if (!mounted || _route?.isCurrent != true) return;
    final target = FocusManager.instance.primaryFocus?.context;
    final editor = target?.findAncestorWidgetOfExactType<EditableText>();
    final editing = editor != null &&
        !editor.readOnly &&
        editor.focusNode.hasPrimaryFocus &&
        target?.findAncestorWidgetOfExactType<Drawer>() == null &&
        target?.findAncestorStateOfType<_ReaderPanelState>() == this;
    if (_desktopEditing == editing) return;
    _desktopEditing = editing;
    _syncBack();
  }

  // Update the pop entry synchronously on native start. Waiting for the next
  // build leaves a window where Back can already pop the whole route.
  void _syncBack() {
    _keyboardBack.canPopNotifier.value =
        !_desktopEditing && !ReaderKeyboard.moving && !_insetVisible;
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
    _restoreAfterHide = null;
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

  _ReaderSheetRoute<dynamic>? get _dragRoute =>
      _listDrag == null ? _sheet : null;

  void _startDrag(double max) {
    _dragging = true;
    _restoreAfterHide = null;
    _opening = null;
    _keyboardExtent = null;
    _extent.value = _target = _dragOrigin = _displayed;
    _dragDistance = _dragRoute?.grab(max * _dragOrigin) ?? 0;
    // Keep an active editor and the keyboard intact until a drag commits.
    if (_sheet == null) FocusScope.of(context).unfocus();
  }

  void _drag(double delta, double max, double collapsed) {
    final sheet = _dragRoute;
    if (sheet == null) {
      _extent.value =
          _target = (_extent.value - delta / max).clamp(collapsed, 1.0);
      return;
    }
    _dragDistance = (_dragDistance + delta)
        .clamp((_dragOrigin - 1) * max, _dragOrigin * max);
    // While typing, translate the intact editor until release so cancelling
    // never scrolls its draft. Otherwise resize down to the half-height stop
    // first, then pull the whole sheet below it.
    final floor = widget.isTool || _lastInset > 0 ? _dragOrigin : collapsed;
    final pull =
        (_dragDistance - (_dragOrigin - floor) * max).clamp(0.0, floor * max);
    if (pull > 0 || sheet.displacement > 0) sheet.follow(pull / (floor * max));
    _extent.value =
        _target = (_dragOrigin - _dragDistance / max).clamp(floor, 1.0);
  }

  void _release(double velocity, double max, double collapsed,
      {bool cancel = false}) {
    if (!_dragging) return;
    _dragging = false;
    final sheet = _dragRoute;
    _listDrag = null;
    if (sheet != null && !cancel && _dragDistance > 0) {
      final floor = widget.isTool ? _dragOrigin : collapsed;
      final travel = (_dragOrigin - floor) * max;
      final fling = velocity >= 700;
      // A short downward flick docks an expanded discussion. A long fling
      // or pulling past the half-height stop is an explicit dismissal.
      if ((fling &&
              (travel <= 0 || _dragDistance >= .30 * _dragOrigin * max)) ||
          (velocity > -700 && _dragDistance >= travel + .30 * floor * max)) {
        _dismissByDrag(sheet);
        return;
      }
      if (travel > 0 &&
          (fling || (velocity > -700 && _dragDistance >= travel / 2))) {
        if (_lastInset > 0) {
          // Convert the translation to height without moving the header.
          final height =
              (_dragOrigin * max - _dragDistance).clamp(floor * max, max);
          final extra = height - (_dragOrigin * max - _dragDistance);
          sheet.follow(extra / height);
          _extent.value = height / max;
          FocusScope.of(context).unfocus();
        }
        sheet.restore();
        _moveTo(floor, velocity: -velocity / max);
        return;
      }
    }
    sheet?.restore();
    if (cancel || (sheet != null && _dragDistance >= 0)) {
      _moveTo(_dragOrigin);
      return;
    }
    final expand = velocity.abs() >= 700
        ? velocity < 0
        : _extent.value > (1 + collapsed) / 2;
    _moveTo(expand ? 1 : collapsed, velocity: -velocity / max);
  }

  Future<void> _dismissByDrag(_ReaderSheetRoute<dynamic> sheet) async {
    // A committed pull explicitly closes the sheet, even while typing. Only
    // waive this panel's own keyboard guard, preserving child draft guards.
    _keyboardBack.canPopNotifier.value = true;
    try {
      final origin = _dragOrigin;
      await sheet.dismiss();
      // A child veto restores the translated route. Restore any height
      // already consumed by the drag as well, unless a new drag took over.
      if (mounted && sheet.isActive && !_dragging && _target != origin) {
        _moveTo(origin);
      }
    } finally {
      if (mounted) _syncBack();
    }
  }

  bool _onScroll(ScrollNotification n, double max, double collapsed) {
    if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
    final source = n.context;
    if (source == null || (_dragging && _listDrag != source)) return false;
    if (n is ScrollEndNotification && _listDrag == source) {
      _release(n.dragDetails?.primaryVelocity ?? 0, max, collapsed);
    } else if (n is OverscrollNotification && n.dragDetails != null) {
      // Editors and drawers inside settings keep their own scrolling.
      if (_listDrag == null &&
          (source.findAncestorWidgetOfExactType<EditableText>() != null ||
              source.findAncestorWidgetOfExactType<SingleChildScrollView>() !=
                  null ||
              source.findAncestorWidgetOfExactType<Drawer>() != null)) {
        return false;
      }
      final dy = n.metrics.axisDirection == AxisDirection.up
          ? n.overscroll
          : -n.overscroll;
      if (_listDrag == null) {
        if (dy > 0 ? _displayed <= collapsed : _displayed >= 1) return false;
        _listDrag = source;
        _startDrag(max);
      }
      _drag(dy, max, collapsed);
    }
    return false;
  }

  void _cancelOpening(double collapsed) {
    final from = _opening;
    var restore = _restoreAfterHide;
    if (from != null) restore ??= from.inset == 0 ? from.extent : collapsed;
    if (restore == null) return;
    _restoreAfterHide = null;
    _opening = null;
    _place(_target = restore);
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
    final collapsed = widget.initial.clamp(minimum, 1.0);
    if (!current) {
      if (_route?.isActive != true) return;
      // A touch menu can cover the sheet without taking its editor's focus.
      // Keep following that keyboard, including a hide after focus was lost.
      // A different editor owns its own IME and cannot finish our first show.
      final focus = FocusManager.instance.primaryFocus?.context;
      final editor = focus?.findAncestorWidgetOfExactType<EditableText>();
      if (editor == null) {
        if (_opening == null && _restoreAfterHide == null) return;
      } else if (focus?.findAncestorStateOfType<_ReaderPanelState>() != this) {
        _cancelOpening(collapsed);
        return;
      }
    }
    if (_dragging) return;
    if (reduced && _extent.isAnimating) _place(_target);

    final upper =
        motion != null && motion.visible == null ? motion.upper / dpr : 0.0;
    // A genuine reversal can be followed by a fresh show request. The old
    // cancellation no longer applies once that opening completes.
    if (reversed && was > 0) _restoreAfterHide = null;
    final restore = _restoreAfterHide ?? (widget.isTool ? collapsed : null);
    if (inset == 0 && (was > 0 || motion == null || motion.visible == false)) {
      _restoreAfterHide = null;
    }
    // Ordinary discussions keep the top fixed after a completed opening.
    // Only an explicit shrink, a cancelled first show, or a settings panel
    // may begin a new return path from the fully expanded position.
    if (restore != null &&
        inset < was &&
        (_opening == null || _opening!.upper == 0) &&
        _value >= 1) {
      _opening = (extent: restore, inset: 0.0, upper: was);
      _target = restore;
    }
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
    if (inset == 0) {
      _cancelOpening(collapsed);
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
    if (changed && !_hiding && upper > was && upper != from.upper) {
      // Late bounds take over at the last displayed position, not at zero.
      _opening =
          (extent: _displayed.clamp(minimum, 1.0), inset: was, upper: upper);
    }
    final start = _opening!;
    if (start.upper <= start.inset) {
      // Commit the fallback only as it is painted. Native bounds arriving
      // between the two frames can still take over from the current height.
      if (_value >= 1) _opening = null;
      return;
    }
    final progress =
        ((inset - start.inset) / (start.upper - start.inset)).clamp(0.0, 1.0);
    final origin = start.extent.clamp(minimum, 1.0);
    _place(origin + (1 - origin) * progress);
    if (progress >= 1) {
      _target = 1;
      _opening = null;
    }
  }

  @override
  void dispose() {
    _SheetBack.instance.detach(this);
    FocusManager.instance.removeListener(_syncDesktopFocus);
    ReaderKeyboard.motion.removeListener(_syncBack);
    _route?.unregisterPopEntry(_keyboardBack);
    _keyboardBack.canPopNotifier.dispose();
    _extent.dispose();
    super.dispose();
  }

  _PanelScrollPhysics? _physics;

  @override
  Widget build(BuildContext context) {
    final panel = ValueListenableBuilder<KeyboardMotion?>(
      valueListenable: ReaderKeyboard.motion,
      builder: (context, motion, _) => _buildPanel(context, motion),
    );
    if (!widget.isTool) return panel;
    final behavior = ScrollConfiguration.of(context);
    final platform = behavior.getScrollPhysics(context);
    if (_physics?.parent != platform) {
      _physics = _PanelScrollPhysics(parent: platform);
    }
    return ScrollConfiguration(
      behavior: behavior.copyWith(physics: _physics),
      child: panel,
    );
  }

  Widget _buildPanel(BuildContext context, KeyboardMotion? motion) {
    final inset = MediaQuery.viewInsetsOf(context).bottom;
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    final l = L10n.of(context);
    final current = ModalRoute.isCurrentOf(context) != false;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final reduced = MediaQuery.disableAnimationsOf(context);
    final route = _route;
    final bottomPadding =
        widget.avoidKeyboard ? (inset > 0 ? inset : bottom) : 0.0;
    return LayoutBuilder(builder: (context, constraints) {
      final max = constraints.maxHeight;
      if (max == 0) return const SizedBox.shrink();
      final min = widget.minimumHeight.clamp(0.0, max);
      _syncKeyboard(inset, min / max, motion, dpr, current, reduced);

      void toggle() {
        final expanded = _target >= .85;
        if (expanded) {
          // Android can leave its editing client attached after hiding.
          // Resizing then must not race the next tap with a second hide.
          if (inset > 0 || _desktopEditing || ReaderKeyboard.moving) {
            FocusManager.instance.primaryFocus?.unfocus();
          }
          if (_sheet != null && inset > 0) {
            _restoreAfterHide = _target = widget.initial;
            return;
          }
        }
        _moveTo(expanded ? widget.initial : 1);
      }

      final collapsed = widget.initial.clamp(min / max, 1.0);
      Widget content = RepaintBoundary(child: widget.child);
      if (route != null &&
          route.animation != null &&
          (widget.startExpanded || route is _ReaderSheetRoute)) {
        // A fast tap can bring up the keyboard before entry has finished.
        // Exclude the remaining offset so the editor touches the IME edge.
        final entry = route.animation!;
        final curve =
            route.sheetAnimationStyle?.curve ?? Easing.legacyDecelerate;
        content = AnimatedBuilder(
          animation: entry,
          child: content,
          builder: (_, child) {
            final entering = entry.status == AnimationStatus.forward &&
                inset > 0 &&
                !reduced;
            final offset = !entering
                ? 0.0
                : route is _ReaderSheetRoute
                    ? route.entryOffset
                    : max * (1 - curve.transform(entry.value));
            final available = (max - inset - 28 - 56).clamp(0.0, max);
            return Padding(
              padding: EdgeInsets.only(bottom: offset.clamp(0.0, available)),
              child: child,
            );
          },
        );
      }
      // After a vertical drag has won the arena, Flutter delivers a pointer
      // cancellation to its end callback. Intercept it before a fling can
      // close the sheet or blur the editor.
      return Listener(
        onPointerCancel: (_) => _release(0, max, collapsed, cancel: true),
        child: AnimatedBuilder(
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
                        child: TextFieldTapRegion(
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
                                      color: Theme.of(context)
                                          .colorScheme
                                          .outlineVariant,
                                      borderRadius: BorderRadius.circular(4)),
                                ),
                              ),
                            ),
                          ),
                        )),
                  Expanded(child: body!),
                ]),
                // The translucent drag target includes the title without
                // adding padding or blocking taps on title actions.
                if (max > min || _sheet != null)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 28 + kMinInteractiveDimension,
                    child: GestureDetector(
                      key: const ValueKey('reader-panel-header'),
                      behavior: HitTestBehavior.translucent,
                      excludeFromSemantics: true,
                      onVerticalDragStart: (_) => _startDrag(max),
                      onVerticalDragUpdate: (event) =>
                          _drag(event.delta.dy, max, collapsed),
                      onVerticalDragEnd: (event) =>
                          _release(event.primaryVelocity ?? 0, max, collapsed),
                      onVerticalDragCancel: () =>
                          _release(0, max, collapsed, cancel: true),
                    ),
                  ),
              ]),
            );
          },
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) =>
                widget.isTool && max > min && _onScroll(n, max, collapsed),
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomPadding),
              child: content,
            ),
          ),
        ),
      );
    });
  }
}

class _KeyboardBack extends PopEntry<Object?> {
  _KeyboardBack(this.unfocus);

  final VoidCallback unfocus;
  @override
  final ValueNotifier<bool> canPopNotifier = ValueNotifier(true);

  @override
  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (!didPop && !canPopNotifier.value) unfocus();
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
    if (_route is _ReaderSheetRoute || progress == 0 || progress == 1) {
      return 1 - progress;
    }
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
