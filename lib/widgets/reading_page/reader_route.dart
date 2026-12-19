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
  });

  final Widget? cover;

  @override
  Duration get transitionDuration =>
      cover == null ? Duration.zero : const Duration(milliseconds: 180);

  @override
  Duration get reverseTransitionDuration => transitionDuration;

  @override
  Widget buildContent(BuildContext context) {
    final reader = ScaffoldMessenger(child: super.buildContent(context));
    if (cover == null) return reader;
    // Hero discovery briefly sets ModalRoute.animation to completed offstage.
    // Listen to the underlying controller so that pass cannot mount the reader.
    return _ReaderOpening(
        animation: controller!.view, cover: cover!, reader: reader);
  }
}

class _ReaderOpening extends StatefulWidget {
  const _ReaderOpening({
    required this.animation,
    required this.cover,
    required this.reader,
  });

  final Animation<double> animation;
  final Widget cover;
  final Widget reader;

  @override
  State<_ReaderOpening> createState() => _ReaderOpeningState();
}

class _ReaderOpeningState extends State<_ReaderOpening> {
  late bool opened;

  @override
  void initState() {
    super.initState();
    opened = widget.animation.isCompleted;
    widget.animation.addStatusListener(_onStatus);
  }

  void _onStatus(AnimationStatus status) {
    if (!opened && status == AnimationStatus.completed) {
      setState(() => opened = true);
    }
  }

  @override
  void dispose() {
    widget.animation.removeStatusListener(_onStatus);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (opened) return widget.reader;
    return ColoredBox(
      color: Theme.of(context).colorScheme.surface,
      child: Center(
        child: FractionallySizedBox(
          heightFactor: .68,
          child: AspectRatio(aspectRatio: 2 / 3, child: widget.cover),
        ),
      ),
    );
  }
}
