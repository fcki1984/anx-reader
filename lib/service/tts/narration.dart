import 'dart:async';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:flutter/foundation.dart';

typedef ReadPassage = Future<String> Function();

/// Belongs to one reader route, even when two routes open the same book.
/// Keep the spoken cursor here so replacing a synthesizer never has to guess
/// the current sentence from the first visible line or the prefetch queue.
class Narration {
  Narration({
    required this.owner,
    required this.locate,
    required this.next,
    required this.previous,
    required this.collect,
    required this.highlight,
    required this.clear,
    required this.book,
    required this.chapter,
    this.nextSection,
    this.previousSection,
  });

  final Object owner;
  final Book book;
  final String Function() chapter;
  final ReadPassage locate, next, previous;
  final ReadPassage? nextSection, previousSection;
  final Future<List<TtsSentence>> Function(int count) collect;
  final Future<void> Function(String location) highlight;
  final VoidCallback clear;
  String? _current;
  Future<String>? _pending;
  int _generation = 0;

  Future<String> current() async {
    final generation = _generation;
    if (_pending case final pending?) await pending;
    if (generation != _generation) return '';
    return _current ?? move(locate);
  }

  /// Serialize turns on this reader only. Reaching either boundary leaves the
  /// last valid position available for resume or an arrow in the other direction.
  Future<String> move(ReadPassage read) {
    final generation = _generation;
    final previous = _pending;
    late final Future<String> result;
    result = Future.microtask(() async {
      try {
        if (previous != null) await previous;
        if (_generation != generation) return '';
        final text = await read();
        if (_generation != generation) return '';
        if (text.trim().isNotEmpty) _current = text;
        return text;
      } finally {
        if (identical(_pending, result)) _pending = null;
      }
    });
    return _pending = result;
  }

  void reset() {
    if (_current == null && _pending == null) return;
    _generation++;
    _pending = null;
    _current = null;
    clear();
  }
}

/// One absolute deadline. There is no timer owned by the bottom sheet.
class NarrationTimer extends ValueNotifier<int> {
  NarrationTimer(this.onExpire, {DateTime Function()? now})
      : _now = now ?? DateTime.now,
        super(0);

  final VoidCallback onExpire;
  final DateTime Function() _now;
  DateTime? _deadline;
  Timer? _timer;
  int _generation = 0;

  void setMinutes(int minutes) {
    _generation++;
    _timer?.cancel();
    _deadline = minutes <= 0
        ? null
        : _now().add(Duration(minutes: minutes.clamp(1, 60)));
    refresh();
  }

  void refresh() {
    _timer?.cancel();
    final deadline = _deadline;
    if (deadline == null) {
      value = 0;
      return;
    }
    final left = deadline.difference(_now()).inMicroseconds;
    if (left <= 0) {
      _deadline = null;
      value = 0;
      onExpire();
      return;
    }
    const minute = Duration.microsecondsPerMinute;
    final generation = _generation;
    _timer = Timer(Duration(microseconds: (left - 1) % minute + 1), () {
      if (_generation == generation) refresh();
    });
    value = ((left + minute - 1) ~/ minute).clamp(0, 60);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }
}
