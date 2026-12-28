import 'dart:async';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/tts/aliyun/aliyun_tts_backend.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/cloud_tts_backend.dart';
import 'package:anx_reader/service/tts/models/tts_segment.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/service/tts/tts_service_provider.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/widgets.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';

/// One transport per run. Late events and deferred native commands stay on
/// their original player, including while its replacement is preparing.
class _Transport {
  _Transport(this.backend, {this.seeking = false})
      : config = backend.getConfig();
  final TtsServiceProvider backend;
  final requests = <CancelToken>{};
  final Map<String, dynamic> config;

  void checkConfig() {
    if (!mapEquals(config, backend.getConfig()) ||
        (backend is CloudTtsProvider
            ? !(backend as CloudTtsProvider).current
            : CloudTtsProvider.scope != null)) {
      throw _SettingsChanged();
    }
  }

  bool seeking;
  AudioPlayer? _player;
  StreamSubscription<void>? _events;
  Completer<void>? _clip;
  Completer<void>? _paused;
  Completer<void>? _waiting;
  bool cancelled = false;
  Future<void> _nativeControl = Future.value();

  // Keep a single cancellation listener, even in a long chapter.
  Future<void> wait(Future<void> work) async {
    if (cancelled) return;
    final signal = _waiting = Completer<void>();
    try {
      await Future.any([work, signal.future]);
    } finally {
      _waiting = null;
    }
  }

  Future<void> ready() async {
    while (!cancelled && _paused != null) {
      await _paused!.future;
    }
  }

  Future<void> pause() {
    _paused ??= Completer<void>();
    return _sync();
  }

  Future<void> resume() {
    _paused?.complete();
    _paused = null;
    return _sync();
  }

  Future<void> applyPlaybackRate(AudioPlayer player) async {
    if (backend case CloudTtsProvider cloud when cloud.rateOnPlayer) {
      await player.setPlaybackRate(cloud.speed.clamp(0.25, 2.0));
    }
  }

  Future<void> _sync({bool start = false}) {
    final clip = _clip;
    final player = _player;
    if (clip == null || clip.isCompleted || player == null) {
      return Future.value();
    }
    final command = _nativeControl.then((_) async {
      if (cancelled || clip.isCompleted || _clip != clip) return;
      if (_paused == null) {
        checkConfig();
        if (start || player.state != PlayerState.playing) {
          await player.resume();
          if (!cancelled && !clip.isCompleted) await applyPlaybackRate(player);
        }
      } else if (player.state == PlayerState.playing) {
        await player.pause();
      }
    });
    _nativeControl = command.catchError((Object _) {});
    return command;
  }

  Future<void> play(Uint8List bytes, double volume) async {
    if (cancelled) return;
    var player = _player;
    if (player == null) {
      // Only the handler requests focus. Avoid per-clip requests on Android
      // and avoid position updates that depend on display frames.
      player = _player = AudioPlayer()..positionUpdater = null;
      if (AnxPlatform.isAndroid) {
        await player.setAudioContext(AudioContext(
          android: const AudioContextAndroid(
            stayAwake: true,
            contentType: AndroidContentType.speech,
            audioFocus: AndroidAudioFocus.none,
          ),
        ));
      }
      if (cancelled) return;
      await player.setReleaseMode(ReleaseMode.stop);
      await player.setPlayerMode(PlayerMode.mediaPlayer);
      await player.setVolume(volume);
      if (cancelled) return;
      _events = player.onPlayerComplete.listen((_) {
        final clip = _clip;
        if (clip != null && !clip.isCompleted) clip.complete();
      });
    }
    await player.setSource(BytesSource(bytes, mimeType: 'audio/mp3'));
    await ready();
    if (cancelled) return;
    final clip = _clip = Completer<void>();
    await _sync(start: true);
    await clip.future;
    _clip = null;
    await ready();
  }

  Future<void> stop() async {
    if (cancelled) return;
    cancelled = true;
    for (final token in requests) {
      token.cancel();
    }
    _waiting?.complete();
    _paused?.complete();
    _paused = null;
    final clip = _clip;
    if (clip != null && !clip.isCompleted) clip.complete();
    await _nativeControl;
    await _events?.cancel();
    await _player?.dispose();
  }
}

class _SettingsChanged implements Exception {}

class OnlineTts extends BaseTts {
  OnlineTts([TtsService? service])
      : backend = _provider(service ?? getTtsService(Prefs().ttsService));

  static TtsServiceProvider _provider(TtsService service) =>
      CloudTtsProvider.scope != null
          ? CloudTtsProvider()
          : service == TtsService.openai
              ? OpenAiTtsProvider.forPlayback()
              : service.provider;

  final TtsServiceProvider backend;
  static const _capacity = 5;
  static const _maxRetries = 2;
  final _buffer = <TtsSegment>[];
  double? _bufferedCloudRate;
  _Transport? _run;
  _Transport? _sample;
  String? _currentVoiceText;
  bool _retryFromCursor = false;
  bool _seeking = false;

  bool get supportsRate =>
      backend is! OpenAiTtsProvider ||
      (backend as OpenAiTtsProvider).supportsRate;
  bool get supportsPitch =>
      backend is! OpenAiTtsProvider &&
      (backend is! CloudTtsProvider || backend.service != TtsService.openai);
  double get minimumRate => switch (backend.service) {
        TtsService.azure => 0.5,
        _ when backend is CloudTtsProvider => 0.25,
        TtsService.openai => 0.25,
        _ => 0,
      };

  late Function _locate, _next, _previous;
  late Future<List<TtsSentence>> Function(int) _collect;
  late Future<void> Function(String) _highlight;
  String? _bookHash;

  @visibleForTesting
  int get bufferedCount => _buffer.length;

  @override
  final ttsStateNotifier = ValueNotifier(TtsStateEnum.stopped);

  @override
  void updateTtsState(TtsStateEnum newState) {
    ttsStateNotifier.value = newState;
  }

  @override
  bool get isPlaying => ttsStateNotifier.value == TtsStateEnum.playing;

  @override
  String? get currentVoiceText => _currentVoiceText;

  @override
  double get volume => Prefs().ttsVolume;
  @override
  set volume(double volume) {
    Prefs().ttsVolume = volume;
    _run?._player?.setVolume(volume);
  }

  @override
  double get pitch => Prefs().ttsPitch;
  @override
  set pitch(double pitch) {
    Prefs().ttsPitch = pitch;
    _buffer.clear();
  }

  @override
  double get rate => (backend is CloudTtsProvider
          ? (backend as CloudTtsProvider).speed
          : Prefs().ttsRate)
      .clamp(minimumRate, 2.0);
  @override
  set rate(double rate) {
    if (backend case CloudTtsProvider cloud) {
      cloud.speed = rate;
      if (cloud.rateOnPlayer) return;
    } else {
      Prefs().ttsRate = rate;
    }
    _buffer.clear();
  }

  @override
  Future<List<TtsVoice>> getVoices() => backend.getVoices();

  @override
  Future<void> init(
      Function getCurrentText, Function getNextText, Function getPrevText,
      {Narration? book, bool seeking = false}) async {
    _seeking = seeking;
    _locate = getCurrentText;
    _next = getNextText;
    _previous = getPrevText;
    // Capture the route, never look it up again from a background loop.
    final reader = ActiveReaderRegistry.current;
    _bookHash = book != null
        ? cacheBookHash(book.book)
        : reader == null
            ? null
            : cacheBookHash(reader.book);
    _collect = book?.collect ??
        (count) =>
            reader!.ttsCollectDetails(count: count, includeCurrent: true);
    _highlight =
        book?.highlight ?? (cfi) => reader!.ttsHighlightByLocation(cfi);
  }

  Future<Uint8List> _audio(String text, String? bookHash,
      {required bool Function() current, String? voice, _Transport? playback}) {
    final speed = rate, tone = pitch;
    playback?.checkConfig();
    final digest = backend.voiceDigest(text, speed, tone);
    Future<Uint8List> load() async {
      if (!current() || digest != backend.voiceDigest(text, rate, pitch)) {
        return Uint8List(0);
      }
      playback?.checkConfig();
      if (backend case CloudTtsProvider cloud) {
        final token = CancelToken();
        playback?.requests.add(token);
        try {
          final result =
              await cloud.speak(text, voice, speed, tone, cancelToken: token);
          if (!current()) return Uint8List(0);
          playback?.checkConfig();
          return result;
        } finally {
          playback?.requests.remove(token);
        }
      }
      final request = switch (backend) {
        AliyunTtsProvider aliyun =>
          aliyun.speak(text, voice, speed, tone, current: current),
        _ => backend.speak(text, voice, speed, tone),
      };
      final result = backend is OpenAiTtsProvider
          ? await request
          : await request.timeout(const Duration(seconds: 10));
      if (!current()) return Uint8List(0);
      playback?.checkConfig();
      return result;
    }

    return bookHash == null
        ? load()
        : ReadingCache.instance
            .audio(bookHash, digest, load, playback: playback);
  }

  Future<void> _fetch(_Transport run, TtsSegment segment) async {
    bool current() => !run.cancelled && _buffer.contains(segment);
    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      await run.ready();
      if (!current()) return;
      try {
        final bytes = await _audio(segment.sentence.text, _bookHash,
            current: current, playback: run);
        if (!current()) return;
        if (bytes.isEmpty) {
          throw Exception('Speech service returned empty audio');
        }
        segment.audio = bytes;
        return;
      } catch (error) {
        if (error is _SettingsChanged || error is CloudServiceException) {
          segment.error = error as Exception;
          return;
        }
        if (attempt == _maxRetries && current()) {
          segment.error =
              error is Exception ? error : Exception('Speech request failed');
        }
      }
    }
  }

  /// Only the consumer moves the reader. Each lookahead window starts at
  /// that exact cursor, so its prefix is already buffered, even without CFIs.
  /// Never key by text or retain a growing history of played positions.
  Future<void> _fill(_Transport run, String? current) async {
    if (backend case CloudTtsProvider(rateOnPlayer: false)
        when _bufferedCloudRate != rate) {
      // A synced edit bypasses the slider, so invalidate the old lookahead
      // before advancing to the next sentence as well.
      _buffer.clear();
      _bufferedCloudRate = rate;
    }
    if (_buffer.length > _capacity ~/ 2) return;
    // A jump is often followed by another one. Synthesize only the target
    // until the reader has actually listened to that sentence.
    final capacity = run.seeking ? 1 : _capacity;
    final passages = await _collect(capacity);
    await run.ready();
    if (run.cancelled) return;
    final seen = <String>{};
    final window = passages
        .where((s) {
          final id = s.cfi;
          return id == null || id.isEmpty || seen.add(id);
        })
        .take(capacity)
        .toList();
    // A renderer without positions may still have returned usable text.
    if (window.isEmpty &&
        _buffer.isEmpty &&
        current != null &&
        current.trim().isNotEmpty) {
      window.add(TtsSentence(text: current));
    }
    if (_buffer.isNotEmpty &&
        window.isNotEmpty &&
        _buffer.first.sentence != window.first) {
      _buffer.clear();
    }
    for (final sentence in window.skip(_buffer.length)) {
      final segment = TtsSegment(sentence: sentence);
      _buffer.add(segment);
      segment.ready = _fetch(run, segment);
    }
  }

  @override
  Future<void> speak({String? content}) async {
    final run = _run = _Transport(backend, seeking: _seeking);
    _seeking = false;
    final locate = !_retryFromCursor && content == null;
    _retryFromCursor = false;
    updateTtsState(TtsStateEnum.playing);
    Object? failure;
    try {
      String? cursor = locate ? (await _locate())?.toString() : content;
      while (!run.cancelled) {
        await run.ready();
        if (run.cancelled) return;
        run.checkConfig();
        await _fill(run, cursor);
        if (run.cancelled) return;
        if (_buffer.isEmpty) {
          cursor = (await _next())?.toString();
          if (cursor == null || cursor.trim().isEmpty) break;
          continue;
        }
        final segment = _buffer.first;
        _currentVoiceText = segment.sentence.text;
        await run.wait(segment.ready);
        await run.ready();
        if (run.cancelled) return;
        if (_buffer.firstOrNull != segment) continue;
        if (segment.error case final error?) throw error;
        final cfi = segment.sentence.cfi;
        if (cfi != null && cfi.isNotEmpty) {
          await _highlight(cfi);
          await run.ready();
        }
        if (run.cancelled) return;
        if (_buffer.firstOrNull != segment) continue;
        run.checkConfig();
        _buffer.removeAt(0);
        await run.play(segment.audio!, volume);
        run.seeking = false;
        if (run.cancelled) return;
        cursor = (await _next())?.toString();
        if (cursor == null || cursor.trim().isEmpty) break;
      }
    } catch (error) {
      debugPrint('Online narration interrupted: ${error.runtimeType}');
      failure = error;
    } finally {
      if (!run.cancelled) {
        _retryFromCursor = failure != null;
        unawaited(_finish(run));
        if (failure == null) {
          onEnded?.call();
        } else {
          onFailed?.call();
          final context = navigatorKey.currentContext;
          if (context != null && context.mounted) {
            final l10n = L10n.of(context);
            AnxToast.show(
                switch (failure) {
                  _SettingsChanged() => l10n.ttsServiceChanged,
                  CloudServiceException(statusCode: 409) =>
                    l10n.cloudServicesChanged,
                  CloudServiceException() => l10n.cloudServicesFailed,
                  OpenAiTtsException error => error.message(l10n),
                  _ => l10n.onlineTtsRetrySentence,
                },
                duration: 5000);
          }
        }
      }
    }
  }

  Future<void> _finish(_Transport? run) {
    _run = null;
    _buffer.clear();
    _currentVoiceText = null;
    updateTtsState(TtsStateEnum.stopped);
    if (backend case OpenAiTtsProvider provider) provider.cancelPending();
    return run?.stop() ?? Future.value();
  }

  @override
  Future<void> stop() {
    _retryFromCursor = false;
    return _finish(_run);
  }

  @override
  Future<void> pause() async {
    updateTtsState(TtsStateEnum.paused);
    await _run?.pause();
  }

  @override
  Future<void> resume() async {
    if (_run == null) return speak();
    updateTtsState(TtsStateEnum.playing);
    await _run?.resume();
  }

  Future<void> _move(Function fetch) async {
    await stop();
    final text = (await fetch())?.toString() ?? '';
    if (text.isNotEmpty) {
      _seeking = true;
      await speak(content: text);
    }
  }

  @override
  Future<void> prev() => _move(_previous);
  @override
  Future<void> next() => _move(_next);

  @override
  Future<void> restart() async {
    await stop();
    await speak();
  }

  @override
  Future<void> speakSample(String text, String? voice) async {
    if (text.trim().isEmpty) return;
    final run = _sample = _Transport(backend);
    try {
      final bytes = await _audio(text, null,
          current: () => !run.cancelled, voice: voice, playback: run);
      if (run.cancelled) return;
      if (bytes.isEmpty) throw Exception('Speech service returned empty audio');
      await run.play(bytes, volume);
    } finally {
      if (_sample == run) _sample = null;
      await run.stop();
    }
  }

  @override
  Future<void> cancelSample() async {
    final sample = _sample;
    _sample = null;
    if (sample != null) {
      if (backend case OpenAiTtsProvider provider) provider.cancelPending();
      await sample.stop();
    }
  }

  @override
  Future<void> speakPreview(String content, {String? bookHash}) async {
    if (content.trim().isEmpty) return;
    final run = _Transport(backend);
    final bytes =
        await _audio(content, bookHash, current: () => true, playback: run);
    if (bytes.isEmpty || !mapEquals(run.config, backend.getConfig())) return;
    final previewPlayer = AudioPlayer();
    try {
      await previewPlayer.setReleaseMode(ReleaseMode.stop);
      run.checkConfig();
      final complete = previewPlayer.onPlayerComplete.first;
      await previewPlayer.play(BytesSource(bytes, mimeType: 'audio/mp3'));
      await run.applyPlaybackRate(previewPlayer);
      await complete;
    } finally {
      await previewPlayer.dispose();
    }
  }

  @override
  void detachReader() {
    super.detachReader();
    _locate = _next = _previous = () => '';
    _collect = (_) async => const [];
    _highlight = (_) async {};
    _bookHash = null;
  }

  @override
  Future<void> dispose() async {
    await cancelSample();
    await stop();
  }
}
