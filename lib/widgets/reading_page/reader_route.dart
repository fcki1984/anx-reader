import 'dart:async';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show PredictiveBackEvent, SwipeEdge;

import 'reader_drawer.dart';

// Full-screen Android readers hide only the status bar. The navigation bar
// stays visible, even when the keyboard temporarily consumes padding.bottom.
bool get readerUsesNavigationInset =>
    defaultTargetPlatform == TargetPlatform.android;

double readerNavigationInset(BuildContext context) =>
    readerUsesNavigationInset ? MediaQuery.viewPaddingOf(context).bottom : 0;

bool animateBookOpening(BuildContext context) =>
    Prefs().openBookAnimation &&
    !Prefs().eInkMode &&
    !MediaQuery.disableAnimationsOf(context);

/// A reference pane already has a resolved position. Citations still need
/// text verification in the destination reader before progress can be saved.
typedef ReaderDestination = ({Book book, BookPassage? passage});

extension ReaderHandoff on ReaderRoute<ReaderDestination> {
  void resumeCitation(Book book, BookPassage passage) {
    final nav = navigator;
    if (nav == null || !isActive) return;
    // Close the chat sheet and any remaining source list before detaching
    // the reader. Its owner waits for completed before reusing the WebView key.
    nav.popUntil((route) => route == this);
    if (isCurrent) nav.pop<ReaderDestination>((book: book, passage: passage));
  }
}

PageRoute<void> readerDetailsRoute(WidgetBuilder builder) =>
    defaultTargetPlatform == TargetPlatform.android
        ? MaterialPageRoute<void>(builder: builder)
        : CupertinoPageRoute<void>(builder: builder);

PageRoute<void> readerImageRoute(BuildContext context, WidgetBuilder builder) {
  if (defaultTargetPlatform != TargetPlatform.android) {
    return MaterialPageRoute<void>(builder: builder);
  }
  final duration = MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 160);
  late final PageRoute<void> route;
  route = PageRouteBuilder<void>(
    allowSnapshotting: false,
    transitionDuration: duration,
    reverseTransitionDuration: duration,
    pageBuilder: (context, _, __) => builder(context),
    transitionsBuilder: (context, animation, secondary, child) =>
        _readerFade(route, context, animation, secondary, child),
  );
  return route;
}

// Keep Flutter's Android gesture observer mounted, including when the opening
// animation is disabled. Outside a gesture fade over the live page underneath
// without the Material surface-coloured intermediate frame.
Widget _readerFade<T>(
  PageRoute<T> route,
  BuildContext context,
  Animation<double> animation,
  Animation<double> secondaryAnimation,
  Widget child,
) {
  if (MediaQuery.disableAnimationsOf(context)) return child;
  final predictive = route.popGestureInProgress;
  return Theme.of(context).pageTransitionsTheme.buildTransitions<T>(
        route,
        context,
        predictive ? animation : kAlwaysCompleteAnimation,
        secondaryAnimation,
        FadeTransition(
          opacity: predictive ? kAlwaysCompleteAnimation : animation,
          child: child,
        ),
      );
}

/// Only a lightweight cover participates in the transition. Mounting a
/// platform view during a Hero flight can move or recreate the native view.
class ReaderRoute<T> extends CupertinoPageRoute<T> {
  ReaderRoute({
    required super.builder,
    required this.cover,
    this.paper,
  }) : super(
            allowSnapshotting: defaultTargetPlatform != TargetPlatform.android);

  static const _duration = Duration(milliseconds: 180);

  // The source page must stay painted in its original position throughout
  // the fade. Its secondary animation is still available to the tapped cover.
  @override
  DelegatedTransitionBuilder? get delegatedTransition =>
      defaultTargetPlatform == TargetPlatform.android
          ? _keepSource
          : super.delegatedTransition;

  static Widget? _keepSource(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    bool allowSnapshotting,
    Widget? child,
  ) =>
      child;

  @override
  Color? get barrierColor => defaultTargetPlatform == TargetPlatform.android
      ? null
      : super.barrierColor;

  @override
  Widget buildTransitions(BuildContext context, Animation<double> animation,
      Animation<double> secondaryAnimation, Widget child) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    if (defaultTargetPlatform != TargetPlatform.android) {
      return super
          .buildTransitions(context, animation, secondaryAnimation, child);
    }
    // A horizontal reveal keeps the actual source fixed under the book.
    // The stock Android transition scales the entire page down and exposes
    // a strip of the source above the paper as soon as the gesture starts.
    return SlideTransition(
      position:
          Tween(begin: Offset(_edge, 0), end: Offset.zero).animate(animation),
      child: FadeTransition(
        opacity: _edge == 0 ? animation : kAlwaysCompleteAnimation,
        child: child,
      ),
    );
  }

  double _edge = 0;
  NavigatorState? _dragNavigator;
  FocusNode? _focusBeforeDrag;

  @override
  void install() {
    super.install();
    if (defaultTargetPlatform == TargetPlatform.android) {
      _ReaderBack.instance.readers.add(this);
    }
  }

  @override
  void dispose() {
    if (defaultTargetPlatform == TargetPlatform.android) {
      _ReaderBack.instance.detach(this);
    }
    super.dispose();
  }

  double _startOffset = 0;

  bool get _canStart {
    if (!isCurrent) return false;
    if (_dragNavigator == null) return popGestureEnabled;
    // The animation during a cancelled swipe belongs to this reader, so a
    // second swipe may take over. A new overlay must still get first refusal.
    return controller!.isAnimating &&
        !isFirst &&
        !willHandlePopInternally &&
        popDisposition == RoutePopDisposition.pop;
  }

  void _start(PredictiveBackEvent event) {
    if (_dragNavigator != null) {
      _startOffset = _edge * (1 - controller!.value);
      _update(event);
      return;
    }
    _startOffset = 0;
    _edge = event.swipeEdge == SwipeEdge.left ? 1 : -1;
    _dragNavigator = navigator;
    _focusBeforeDrag = FocusManager.instance.primaryFocus;
    handleStartBackGesture(progress: 1 - event.progress);
  }

  void _update(PredictiveBackEvent event) {
    if (!isCurrent) return;
    final target = event.swipeEdge == SwipeEdge.left ? 1 : -1;
    final offset = _startOffset + (target - _startOffset) * event.progress;
    if (offset * _edge < 0) {
      _edge = offset.sign;
      changedInternalState();
    }
    handleUpdateBackGestureProgress(progress: 1 - offset.abs());
  }

  void _cancel() {
    if (!isActive) return;
    // Cover motion may be disabled (forward duration zero). Return from
    // exactly the current offset even if a dialog just covered this route.
    final position = controller!;
    position
        .animateTo(1, duration: _duration * (1 - position.value))
        .then((_) => _endDrag());
  }

  void _endDrag() {
    final nav = _dragNavigator;
    _dragNavigator = null;
    _edge = 0;
    if (nav != null && nav.mounted) nav.didStopUserGesture();
    // ModalRoute disables its whole focus scope during a gesture. A cancelled
    // swipe must leave hardware page keys on the reader, without stealing
    // focus back from a dialog that appeared in the meantime.
    final previous = _focusBeforeDrag;
    _focusBeforeDrag = null;
    if (previous != null && isCurrent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (isCurrent &&
            previous.context?.mounted == true &&
            previous.canRequestFocus &&
            !previous.hasFocus &&
            FocusManager.instance.primaryFocus is FocusScopeNode) {
          previous.requestFocus();
        }
      });
    }
  }

  // A normal pop reverses from the current value. Flutter's default
  // handleCommitBackGesture rewinds to 1 for its own scale-and-fade effect.
  void _commit() {
    if (!isCurrent ||
        willHandlePopInternally ||
        popDisposition != RoutePopDisposition.pop) {
      _cancel();
      return;
    }
    navigator!.pop();
  }

  // The reader owns readiness. A late frame can only reveal its own route.
  static void markReady(BuildContext context) {
    if (!context.mounted) return;
    // Do not subscribe the page (or its zoom viewport) to route changes.
    context.findAncestorWidgetOfExactType<_ReaderOpening>()?.onReady();
  }

  final Color? paper;
  final _ready = Completer<void>();
  void revealReader() {
    if (!_ready.isCompleted) _ready.complete();
  }

  final Widget? cover;

  @override
  Duration get transitionDuration => cover == null ? Duration.zero : _duration;

  @override
  Duration get reverseTransitionDuration {
    if (defaultTargetPlatform != TargetPlatform.android || paper == null) {
      return transitionDuration;
    }
    // A user can turn off only cover motion and still want a gentle return.
    return _duration;
  }

  @override
  bool didPop(T? result) {
    // The accessibility setting (including e-ink) may change while reading.
    final media =
        navigator?.context.getInheritedWidgetOfExactType<MediaQuery>();
    controller?.reverseDuration = media?.data.disableAnimations == true
        ? Duration.zero
        : reverseTransitionDuration;
    return super.didPop(result);
  }

  @override
  Widget buildContent(BuildContext context) {
    final content = ScaffoldMessenger(child: super.buildContent(context));
    final reader = defaultTargetPlatform == TargetPlatform.android
        ? ReaderBackEdges(child: content)
        : content;
    if (cover == null && paper == null) return reader;
    // Hero discovery briefly sets ModalRoute.animation to completed offstage.
    // Listen to the underlying controller so that pass cannot mount the reader.
    // Android animates a tagged cover in the shelf itself. There is no
    // overlay flight here, so the reader can prepare behind its paper from
    // the first frame. Other platforms retain the existing Hero transition.
    final inPlace = defaultTargetPlatform == TargetPlatform.android &&
        cover is Hero &&
        paper != null;
    return _ReaderOpening(
        animation: controller!.view,
        cover: inPlace ? null : cover,
        reader: reader,
        paper: paper,
        ready: _ready.future,
        onReady: revealReader);
  }
}

// Keep the observer across route disposal. Otherwise Flutter would deliver
// a late commit as an ordinary Back to a completely different page.
class _ReaderBack with WidgetsBindingObserver {
  _ReaderBack() {
    WidgetsBinding.instance.addObserver(this);
  }

  static final instance = _ReaderBack();
  final readers = <ReaderRoute<dynamic>>{};
  ReaderRoute<dynamic>? _active;

  @override
  bool handleStartBackGesture(PredictiveBackEvent event) {
    if (event.isButtonEvent || _active != null) return false;
    for (final route in readers) {
      if (!route._canStart) continue;
      final media =
          route.navigator?.context.getInheritedWidgetOfExactType<MediaQuery>();
      if (media?.data.disableAnimations == true) return false;
      _active = route;
      route._start(event);
      return true;
    }
    return false;
  }

  @override
  void handleUpdateBackGestureProgress(PredictiveBackEvent event) {
    _active?._update(event);
  }

  @override
  void handleCancelBackGesture() {
    _active?._cancel();
    _active = null;
  }

  @override
  void handleCommitBackGesture() {
    _active?._commit();
    _active = null;
  }

  void detach(ReaderRoute<dynamic> route) {
    readers.remove(route);
    if (_active == route) _active = null;
    if (route._dragNavigator != null) {
      route.completed.then((_) => route._endDrag());
    }
  }
}

class _ReaderOpening extends StatefulWidget {
  const _ReaderOpening({
    required this.animation,
    required this.cover,
    required this.reader,
    required this.paper,
    required this.ready,
    required this.onReady,
  });

  final Animation<double> animation;
  final Widget? cover;
  final Color? paper;
  final Future<void> ready;
  final VoidCallback onReady;
  final Widget reader;

  @override
  State<_ReaderOpening> createState() => _ReaderOpeningState();
}

class _ReaderOpeningState extends State<_ReaderOpening> {
  late bool opened;
  bool revealed = false;
  Timer? _fallback;

  void _mountedReader() {
    if (widget.paper == null) {
      revealed = true;
      return;
    }
    // A failed renderer must not leave the reader permanently covered.
    _fallback = Timer(const Duration(seconds: 8), _reveal);
    widget.ready.then((_) {
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
      WidgetsBinding.instance.scheduleFrame();
    });
  }

  void _reveal() {
    _fallback?.cancel();
    if (mounted && !revealed) setState(() => revealed = true);
  }

  @override
  void initState() {
    super.initState();
    opened = widget.cover == null || widget.animation.isCompleted;
    if (opened) _mountedReader();
    widget.animation.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (!opened && status == AnimationStatus.completed) {
      setState(() => opened = true);
      _mountedReader();
    }
  }

  @override
  void dispose() {
    _fallback?.cancel();
    widget.animation.removeStatusListener(_onStatus);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(fit: StackFit.expand, children: [
      if (opened) widget.reader,
      if (!revealed)
        ColoredBox(
          key: const ValueKey('reader-opening-paper'),
          color: widget.paper ?? Theme.of(context).colorScheme.surface,
          child: Center(
            child: widget.cover == null
                ? null
                : FractionallySizedBox(
                    heightFactor: .68,
                    child: AspectRatio(aspectRatio: 2 / 3, child: widget.cover),
                  ),
          ),
        ),
    ]);
  }
}
