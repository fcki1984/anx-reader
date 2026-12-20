import 'dart:async';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:flutter/foundation.dart';

enum TtsStateEnum { playing, stopped, paused, continued }

abstract class BaseTts {
  VoidCallback? onEnded;
  VoidCallback? onFailed;
  VoidCallback? onInterrupted;

  /// Engines are cached across readers. Drop closures that retain the route.
  void detachReader() {
    onEnded = null;
    onFailed = null;
    onInterrupted = null;
  }

  /// A settings audition is independent of the book and its utterance loop.
  Future<void> speakSample(String text, String? voice);
  Future<void> cancelSample();

  double get volume;
  set volume(double volume);

  double get pitch;
  set pitch(double pitch);

  double get rate;
  set rate(double rate);

  ValueNotifier<TtsStateEnum> get ttsStateNotifier;
  void updateTtsState(TtsStateEnum newState);

  Future<void> init(
      Function getCurrentText, Function getNextText, Function getPrevText);

  Future<void> speak({String? content});

  /// Speak a short selection without changing the reader's playback state.
  Future<void> speakPreview(String content, {String? bookHash});

  Future<dynamic> stop();

  Future<void> pause();

  Future<void> resume();

  Future<void> prev();

  Future<void> next();

  Future<void> restart();

  Future<void> dispose();

  bool get isPlaying;

  String? get currentVoiceText;

  Future<List<TtsVoice>> getVoices();
}
