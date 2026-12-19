import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/tts/android_media_session.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/tts_factory.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/widgets.dart';

class TtsHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler, WidgetsBindingObserver {
  final TtsFactory _ttsFactory = TtsFactory();

  static final TtsHandler _instance = TtsHandler._internal();

  factory TtsHandler() {
    return _instance;
  }

  TtsHandler._internal() {
    _initAudioSession();
    if (AnxPlatform.isAndroid) WidgetsBinding.instance.addObserver(this);
  }

  BaseTts get tts => _ttsFactory.current;

  bool _wasPlaying = false;
  int _control = 0;
  Function? _getCurrentText;
  Function? _getNextText;
  Function? _getPrevText;

  Future<void> init(Function getCurrentText, Function getNextText,
      Function getPrevText) async {
    _getCurrentText = getCurrentText;
    _getNextText = getNextText;
    _getPrevText = getPrevText;
    await tts.init(getCurrentText, getNextText, getPrevText);
  }

  Future<void> switchTtsType(String serviceId) async {
    if (Prefs().ttsService != serviceId && _getCurrentText != null) {
      await stop();
    }
    await _ttsFactory.switchTtsType(serviceId);
    if (_getCurrentText != null &&
        _getNextText != null &&
        _getPrevText != null) {
      await tts.init(_getCurrentText!, _getNextText!, _getPrevText!);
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
        if (tts.isPlaying && event.type != AudioInterruptionType.duck) {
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
      if (tts.isPlaying) pause();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused && playbackState.value.playing) {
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

  @override
  Future<void> play() => _play();

  Future<void> _play({Future<void> Function()? move}) async {
    if (_getCurrentText == null || (tts.isPlaying && move == null)) return;
    final control = ++_control;
    final session = await AudioSession.instance;
    final active = await session.setActive(true);
    // Media keys and transient focus restoration can race a user action.
    if (control != _control) return;
    if (!active) {
      await pauseForInterruption();
      return;
    }

    final activeReader = ActiveReaderRegistry.current;
    final epubState = epubPlayerKey.currentState;
    final currentBook = activeReader?.book ?? epubState?.book;
    final currentChapterTitle =
        activeReader?.chapterTitle ?? epubState?.chapterTitle ?? '';

    if (currentBook != null) {
      final item = MediaItem(
        id: currentChapterTitle,
        title: currentChapterTitle,
        album: currentBook.title,
        artist: currentBook.author,
        // Use -1 to tell system not to render a progress bar.
        duration: const Duration(milliseconds: -1),
        artUri: Uri.tryParse('file://${currentBook.coverFullPath}'),
      );

      // Ensure system receives queue + active index for control center metadata.
      queue.add([item]);
      mediaItem.add(item);
    }
    playbackState.add(playbackState.value.copyWith(
      controls: [
        MediaControl.skipToPrevious,
        MediaControl.pause,
        MediaControl.stop,
        MediaControl.skipToNext,
      ],
      processingState: AudioProcessingState.ready,
      playing: true,
      queueIndex: 0,
      updatePosition: Duration.zero,
      bufferedPosition: Duration.zero,
    ));
    if (AnxPlatform.isAndroid && !await _checkPlayback(control)) return;
    if (control != _control) return;
    if (move != null) return move();
    if (tts.ttsStateNotifier.value == TtsStateEnum.paused) {
      tts.updateTtsState(TtsStateEnum.playing);
      await tts.resume();
    } else {
      tts.updateTtsState(TtsStateEnum.playing);
      await tts.speak();
    }
  }

  @override
  Future<void> pause() async {
    _wasPlaying = false;
    await pauseForInterruption();
  }

  Future<void> pauseForInterruption() async {
    ++_control;
    playbackState.add(playbackState.value.copyWith(
      controls: [MediaControl.play, MediaControl.stop],
      queueIndex: queue.value.isNotEmpty ? 0 : null,
      processingState: AudioProcessingState.ready,
      playing: false,
    ));

    await tts.pause();
  }

  @override
  Future<void> stop() async {
    ++_control;
    _wasPlaying = false;
    playbackState.add(playbackState.value.copyWith(
      controls: [],
      queueIndex: null,
      processingState: AudioProcessingState.idle,
      playing: false,
    ));

    tts.updateTtsState(TtsStateEnum.stopped);
    await tts.stop();
    ActiveReaderRegistry.current?.ttsStop();
    epubPlayerKey.currentState?.ttsStop();
  }

  /// Called by TTS engines when playback naturally reaches the end of the book.
  /// Updates system media playback state and clears reader highlight without
  /// re-entering `tts.stop()`.
  void notifyPlaybackEnded() {
    playbackState.add(playbackState.value.copyWith(
      controls: [],
      queueIndex: null,
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    tts.updateTtsState(TtsStateEnum.stopped);
    ActiveReaderRegistry.current?.ttsStop();
    epubPlayerKey.currentState?.ttsStop();
  }

  /// Stops the media session after a synthesis failure while preserving the
  /// reader cursor so the next play action can retry the failed sentence.
  void notifyPlaybackFailed() {
    playbackState.add(playbackState.value.copyWith(
      controls: [],
      queueIndex: null,
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
    tts.updateTtsState(TtsStateEnum.stopped);
  }

  @override
  Future<void> skipToNext() async {
    await playNext();
  }

  @override
  Future<void> skipToPrevious() async {
    await playPrevious();
  }

  Future<void> playPrevious() => _play(move: tts.prev);

  Future<void> playNext() => _play(move: tts.next);

  ValueNotifier<TtsStateEnum> get ttsStateNotifier => tts.ttsStateNotifier;

  bool get isPlaying => tts.isPlaying;

  set volume(double volume) {
    tts.volume = volume;
  }

  double get volume => tts.volume;

  set pitch(double pitch) {
    tts.pitch = pitch;
  }

  double get pitch => tts.pitch;

  set rate(double rate) {
    tts.rate = rate;
  }

  double get rate => tts.rate;
}
