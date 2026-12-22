import 'dart:async';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:flutter/cupertino.dart';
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

/// Only a lightweight cover participates in the transition. Mounting a
/// platform view during a Hero flight can move or recreate the native view.
class ReaderRoute<T> extends CupertinoPageRoute<T> {
  ReaderRoute({
    required super.builder,
    required this.cover,
    this.paper,
  });

  // Only EPUB signals restored content. PDF and comic have their own loaders.
  final Color? paper;
  final _ready = Completer<void>();
  void revealReader() {
    if (!_ready.isCompleted) _ready.complete();
  }

  final Widget? cover;

  @override
  Duration get transitionDuration =>
      cover == null ? Duration.zero : const Duration(milliseconds: 180);

  @override
  Duration get reverseTransitionDuration => transitionDuration;

  @override
  Widget buildContent(BuildContext context) {
    final reader = ScaffoldMessenger(child: super.buildContent(context));
    if (cover == null && paper == null) return reader;
    // Hero discovery briefly sets ModalRoute.animation to completed offstage.
    // Listen to the underlying controller so that pass cannot mount the reader.
    return _ReaderOpening(
        animation: controller!.view,
        cover: cover,
        reader: reader,
        paper: paper,
        ready: _ready.future);
  }
}

class _ReaderOpening extends StatefulWidget {
  const _ReaderOpening({
    required this.animation,
    required this.cover,
    required this.reader,
    required this.paper,
    required this.ready,
  });

  final Animation<double> animation;
  final Widget? cover;
  final Color? paper;
  final Future<void> ready;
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
