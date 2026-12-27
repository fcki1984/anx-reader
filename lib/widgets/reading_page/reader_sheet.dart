part of 'reader_panel.dart';

/// Keep each reading tool's own height, shape, scrolling and result type.
/// The route and its scrim share a clock, including interrupted transitions.
Future<T?> showReaderSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool isScrollControlled = false,
  bool useSafeArea = false,
  bool enableDrag = true,
  bool? showDragHandle,
  BoxConstraints? constraints,
  Color? backgroundColor,
  Clip? clipBehavior,
  AnimationStyle? sheetAnimationStyle,
}) async {
  final nav = Navigator.of(context);
  final l = MaterialLocalizations.of(context);
  final next = _ReaderSheetRoute<T>(
    builder: builder,
    capturedThemes: InheritedTheme.capture(from: context, to: nav.context),
    barrierLabel: l.scrimLabel,
    barrierOnTapHint: l.scrimOnTapHint(l.bottomSheetLabel),
    modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
    isScrollControlled: isScrollControlled,
    useSafeArea: useSafeArea,
    enableDrag: enableDrag,
    showDragHandle: showDragHandle,
    constraints: constraints,
    backgroundColor: backgroundColor,
    clipBehavior: clipBehavior,
    sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : sheetAnimationStyle ??
            const AnimationStyle(
                duration: Duration(milliseconds: 190),
                reverseDuration: Duration(milliseconds: 155)),
  );
  // Navigator.pop completes before the old overlay is removed. Reopening
  // immediately can otherwise mount the same chat GlobalKey in two sheets.
  final previous = _ReaderSheetRoute._exiting[nav];
  if (previous != null) {
    await previous._finishExit();
    if (!nav.mounted) return null;
  }
  return nav.push(next);
}

class _ReaderSheetRoute<T> extends ModalBottomSheetRoute<T> {
  _ReaderSheetRoute({
    required super.builder,
    required super.isScrollControlled,
    super.capturedThemes,
    super.barrierLabel,
    super.barrierOnTapHint,
    super.modalBarrierColor,
    super.useSafeArea,
    super.enableDrag,
    super.showDragHandle,
    super.constraints,
    super.backgroundColor,
    super.clipBehavior,
    super.sheetAnimationStyle,
  });

  static final _exiting = Expando<_ReaderSheetRoute<dynamic>>();

  @override
  bool didPop(T? result) {
    final nav = navigator!;
    if (!super.didPop(result)) return false;
    _exiting[nav] = this;
    completed.then((_) {
      if (_exiting[nav] == this) _exiting[nav] = null;
    });
    return true;
  }

  Future<void> _finishExit() async {
    if (controller!.isAnimating) controller!.value = 0;
    await completed;
  }

  // User-driven motion covers the whole sheet. A normal open or close only
  // moves 28 logical pixels. Both use the route controller so a dismissal
  // can continue from the last position without restarting at full height.
  bool _direct = false;
  bool _closing = false;
  bool _cancelled = false;
  bool _toolDragging = false;
  final _surface = GlobalKey();

  @override
  late final Curve barrierCurve = _SheetCurve(() => _direct);

  @override
  AnimationController createAnimationController() {
    final animation = super.createAnimationController();
    animation.addStatusListener((status) {
      if (status == AnimationStatus.completed && !_toolDragging) {
        _direct = false;
      }
    });
    return animation;
  }

  double get displacement => _direct ? 1 - controller!.value : 0;

  double get entryOffset =>
      _direct ? 0 : 28 * (1 - barrierCurve.transform(controller!.value));

  double grab(double height) {
    final fraction = _direct ? displacement : entryOffset / height;
    if (fraction > 0) follow(fraction);
    return fraction * height;
  }

  void follow(double fraction) {
    if (!isCurrent || _closing) return;
    _direct = true;
    controller!.value = (1 - fraction).clamp(.001, 1.0);
  }

  void restore() {
    if (isActive && _direct && !_closing) controller!.forward();
  }

  void _startToolDrag(DragStartDetails details) {
    // A native BottomSheet drag divides motion by the actual child height.
    // Convert any remaining entry offset before handing it the controller.
    _toolDragging = true;
    final height = _surface.currentContext?.size?.height;
    if (height != null && height > 0) grab(height);
    _direct = true;
  }

  void _endToolDrag(DragEndDetails details, {required bool isClosing}) {
    _toolDragging = false;
    if (controller!.isCompleted) _direct = false;
  }

  void _cancelDrag() {
    if (!_direct) return;
    // Flutter reports an accepted drag's cancellation to BottomSheet as an
    // end event. Its onClosing callback runs later in the same dispatch.
    _cancelled = true;
    restore();
    Future<void>.microtask(() => _cancelled = false);
  }

  Future<void> dismiss() async {
    if (_cancelled) {
      restore();
      return;
    }
    if (!isCurrent || _closing) return;
    _closing = true;
    await navigator!.maybePop();
    _closing = false;
    // A keyboard, local history entry or PopScope consumed the request.
    if (isActive) restore();
  }

  @override
  void handleUpdateBackGestureProgress({required double progress}) {
    _direct = true;
    super.handleUpdateBackGestureProgress(progress: progress);
  }

  @override
  void handleStartBackGesture({double progress = 0}) {
    _direct = true;
    super.handleStartBackGesture(progress: progress);
  }

  @override
  void handleCancelBackGesture() {
    if (controller!.isCompleted) _direct = false;
    super.handleCancelBackGesture();
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation) {
    final content = DisplayFeatureSubScreen(
      child: Builder(builder: (context) {
        final theme = Theme.of(context);
        final sheetTheme = theme.bottomSheetTheme;
        final reduced = MediaQuery.disableAnimationsOf(context);
        controller!.duration = reduced ? Duration.zero : transitionDuration;
        controller!.reverseDuration =
            reduced ? Duration.zero : reverseTransitionDuration;
        if (reduced) {
          if (!_direct && controller!.isAnimating) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              final active = controller;
              if (active == null || _direct || !active.isAnimating) return;
              active.value = active.isForwardOrCompleted ? 1 : 0;
            });
          }
        }
        final label = switch (theme.platform) {
          TargetPlatform.iOS || TargetPlatform.macOS => '',
          _ => MaterialLocalizations.of(context).dialogLabel,
        };
        return Semantics(
          scopesRoute: true,
          namesRoute: true,
          explicitChildNodes: true,
          label: label,
          child: Align(
            alignment: Alignment.bottomCenter,
            child: LayoutBuilder(builder: (context, bounds) {
              final limit = isScrollControlled
                  ? bounds.maxHeight
                  : bounds.maxHeight * scrollControlDisabledMaxHeightRatio;
              return ConstrainedBox(
                constraints:
                    BoxConstraints(minWidth: bounds.maxWidth, maxHeight: limit),
                child: AnimatedBuilder(
                  animation: animation,
                  child: BottomSheet(
                    key: _surface,
                    animationController: controller,
                    onClosing: dismiss,
                    onDragStart: _startToolDrag,
                    onDragEnd: _endToolDrag,
                    enableDrag: enableDrag,
                    showDragHandle: showDragHandle,
                    constraints: constraints,
                    backgroundColor:
                        backgroundColor ?? sheetTheme.modalBackgroundColor,
                    elevation: sheetTheme.modalElevation ??
                        sheetTheme.elevation ??
                        (theme.useMaterial3 ? 1 : 0),
                    clipBehavior: clipBehavior,
                    builder: builder,
                  ),
                  builder: (context, child) {
                    final progress = reduced && !_direct
                        ? 1.0
                        : barrierCurve.transform(animation.value);
                    return Listener(
                      onPointerCancel: (_) => _cancelDrag(),
                      child: Transform.translate(
                        offset: Offset(0, reduced ? 0 : entryOffset),
                        child: FractionalTranslation(
                          translation:
                              Offset(0, _direct ? 1 - animation.value : 0),
                          child: Opacity(
                              opacity: _direct ? 1 : progress, child: child),
                        ),
                      ),
                    );
                  },
                ),
              );
            }),
          ),
        );
      }),
    );
    final sheet = useSafeArea
        ? SafeArea(bottom: false, child: content)
        : MediaQuery.removePadding(
            context: context, removeTop: true, child: content);
    return capturedThemes?.wrap(sheet) ?? sheet;
  }
}

class _SheetCurve extends Curve {
  const _SheetCurve(this.tracking);
  final ValueGetter<bool> tracking;

  @override
  double transformInternal(double t) =>
      tracking() ? t : Curves.easeOutCubic.transform(t);
}
