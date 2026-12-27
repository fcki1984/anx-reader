import 'dart:async';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';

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
    return _readerFade(this, context, animation, secondaryAnimation, child);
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
    final reader = ScaffoldMessenger(child: super.buildContent(context));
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
