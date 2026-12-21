import 'dart:async';

import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:flutter/widgets.dart';

/// Android can suspend the book's renderer while a media service continues
/// playing. Keep a window of text/CFIs in Dart for both voices. This is
/// independent of the much smaller online synthesis buffer.
class EpubNarration {
  EpubNarration({required this.collect, required this.highlight});

  static const windowSize = 128;
  final Future<List<TtsSentence>> Function(int count) collect;
  final Future<void> Function(String cfi, bool visible) highlight;

  List<TtsSentence> _window = const [];
  int _position = 0;
  int _generation = 0;
  AppLifecycleListener? _listener;
  bool _hidden = false;
  bool _loading = false;
  bool _pendingFollow = false;

  String? get currentCfi => _window.isEmpty ? null : _window[_position].cfi;

  List<TtsSentence>? peek(int count, bool includeCurrent, int offset) {
    if (_loading) return const [];
    if (_window.isEmpty) return null;
    final start = _position + (includeCurrent ? 0 : offset);
    return _window.skip(start).take(count).toList();
  }

  Future<String> start(Future<String> Function() locate) async {
    final generation = ++_generation;
    _loading = true;
    final String text;
    final List<TtsSentence> passages;
    try {
      text = await locate();
      if (generation != _generation) return '';
      // At a boundary the previous window and its hidden cursor remain valid.
      if (text.isEmpty) return '';
      _window = const [];
      _position = 0;
      passages = await collect(windowSize);
      if (generation != _generation ||
          passages.isEmpty ||
          passages.first.text != text ||
          passages.any((part) => part.cfi == null)) {
        return text;
      }
      _window = passages;
      _hidden =
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed;
      _listener ??= AppLifecycleListener(onStateChange: (state) {
        _hidden = state != AppLifecycleState.resumed;
        if (!_hidden) _follow();
      });
      return text;
    } finally {
      if (generation == _generation) {
        _loading = false;
        if (_pendingFollow) {
          _pendingFollow = false;
          _follow();
        }
      }
    }
  }

  void _follow() {
    // Highlighting a CFI also moves Foliate's iterator. A resume between
    // advancing it and reading the new window must not seek back one sentence.
    if (_loading) {
      _pendingFollow = true;
      return;
    }
    final cfi = currentCfi;
    if (cfi == null || _hidden) return;
    // Rendering is best effort. A slow highlight must never become part of
    // audio completion, nor may queued callbacks rewind playback on resume.
    unawaited(highlight(cfi, true).catchError((Object _) {}));
  }

  Future<String> step(int direction, Future<String> Function() advance) async {
    final index = _position + direction;
    if (index >= 0 && index < _window.length) {
      _position = index;
      _follow();
      return _window[index].text;
    }

    // Only at a window/section boundary do we need the live iterator again.
    final generation = _generation;
    final cfi = currentCfi;
    if (cfi != null) {
      await highlight(cfi, false);
      if (generation != _generation) return '';
    }
    return start(advance);
  }

  void clear() {
    _generation++;
    _listener?.dispose();
    _listener = null;
    _loading = false;
    _pendingFollow = false;
    _window = const [];
    _position = 0;
  }
}
