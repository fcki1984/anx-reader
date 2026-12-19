import 'dart:async';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/service/tts/tts_service.dart';
import 'package:anx_reader/service/tts/tts_service_provider.dart';
import 'package:anx_reader/service/tts/models/tts_segment.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/models/tts_voice.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';

class OnlineTts extends BaseTts {
  static final OnlineTts _instance = OnlineTts._internal();

  factory OnlineTts() {
    return _instance;
  }

  OnlineTts._internal();

  // ============ Configuration ============
  static const int _bufferCapacity = 10;
  static const int _batchSize = 5; // Max concurrent fetches
  static const int _fetchTimeoutSeconds = 10;
  static const int _maxRetries = 2;

  // ============ Audio Player ============
  AudioPlayer? _player;
  StreamSubscription<void>? _playerCompleteSubscription;

  // ============ Ordered Buffer ============
  // Segments are added in order; audio is fetched in background
  final List<TtsSegment> _buffer = [];
  final Set<String> _bufferKeys = {};
  TtsSegment? _currentSegment;
  String? _currentVoiceText;
  int _audioFetchVersion = 0; // Version counter for audio fetches
  // ============ Prefetcher State ============
  bool _isPrefetcherRunning = false;
  Completer<void>? _prefetcherCompleter;

  // ============ Player State ============
  bool _isPlayerRunning = false;
  Completer<void>? _playerCompleter;
  Completer<void>? _playbackCompleter;
  Future<void> _nativeControl = Future.value();

  // A native pause may still be in flight when the media session resumes.
  // Read the latest intent *after* prior commands finish, for this clip only.
  Future<void> _syncPlayback({bool start = false}) {
    final clip = _playbackCompleter;
    final player = _player;
    if (clip == null || clip.isCompleted || player == null) {
      return Future.value();
    }
    final command = _nativeControl.then((_) async {
      if (_shouldStop || clip.isCompleted || _playbackCompleter != clip) return;
      if (isPlaying) {
        if (start || player.state != PlayerState.playing) await player.resume();
      } else if (player.state == PlayerState.playing) {
        await player.pause();
      }
    });
    // Report failures to this command's caller without poisoning the queue.
    _nativeControl = command.catchError((Object _) {});
    return command;
  }

  // ============ Lifecycle ============
  late Function getHereFunction;
  late Function getNextTextFunction;
  late Function getPrevTextFunction;
  bool isInit = false;
  bool _shouldStop = false;
  bool _reachedEndOfBook = false;
  bool _retryFromCursor = false;

  // ============ Backend ============
  TtsServiceProvider? _currentBackend;

  TtsServiceProvider get backend {
    TtsService service = getTtsService(Prefs().ttsService);
    if (_currentBackend?.service != service) {
      _currentBackend = service.provider;
    }
    return _currentBackend!;
  }

  // ============ TtsStateNotifier ============
  @override
  final ValueNotifier<TtsStateEnum> ttsStateNotifier =
      ValueNotifier<TtsStateEnum>(TtsStateEnum.stopped);

  @override
  void updateTtsState(TtsStateEnum newState) {
    ttsStateNotifier.value = newState;
  }

  // ============ Properties ============
  @override
  double get volume => Prefs().ttsVolume;

  @override
  set volume(double volume) {
    Prefs().ttsVolume = volume;
    _player?.setVolume(volume);
  }

  @override
  double get pitch => Prefs().ttsPitch;

  @override
  set pitch(double pitch) {
    Prefs().ttsPitch = pitch;
    // Clear pending audio so it will be re-fetched with new pitch
    _clearPendingAudio();
  }

  @override
  set rate(double rate) {
    Prefs().ttsRate = rate;
    // Clear pending audio so it will be re-fetched with new rate
    _clearPendingAudio();
  }

  @override
  double get rate => Prefs().ttsRate;

  @override
  bool get isPlaying => ttsStateNotifier.value == TtsStateEnum.playing;

  @override
  String? get currentVoiceText => _currentVoiceText;

  @override
  Future<List<TtsVoice>> getVoices() async {
    return await backend.getVoices();
  }

  // ============ Initialization ============
  @override
  Future<void> init(Function getCurrentText, Function getNextText,
      Function getPrevText) async {
    getHereFunction = getCurrentText;
    getNextTextFunction = getNextText;
    getPrevTextFunction = getPrevText;
    isInit = true;
  }

  // ============ Audio Player Management ============
  Future<AudioPlayer> _ensurePlayer() async {
    if (_player != null) return _player!;

    // Narration consumes native completion events, never display-frame
    // position updates (which stop when Android backgrounds the activity).
    _player = AudioPlayer()..positionUpdater = null;
    if (AnxPlatform.isAndroid) {
      // The book's media session owns focus across utterances. A second
      // request for each clip can be denied while the screen is off, leaving
      // the player waiting for a completion event that will never arrive.
      await _player!.setAudioContext(AudioContext(
        android: const AudioContextAndroid(
          stayAwake: true,
          contentType: AndroidContentType.speech,
          audioFocus: AndroidAudioFocus.none,
        ),
      ));
    }
    await _player!.setReleaseMode(ReleaseMode.stop);
    await _player!.setPlayerMode(PlayerMode.mediaPlayer);
    await _player!.setVolume(volume);

    _playerCompleteSubscription = _player!.onPlayerComplete.listen((_) {
      final pending = _playbackCompleter;
      if (pending != null && !pending.isCompleted) pending.complete();
    });

    return _player!;
  }

  Future<void> _disposePlayer() async {
    await _player?.stop();
    await _playerCompleteSubscription?.cancel();
    _playerCompleteSubscription = null;
    await _player?.dispose();
    _player = null;
  }

  // ============ Buffer Management ============
  String _segmentKey(TtsSentence sentence) {
    if (sentence.cfi != null && sentence.cfi!.isNotEmpty) {
      return sentence.cfi!;
    }
    return '${sentence.text.hashCode}';
  }

  void _resetBuffer() {
    _buffer.clear();
    _bufferKeys.clear();
    _currentSegment = null;
    _currentVoiceText = null;
  }

  /// Clear audio for all pending segments (not currently playing)
  /// so they will be re-fetched with new settings
  void _clearPendingAudio() {
    // A failed batch has already stopped prefetching. Keep earlier audio ready.
    if (_buffer.any((segment) => segment.error != null)) return;
    _audioFetchVersion++; // Increment version to invalidate in-flight fetches
    for (final segment in _buffer) {
      // Clear audio so it will be re-fetched
      segment.audio = null;
      segment.isSilent = false;
      segment.error = null;
      segment.fetchVersion = _audioFetchVersion; // Mark with current version
    }
    AnxLog.info(
        'Cleared pending audio buffer - will re-fetch with new settings (version: $_audioFetchVersion)');
  }

  // ============ Producer: Prefetcher Loop ============
  Future<void> _startPrefetcher() async {
    if (_isPrefetcherRunning) return;
    _isPrefetcherRunning = true;
    _prefetcherCompleter = Completer<void>();

    try {
      while (!_shouldStop) {
        if (!isPlaying) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
          continue;
        }
        // Check for segments that need audio re-fetch (after settings change)
        final segmentsNeedingAudio =
            _buffer.where((s) => !s.isReady && !s.isSilent).toList();

        if (segmentsNeedingAudio.isNotEmpty) {
          // Re-fetch audio for segments that were cleared
          for (var i = 0; i < segmentsNeedingAudio.length; i += _batchSize) {
            if (_shouldStop) break;
            final batch =
                segmentsNeedingAudio.skip(i).take(_batchSize).toList();
            final futures =
                batch.map((segment) => _fetchAudioForSegment(segment));
            await Future.wait(futures);
            if (batch.any((segment) => segment.error != null)) return;
          }
        }

        final neededCount = _bufferCapacity - _buffer.length;

        if (neededCount <= 0) {
          await Future.delayed(const Duration(milliseconds: 50));
          continue;
        }

        // Never act on an empty response from an earlier chapter after the
        // player has advanced the cursor while this read was in flight.
        final canAdvance = _buffer.isEmpty && _currentSegment == null;
        final sentences = await _collectSentences(neededCount);
        if (_shouldStop) break;

        if (sentences.isEmpty) {
          if (_reachedEndOfBook) {
            break;
          }
          // When nothing is buffered or playing, try advancing once to skip
          // blank chapters or detect true end-of-book.
          if (isPlaying &&
              canAdvance &&
              _buffer.isEmpty &&
              _currentSegment == null) {
            final nextText = (await getNextTextFunction())?.toString() ?? '';
            if (nextText.trim().isEmpty) {
              _reachedEndOfBook = true;
              _shouldStop = true;
              break;
            }
            continue;
          }
          await Future.delayed(const Duration(milliseconds: 100));
          continue;
        }

        // Create placeholder segments in ORDER first
        final newSegments = <TtsSegment>[];
        for (final sentence in sentences) {
          if (_shouldStop) break;
          final key = _segmentKey(sentence);
          if (_bufferKeys.contains(key)) continue;

          _bufferKeys.add(key);
          final segment = TtsSegment(sentence: sentence);
          newSegments.add(segment);
          _buffer.add(segment); // Add in order!
        }

        // Now fetch audio in batches to limit concurrency
        for (var i = 0; i < newSegments.length; i += _batchSize) {
          if (_shouldStop) break;
          final batch = newSegments.skip(i).take(_batchSize).toList();
          final futures =
              batch.map((segment) => _fetchAudioForSegment(segment));
          await Future.wait(futures);
          if (batch.any((segment) => segment.error != null)) return;
        }
      }
    } catch (e) {
      AnxLog.severe('Prefetcher error: $e');
    } finally {
      _isPrefetcherRunning = false;
      _prefetcherCompleter?.complete();
      _prefetcherCompleter = null;
    }
  }

  Future<List<TtsSentence>> _collectSentences(int count) async {
    final activeReader = ActiveReaderRegistry.current;
    final state = epubPlayerKey.currentState;
    if (activeReader == null && state == null) return [];

    try {
      final sentences = activeReader != null
          ? await activeReader.ttsCollectDetails(
              count: count,
              includeCurrent: _buffer.isEmpty && _currentSegment == null,
            )
          : await state!.ttsCollectDetails(
              count: count,
              includeCurrent: _buffer.isEmpty && _currentSegment == null,
            );

      // Filter out already buffered sentences
      final newSentences = <TtsSentence>[];
      for (final s in sentences) {
        final key = _segmentKey(s);
        if (!_bufferKeys.contains(key)) {
          newSentences.add(s);
        }
      }

      // Note: We do NOT call getNextTextFunction here.
      // Advancing the reader position should only happen in the player loop
      // after playback completes, to avoid interfering with highlighting.

      return newSentences;
    } catch (e) {
      AnxLog.severe('Collect sentences error: $e');
      return [];
    }
  }

  Future<Uint8List> _audio(String text, String? bookHash,
      {required bool Function() current}) {
    final provider = backend;
    final speed = rate, tone = pitch;
    final digest = provider.voiceDigest(text, speed, tone);
    Future<Uint8List> load() {
      // Settings and playback may have changed during a cache lookup.
      if (!current() || digest != backend.voiceDigest(text, rate, pitch)) {
        return Future.value(Uint8List(0));
      }
      final request = provider.speak(text, null, speed, tone);
      // The OpenAI client has its own timeout and cancellation.
      return provider is OpenAiTtsProvider
          ? request
          : request.timeout(const Duration(seconds: _fetchTimeoutSeconds));
    }

    return bookHash == null
        ? load()
        : ReadingCache.instance.audio(bookHash, digest, load);
  }

  Future<void> _fetchAudioForSegment(TtsSegment segment) async {
    if (_shouldStop) return;
    if (segment.isReady) return;

    // Capture the version at the start of fetching
    final targetVersion = segment.fetchVersion;

    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      while (!isPlaying && !_shouldStop) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (_shouldStop || segment.fetchVersion != targetVersion) return;
      if (segment.isReady) return;

      try {
        final book = ActiveReaderRegistry.current?.book ??
            epubPlayerKey.currentState?.book;
        final bytes = await _audio(
            segment.sentence.text, book == null ? null : cacheBookHash(book),
            current: () =>
                !_shouldStop && segment.fetchVersion == targetVersion);

        // Check if version is still valid (settings haven't changed during fetch)
        if (segment.fetchVersion != targetVersion) {
          AnxLog.info(
              'Audio fetch completed but version changed - discarding (segment version: ${segment.fetchVersion}, target: $targetVersion)');
          return;
        }

        if (bytes.isEmpty) {
          segment.error = Exception('Speech service returned empty audio');
        } else {
          segment.audio = bytes;
        }
        return; // Success, exit retry loop
      } on OpenAiTtsException catch (error) {
        AnxLog.severe('Speech request failed (attempt ${attempt + 1})');
        if (attempt == _maxRetries && segment.fetchVersion == targetVersion) {
          segment.error = error;
        }
      } on TimeoutException {
        AnxLog.severe('Fetch timeout (attempt ${attempt + 1}/$_maxRetries)');
        if (attempt == _maxRetries) {
          // Check version before marking as silent
          if (segment.fetchVersion == targetVersion) {
            segment.error = TimeoutException('Speech request timed out');
          }
        }
      } catch (e) {
        AnxLog.severe('Fetch error (attempt ${attempt + 1}): $e');
        if (attempt == _maxRetries) {
          // Check version before marking as silent
          if (segment.fetchVersion == targetVersion) {
            segment.error =
                e is Exception ? e : Exception('Speech request failed');
          }
        }
      }
    }
  }

  // ============ Consumer: Player Loop ============
  Future<void> _startPlayer() async {
    if (_isPlayerRunning) return;
    _isPlayerRunning = true;
    _playerCompleter = Completer<void>();

    Exception? failure;
    try {
      while (!_shouldStop) {
        // Wait for buffer to have a segment
        while (_buffer.isEmpty && !_shouldStop && !_reachedEndOfBook) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
        if (_shouldStop || (_buffer.isEmpty && _reachedEndOfBook)) break;

        // Get the FIRST segment (preserving order)
        final segment = _buffer.first;

        // Wait for this segment's audio to be ready
        while ((!segment.isReady || !isPlaying) && !_shouldStop) {
          await Future.delayed(const Duration(milliseconds: 30));
        }
        if (_shouldStop) break;

        if (segment.error case Exception error) {
          failure = error;
          break;
        }

        // Now remove it from buffer
        _buffer.removeAt(0);
        _currentSegment = segment;
        _currentVoiceText = segment.sentence.text;

        // Highlight current sentence
        await _highlightSegment(segment);

        if (segment.isSilent) {
          await Future.delayed(const Duration(milliseconds: 100));
        } else {
          try {
            final audioPlayer = await _ensurePlayer();
            if (_shouldStop) break;
            // Preparing a source is asynchronous. A pause during preparation
            // must prevent the native player from starting even briefly.
            await audioPlayer
                .setSource(BytesSource(segment.audio!, mimeType: 'audio/mp3'));
            while (!isPlaying && !_shouldStop) {
              await Future.delayed(const Duration(milliseconds: 50));
            }
            if (_shouldStop) break;
            _playbackCompleter = Completer<void>();
            await _syncPlayback(start: true);
            await _playbackCompleter!.future;
          } catch (e) {
            AnxLog.severe('Playback error: $e');
            failure = e is Exception ? e : Exception('Audio playback failed');
            break;
          } finally {
            _playbackCompleter = null;
          }
        }
        // A native completion can arrive after pause. Consume it once, but
        // leave the cursor here until the reader resumes or stops playback.
        while (!isPlaying && !_shouldStop) {
          await Future.delayed(const Duration(milliseconds: 50));
        }
        // Keep the segment active until the reader advances. Otherwise an
        // empty prefetch buffer can advance the chapter a second time.
        if (!_shouldStop) {
          final nextText = (await getNextTextFunction())?.toString() ?? '';
          _currentSegment = null;
          if (nextText.trim().isEmpty) {
            _reachedEndOfBook = true;
            if (_buffer.isEmpty) {
              _shouldStop = true;
              break;
            }
          }
        }
      }
    } catch (e) {
      AnxLog.severe('Player loop error: $e');
    } finally {
      final endedNaturally = _reachedEndOfBook;
      if (failure != null) {
        _shouldStop = true;
        // The reader cursor has already advanced to the failed sentence while
        // prefetching. Preserve it so the next play action retries this item.
        _retryFromCursor = true;
        if (backend is OpenAiTtsProvider) OpenAiTtsProvider().cancelPending();
        await _prefetcherCompleter?.future;
      }
      _isPlayerRunning = false;
      if (_playerCompleter != null && !_playerCompleter!.isCompleted) {
        _playerCompleter?.complete();
      }
      _playerCompleter = null;
      if (endedNaturally || failure != null) {
        _shouldStop = true;
        if (endedNaturally) _retryFromCursor = false;
        updateTtsState(TtsStateEnum.stopped);
        _resetBuffer();
        try {
          if (failure == null) {
            TtsHandler().notifyPlaybackEnded();
          } else {
            TtsHandler().notifyPlaybackFailed();
          }
        } catch (_) {}
        final context = navigatorKey.currentContext;
        if (failure is OpenAiTtsException &&
            context != null &&
            context.mounted) {
          AnxToast.show(failure.message(L10n.of(context)), duration: 5000);
        } else if (failure != null && context != null && context.mounted) {
          AnxToast.show(L10n.of(context).onlineTtsRetrySentence,
              duration: 5000);
        }
      }
    }
  }

  Future<void> _highlightSegment(TtsSegment segment) async {
    final activeReader = ActiveReaderRegistry.current;
    final state = epubPlayerKey.currentState;
    final cfi = segment.sentence.cfi;
    if ((activeReader == null && state == null) || cfi == null || cfi.isEmpty) {
      return;
    }
    try {
      if (activeReader != null) {
        await activeReader.ttsHighlightByLocation(cfi);
      } else {
        await state!.ttsHighlightByCfi(cfi);
      }
    } catch (_) {}
  }

  // ============ Public API ============
  @override
  Future<void> speak({String? content}) {
    final locate = !_retryFromCursor;
    _retryFromCursor = false;
    return _playFromCursor(locate: locate);
  }

  Future<void> _playFromCursor({required bool locate}) async {
    _shouldStop = false;
    _reachedEndOfBook = false;
    updateTtsState(TtsStateEnum.playing);

    // Skip controls already moved to a specific passage. Re-locating from
    // the visible page here would replay its first sentence while hidden.
    if (locate) {
      try {
        await getHereFunction();
      } catch (_) {}
    }
    if (_shouldStop) return;

    // Start both loops
    unawaited(_startPrefetcher());
    await _startPlayer();
  }

  @override
  Future<void> stop() async {
    _shouldStop = true;
    _reachedEndOfBook = false;
    _retryFromCursor = false;
    updateTtsState(TtsStateEnum.stopped);

    // Complete any pending playback
    if (_playbackCompleter != null && !_playbackCompleter!.isCompleted) {
      _playbackCompleter?.complete();
    }

    // Wait for loops to finish
    if (_currentBackend is OpenAiTtsProvider) {
      OpenAiTtsProvider().cancelPending();
    }
    await _prefetcherCompleter?.future;
    await _playerCompleter?.future;

    // Cleanup
    await _nativeControl;
    await _disposePlayer();
    _resetBuffer();
  }

  @override
  Future<void> pause() async {
    updateTtsState(TtsStateEnum.paused);
    await _syncPlayback();
  }

  @override
  Future<void> resume() async {
    // Focus may have been denied before either loop was started.
    if (!_isPlayerRunning && !_isPrefetcherRunning) {
      return speak();
    }
    if (_shouldStop) return;
    updateTtsState(TtsStateEnum.playing);
    await _syncPlayback();
  }

  @override
  Future<void> prev() async {
    await stop();
    await getPrevTextFunction();
    await _playFromCursor(locate: false);
  }

  @override
  Future<void> next() async {
    await stop();
    await getNextTextFunction();
    await _playFromCursor(locate: false);
  }

  @override
  Future<void> restart() async {
    await stop();
    await speak();
  }

  /// For testing a specific voice in settings
  Future<void> speakWithVoice(String content, String voice) async {
    await stop();
    final bytes = await backend.speak(content, voice, rate, pitch);
    if (bytes.isNotEmpty) {
      final audioPlayer = await _ensurePlayer();
      final source = BytesSource(bytes, mimeType: 'audio/mp3');
      await audioPlayer.play(source);
    }
  }

  @override
  Future<void> speakPreview(String content, {String? bookHash}) async {
    if (content.trim().isEmpty) return;
    // Use a dedicated player so a selection never stops the reader's queue.
    final bytes = await _audio(content, bookHash, current: () => true);
    if (bytes.isEmpty) return;
    final previewPlayer = AudioPlayer();
    try {
      await previewPlayer.setReleaseMode(ReleaseMode.stop);
      final complete = previewPlayer.onPlayerComplete.first;
      await previewPlayer.play(BytesSource(bytes, mimeType: 'audio/mp3'));
      await complete;
    } finally {
      await previewPlayer.dispose();
    }
  }

  @override
  Future<void> dispose() async {
    await stop();
    isInit = false;
  }
}
