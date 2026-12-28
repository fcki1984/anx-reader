import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/online_tts.dart';
import 'package:anx_reader/service/tts/android_media_session.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';

class TtsHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler, WidgetsBindingObserver {
  static final _instance = TtsHandler._internal();
  factory TtsHandler() => _instance;
  TtsHandler._internal()
      : _currentEngine = (() => TtsFactory().current),
        _activate = ((active) async =>
            (await AudioSession.instance).setActive(active)) {
    timer = NarrationTimer(_expire);
    _initAudioSession();
    WidgetsBinding.instance.addObserver(this);
  }

  @visibleForTesting
  TtsHandler.forTesting({
    required BaseTts Function() currentEngine,
    required Future<bool> Function(bool) activate,
    DateTime Function()? now,
  })  : _currentEngine = currentEngine,
        _activate = activate {
    timer = NarrationTimer(_expire, now: now);
  }

  final BaseTts Function() _currentEngine;
  final Future<bool> Function(bool) _activate;
  final ttsStateNotifier = ValueNotifier(TtsStateEnum.stopped);
  late final NarrationTimer timer;
  BaseTts? _engine, _sample;
  BaseTts get tts => _engine ?? _currentEngine();
  TtsService get activeService {
    final engine = tts;
    return engine is OnlineTts
        ? engine.backend.service as TtsService
        : TtsService.system;
  }

  bool get isPlaying => ttsStateNotifier.value == TtsStateEnum.playing;
  bool _wasPlaying = false;
  int _control = 0;
  int _audition = 0;
  bool _reviewingDestination = false;
  Narration? _book;
  Future<void> _focusCommands = Future.value();
  Object? _focusOwner;
  bool _hasFocus = false;

  /// Serialize native focus requests. A late release must never revoke focus
  /// from an active successor (including a settings audition).
  Future<bool> _focus(Object? owner) {
    _focusOwner = owner;
    final request = _focusCommands.then((_) async {
      if (!identical(owner, _focusOwner)) return false;
      final active = owner != null;
      if (_hasFocus != active) {
        if (!await _activate(active)) return false;
        _hasFocus = active;
      }
      return identical(owner, _focusOwner);
    });
    _focusCommands = request.then<void>((_) {}, onError: (Object _) {});
    return request;
  }

  Future<void> _release() async {
    if (_sample == null) await _focus(null);
  }

  Future<void> open(Narration book, {bool restart = false}) async {
    if (!restart && identical(_book?.owner, book.owner)) return;
    final pending = stop();
    _book = book;
    final control = _control;
    await pending;
    if (control == _control && _book == book) await play();
  }

  Future<void> close(Object owner) {
    if (!identical(_book?.owner, owner)) return Future.value();
    final stopping = _stop();
    _book = null;
    return stopping;
  }

  Future<void> switchTtsType(String serviceId) async {
    final active = _engine != null;
    if (CloudTtsProvider.currentId == serviceId &&
        (!active || tts == _currentEngine())) {
      if (CloudTtsProvider.scope != null) {
        await CloudTtsProvider.select(serviceId);
      }
      return;
    }
    final sample = _cancelSample();
    ++_control;
    _engine?.detachReader();
    final pending = _engine?.stop();
    _wasPlaying = false;
    if (CloudTtsProvider.scope != null) {
      await CloudTtsProvider.select(serviceId);
    } else {
      Prefs().ttsService = serviceId;
    }
    if (active) {
      _engine = _currentEngine();
      _state(TtsStateEnum.paused);
    }
    await _release();
    await sample;
    await pending;
  }

  Future<void> _cancelSample() async {
    ++_audition;
    final old = _sample;
    _sample = null;
    await old?.cancelSample();
  }

  Future<void> preview(String text, String? voice) async {
    if (text.trim().isEmpty) return;
    final old = _cancelSample();
    final id = _audition;
    final engine = _sample = _currentEngine();
    ++_control;
    _wasPlaying = false;
    final pending = _engine?.stop();
    if (_engine != null) _state(TtsStateEnum.paused);
    try {
      await old;
      await pending;
      if (_audition != id) return;
      final active = await _focus(engine);
      if (!active || _audition != id) return;
      await engine.speakSample(text, voice);
    } catch (_) {
      if (_audition == id) rethrow;
    } finally {
      if (_audition == id) {
        _sample = null;
        await _release();
      }
    }
  }

  Future<void> _initAudioSession() async {
    final session = await AudioSession.instance;

    final allowMix = Prefs().allowMixWithOtherAudio;

    await session.configure(AudioSessionConfiguration(
      avAudioSessionCategory: AVAudioSessionCategory.playback,
      avAudioSessionCategoryOptions: allowMix
          ? AVAudioSessionCategoryOptions.mixWithOthers
          : AVAudioSessionCategoryOptions.none,
      avAudioSessionMode: AVAudioSessionMode.spokenAudio,
      androidAudioAttributes: const AndroidAudioAttributes(
        contentType: AndroidAudioContentType.speech,
        usage: AndroidAudioUsage.media,
      ),
    ));
    session.interruptionEventStream.listen((event) {
      // Only resume a session that was active when the interruption began.
      // Headphone disconnects, manual pauses and stops must stay paused.
      if (event.begin) {
        if (isPlaying && event.type != AudioInterruptionType.duck) {
          _wasPlaying = event.type == AudioInterruptionType.pause;
          pauseForInterruption();
        }
      } else {
        final resume = _wasPlaying &&
            event.type != AudioInterruptionType.unknown &&
            ttsStateNotifier.value == TtsStateEnum.paused;
        _wasPlaying = false;
        if (resume) play();
      }
    });
    session.becomingNoisyEventStream.listen((_) {
      if (isPlaying) pause();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    timer.refresh();
    if (AnxPlatform.isAndroid &&
        state == AppLifecycleState.paused &&
        playbackState.value.playing) {
      unawaited(_checkPlayback(_control));
    }
  }

  Future<bool> _checkPlayback(int control) async {
    bool current() => control == _control && playbackState.value.playing;
    if (await AndroidMediaSession.waitForPlayback(current)) return true;
    if (current()) {
      await pause();
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted && !playbackState.value.playing) {
        AnxToast.show(L10n.of(context).ttsMediaUnavailable);
      }
    }
    return false;
  }

  void _state(TtsStateEnum state) {
    final playing = state == TtsStateEnum.playing;
    final stopped = state == TtsStateEnum.stopped;
    playbackState.add(playbackState.value.copyWith(
      controls: stopped
          ? []
          : [
              MediaControl.skipToPrevious,
              playing ? MediaControl.pause : MediaControl.play,
              MediaControl.stop,
              MediaControl.skipToNext,
            ],
      processingState:
          stopped ? AudioProcessingState.idle : AudioProcessingState.ready,
      playing: playing,
      queueIndex: !stopped && queue.value.isNotEmpty ? 0 : null,
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
    ));
    ttsStateNotifier.value = state;
  }

  @override
  Future<void> play() => _play();

  Future<void> speakPreview(String text, {String? bookHash}) async {
    if (text.trim().isEmpty) return;
    if (CloudTtsProvider.needsReview && !await _reviewDestination()) return;
    // A selection is a new request. The paused book can still own an older
    // transport after a voice or instruction update.
    await _currentEngine().speakPreview(text, bookHash: bookHash);
  }

  Future<bool> _reviewDestination() async {
    final context = navigatorKey.currentContext;
    if (context == null || _reviewingDestination) return false;
    _reviewingDestination = true;
    final scope = CloudTtsProvider.scope;
    var control = _control;
    bool current() => control == _control && scope == CloudTtsProvider.scope;
    final target = CloudTtsProvider.destination;
    try {
      final t = L10n.of(context);
      final chosen = await showDialog<String>(
        context: context,
        builder: (dialog) => AlertDialog(
          scrollable: true,
          title: Text(t.settingsNarrate),
          content: Text('${t.ttsReviewDestination}\n\n$target'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: Text(t.commonCancel)),
            TextButton(
                onPressed: () => Navigator.pop(dialog, 'system'),
                child: Text(t.ttsTypeSystem)),
            FilledButton(
                onPressed: () => Navigator.pop(dialog, 'cloud'),
                child: Text(t.cloudServicesTitle)),
          ],
        ),
      );
      if (chosen == null || !current() || !CloudTtsProvider.needsReview) {
        return false;
      }
      // Discard any paused transport bound to the old destination. The
      // reader cursor remains on the same sentence for the new engine.
      final change = switchTtsType(chosen);
      control = _control;
      await change;
      return current() && CloudTtsProvider.currentId == chosen;
    } finally {
      _reviewingDestination = false;
    }
  }

  Future<void> _play({ReadPassage? move}) async {
    final book = _book;
    if (book == null || (isPlaying && move == null)) return;
    if (CloudTtsProvider.needsReview && !await _reviewDestination()) {
      return;
    }
    final control = ++_control;
    final engine = _engine ??= _currentEngine();
    bool current() => control == _control && _book == book;
    final sample = _cancelSample();
    final stopping = move == null ? null : engine.stop();

    ttsStateNotifier.value = TtsStateEnum.playing;
    try {
      final turn = move == null ? Future<String?>.value() : book.move(move);
      final (_, _, text) =
          await (sample, stopping ?? Future<void>.value(), turn).wait;
      if (text != null && text.trim().isEmpty) {
        if (current()) await pause();
        return;
      }
      timer.refresh();
      if (!current()) return;
      if (!await _focus(engine)) {
        if (current()) await pause();
        return;
      }
      if (!current()) return;
      Future<String> next() => book.move(book.next);
      Future<String> prev() => book.move(book.previous);
      if (engine is OnlineTts) {
        await engine.init(book.current, next, prev,
            book: book, seeking: move != null);
      } else {
        await engine.init(book.current, next, prev);
      }
      if (!current()) return;
      engine.onEnded = () {
        if (current()) unawaited(stop());
      };
      engine.onFailed = () {
        if (current()) unawaited(_stop(clear: false));
      };
      engine.onInterrupted = () {
        if (current()) unawaited(pauseForInterruption());
      };
      final title = book.chapter();
      final item = MediaItem(
        id: title,
        title: title,
        album: book.book.title,
        artist: book.book.author,
        duration: const Duration(milliseconds: -1),
        artUri: Uri.tryParse('file://${book.book.coverFullPath}'),
      );
      queue.add([item]);
      mediaItem.add(item);
      _state(TtsStateEnum.playing);
      if (AnxPlatform.isAndroid && !await _checkPlayback(control)) return;
      timer.refresh();
      if (!current()) return;
      if (engine.ttsStateNotifier.value == TtsStateEnum.paused) {
        await engine.resume();
      } else {
        await engine.speak();
      }
    } catch (error) {
      if (current()) {
        debugPrint('Narration interrupted: ${error.runtimeType}');
        await _stop(clear: false);
      }
    }
  }

  @override
  Future<void> pause() {
    _wasPlaying = false;
    return pauseForInterruption();
  }

  Future<void> pauseForInterruption() async {
    final engine = _engine;
    if (engine == null || _sample != null) return;
    ++_control;
    _state(TtsStateEnum.paused);
    final pending = engine.pause();
    // Android delivers regain on the existing focus request. A manual pause
    // or a permanent loss instead releases ownership immediately.
    if (!_wasPlaying) await _release();
    await pending;
  }

  void _expire() => unawaited(stop());

  @override
  Future<void> stop() => _stop();

  Future<void> _stop({bool clear = true}) async {
    ++_control;
    _wasPlaying = false;
    timer.setMinutes(0);
    final engine = _engine;
    engine?.detachReader();
    _engine = null;
    _state(TtsStateEnum.stopped);
    final pending = engine == _sample ? null : engine?.stop();
    if (clear) _book?.reset();
    await _release();
    await pending;
  }

  @override
  Future<void> skipToNext() => playNext();
  @override
  Future<void> skipToPrevious() => playPrevious();
  Future<void> playPrevious() => _play(move: _book?.previous);
  Future<void> playNext() => _play(move: _book?.next);
  Future<void> playPreviousSection() => _play(move: _book?.previousSection);
  Future<void> playNextSection() => _play(move: _book?.nextSection);

  set volume(double volume) {
    tts.volume = volume;
  }

  double get volume => tts.volume;

  bool get supportsPitch => switch (tts) {
        OnlineTts engine => engine.supportsPitch,
        _ => true,
      };

  bool get supportsRate => switch (tts) {
        OnlineTts engine => engine.supportsRate,
        _ => true,
      };

  double get minimumRate => switch (tts) {
        OnlineTts engine => engine.minimumRate,
        _ => 0,
      };

  set pitch(double pitch) {
    tts.pitch = pitch;
  }

  double get pitch => tts.pitch;

  set rate(double rate) {
    final engine = tts;
    // Both reader sliders go through the handler. A direct engine adjustment
    // remains temporary and must not publish the service default as a choice.
    if (engine case OnlineTts(backend: CloudTtsProvider cloud)) {
      if (!cloud.current) return;
      Prefs().ttsRate = rate;
    }
    engine.rate = rate;
  }

  double get rate => tts.rate;
}
