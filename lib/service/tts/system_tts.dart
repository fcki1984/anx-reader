import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';

class SystemTts extends BaseTts {
  static final SystemTts _instance = SystemTts._internal();

  factory SystemTts() {
    return _instance;
  }

  SystemTts._internal()
      : isAndroid = AnxPlatform.isAndroid,
        isLinux = AnxPlatform.isLinux;

  @visibleForTesting
  SystemTts.androidForTesting()
      : isAndroid = true,
        isLinux = false;

  final FlutterTts flutterTts = FlutterTts();

  String? _currentVoiceText;
  // Keep an in-flight turn when pause arrives between two utterances.
  Future<String>? _pending;
  int _playback = 0;
  bool _speaking = false;
  int? _sample;
  bool _temporaryVoice = false;

  bool restarting = false;

  late Function getHereFunction;
  late Function getNextTextFunction;
  late Function getPrevTextFunction;

  @override
  final ValueNotifier<TtsStateEnum> ttsStateNotifier =
      ValueNotifier<TtsStateEnum>(TtsStateEnum.stopped);

  @override
  void updateTtsState(TtsStateEnum newState) {
    ttsStateNotifier.value = newState;
  }

  final bool isAndroid;
  final bool isLinux;

  @override
  double get volume => Prefs().ttsVolume;

  @override
  set volume(double volume) {
    Prefs().ttsVolume = volume;
    restart();
  }

  @override
  double get pitch => Prefs().ttsPitch;

  @override
  set pitch(double pitch) {
    Prefs().ttsPitch = pitch;
    restart();
  }

  @override
  double get rate => Prefs().ttsRate;

  @override
  set rate(double rate) {
    Prefs().ttsRate = rate;
    restart();
  }

  @override
  bool get isPlaying => ttsStateNotifier.value == TtsStateEnum.playing;

  @override
  String? get currentVoiceText => _currentVoiceText;

  @override
  Future<void> init(Function getCurrentText, Function getNextText,
      Function getPrevText) async {
    getHereFunction = getCurrentText;
    getNextTextFunction = getNextText;
    getPrevTextFunction = getPrevText;

    if (isLinux) {
      return;
    }

    flutterTts.setStartHandler(() => _speaking = isPlaying);
    flutterTts.setErrorHandler((_) => _interrupted());
    flutterTts.setCancelHandler(() {
      if (_speaking) _interrupted();
    });
  }

  void _interrupted() {
    if (_sample != null) {
      unawaited(cancelSample());
      return;
    }
    if (!isPlaying) return;
    // The Android plugin does not complete the speak Future on a native
    // error/cancellation. stop() releases it, keeping this passage for retry.
    onInterrupted?.call();
  }

  Future<String> _passage(Function fetch) async =>
      (await fetch())?.toString() ?? '';

  Future<void> setAwaitOptions() async {
    await flutterTts.awaitSpeakCompletion(true);
    // flutter_tts returns immediately in QUEUE_ADD mode, even with
    // awaitSpeakCompletion enabled. Only QUEUE_FLUSH reports actual completion.
    if (isAndroid) await flutterTts.setQueueMode(0);
  }

  /// Apply the voice by shortName
  Future<void> _applyVoice(String? voiceShortName) async {
    if (voiceShortName == null || voiceShortName.isEmpty) {
      if (_temporaryVoice) {
        await _ignoreMissingPlugin(() => flutterTts.clearVoice());
        _temporaryVoice = false;
      }
      return;
    }

    final run = _playback;
    try {
      final voices = await flutterTts.getVoices;
      if (run != _playback) return;
      if (voices is List) {
        for (var voice in voices) {
          final map = Map<String, dynamic>.from(voice);
          if (map['name'] == voiceShortName) {
            // flutter_tts setVoice expects a Map with 'name' and 'locale'
            await flutterTts.setVoice({
              'name': map['name'],
              'locale': map['locale'],
            });
            return;
          }
        }
      }
    } catch (e) {
      // Fallback: try to set voice directly (some platforms support this)
      // Ignore errors if voice not found
    }
  }

  @override
  Future<void> speakSample(String text, String? voice) async {
    if (isLinux || text.trim().isEmpty) return;
    final run = _sample = ++_playback;
    flutterTts.setErrorHandler((_) => _interrupted());
    try {
      await setAwaitOptions();
      await flutterTts.setVolume(volume);
      await flutterTts.setSpeechRate(rate);
      await flutterTts.setPitch(pitch);
      if (run != _playback) return;
      final selected = SystemTtsProvider().getSelectedVoice();
      if (voice != null && voice.isNotEmpty && voice != selected) {
        _temporaryVoice = true;
      }
      await _applyVoice(voice ?? selected);
      if (run != _playback) return;
      await flutterTts.speak(text);
    } finally {
      if (_sample == run) _sample = null;
    }
  }

  @override
  Future<void> cancelSample() async {
    if (_sample == null) return;
    ++_playback;
    _sample = null;
    await _ignoreMissingPlugin(() => flutterTts.stop());
  }

  @override
  Future<void> speakPreview(String content, {String? bookHash}) async {
    // The system engine is shared by audiobook playback. Keep selection
    // pronunciation from stopping or replacing an active/paused book utterance.
    if (ttsStateNotifier.value != TtsStateEnum.stopped ||
        _sample != null ||
        isLinux ||
        content.trim().isEmpty) {
      return;
    }
    // FlutterTts uses one shared channel. Constructing another instance
    // replaces the callbacks for the next book playback.
    final run = ++_playback;
    await setAwaitOptions();
    await flutterTts.setVolume(volume);
    await flutterTts.setSpeechRate(rate);
    await flutterTts.setPitch(pitch);
    if (run != _playback) return;
    await _applyVoice(SystemTtsProvider().getSelectedVoice());
    if (run == _playback) await flutterTts.speak(content);
  }

  @override
  Future<void> speak({String? content}) async {
    if (isLinux) {
      onFailed?.call();
      return;
    }
    final run = ++_playback;
    updateTtsState(TtsStateEnum.playing);
    try {
      await setAwaitOptions();
      await flutterTts.setVolume(volume);
      await flutterTts.setSpeechRate(rate);
      await flutterTts.setPitch(pitch);
      if (run != _playback) return;
      await _applyVoice(SystemTtsProvider().getSelectedVoice());
      if (run != _playback) return;

      // Both EPUB and PDF return the text they just highlighted. Advance only
      // after the matching utterance has actually finished.
      _currentVoiceText = content ?? _currentVoiceText;
      if (_currentVoiceText == null && _pending == null) {
        _pending = _passage(getHereFunction).then((first) {
          if (first.trim().isNotEmpty || run != _playback) return first;
          return _passage(getNextTextFunction);
        });
      }
      while (run == _playback && isPlaying) {
        final text = _currentVoiceText ?? await _pending!;
        if (run != _playback) return;
        _pending = null;
        if (text.trim().isEmpty) {
          _currentVoiceText = null;
          updateTtsState(TtsStateEnum.stopped);
          onEnded?.call();
          return;
        }
        _currentVoiceText = text;
        final result = await flutterTts.speak(text);
        if (run != _playback || !isPlaying) return;
        _speaking = false;
        if (result == 0) {
          _interrupted();
          return;
        }
        _currentVoiceText = null;
        _pending = _passage(getNextTextFunction);
      }
    } catch (error) {
      if (run != _playback) return;
      _pending = null;
      debugPrint('System narration interrupted: ${error.runtimeType}');
      _interrupted();
    }
  }

  @override
  Future<dynamic> stop() async {
    ++_playback;
    _speaking = false;
    _pending = null;
    _currentVoiceText = null;
    updateTtsState(TtsStateEnum.stopped);
    if (!isLinux) return _ignoreMissingPlugin(() => flutterTts.stop());
  }

  @override
  Future<void> pause() async {
    ++_playback;
    _speaking = false;
    updateTtsState(TtsStateEnum.paused);
    if (!isLinux) await _ignoreMissingPlugin(() => flutterTts.stop());
  }

  @override
  Future<void> resume() => speak(content: _currentVoiceText);

  Future<void> _move(Function fetch) async {
    if (restarting) return;
    restarting = true;
    try {
      final stopping = stop();
      final run = _playback;
      await stopping;
      if (run != _playback) return;
      final text = await fetch();
      if (run != _playback) return;
      unawaited(speak(content: text));
    } finally {
      restarting = false;
    }
  }

  @override
  Future<void> prev() => _move(getPrevTextFunction);

  @override
  Future<void> next() => _move(getNextTextFunction);

  @override
  Future<void> restart() async {
    if (!isPlaying) return;
    final text = _currentVoiceText;
    await _move(() => text);
  }

  @override
  Future<List<TtsVoice>> getVoices() async {
    if (isLinux) {
      return [];
    }
    try {
      dynamic voices = await flutterTts.getVoices;
      if (voices is List) {
        return voices.map((e) {
          final map = Map<String, dynamic>.from(e);
          return TtsVoice(
              shortName: map['name'] ?? '',
              name: map['name'] ?? '',
              locale: map['locale']?.replaceAll('_', '-') ?? '',
              gender: map['gender']?.toString().toLowerCase() ?? '',
              rawData: map);
        }).toList();
      }
      return [];
    } catch (e) {
      return [];
    }
  }

  @override
  void detachReader() {
    super.detachReader();
    getHereFunction = getNextTextFunction = getPrevTextFunction = () => '';
  }

  @override
  Future<void> dispose() async {
    await stop();
  }

  Future<T?> _ignoreMissingPlugin<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on MissingPluginException {
      return null;
    }
  }
}
