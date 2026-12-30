import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/service/tts/android_media_session.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart' hide AndroidAudioFocus;
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';

typedef OnlineSpeechEvent = Future<void> Function(Map<String, dynamic>);

class _Run {
  _Run(this.owner, this.id, this.preview, this.current, this.emit);
  final Object owner;
  final String id;
  final bool preview;
  final bool Function() current;
  final OnlineSpeechEvent emit;
  int turn = 0;
  bool paused = false, pending = false;
  Future<void> event(String name) =>
      emit({'id': id, 'event': name, 'turn': turn});
}

/// The reader owns the cursor, service configuration and synthesis cache.
/// Only an authenticated surface may start a run. Hardware buttons address
/// that run, never an old document or a second local reader.
class OnlineLibraryAudio extends BaseAudioHandler {
  OnlineLibraryAudio._(this._output);
  static final instance = OnlineLibraryAudio._(OnlineSpeechOutput());
  @visibleForTesting
  OnlineLibraryAudio.forTest(OnlineSpeechOutput output) : this._(output);

  final OnlineSpeechOutput _output;
  final background = ValueNotifier(false);
  bool get backgroundActive => background.value;
  Timer? _endBackground;
  _Run? _run;
  Future<void> _tail = Future.value();
  AudioSession? _session;
  bool _live(_Run run) => identical(run, _run) && run.current();

  Future<bool> _serial(Future<bool> Function() task) {
    final work = _tail.then((_) => task()).catchError((Object _) => false);
    _tail = work.then<void>((_) {});
    return work;
  }

  Future<bool> _focus(bool active) async {
    if (!AnxPlatform.isAndroid) return true;
    if (_session == null) {
      final audio = _session = await AudioSession.instance;
      await audio.configure(const AudioSessionConfiguration.speech());
      audio.becomingNoisyEventStream.listen((_) => unawaited(pause()));
      audio.interruptionEventStream.listen((e) {
        if (e.begin && e.type != AudioInterruptionType.duck) unawaited(pause());
      });
    }
    return _session!.setActive(active);
  }

  void _publish(_Run? run) {
    if (run?.preview == true) return;
    final playing = run != null && !run.paused;
    playbackState.add(playbackState.value.copyWith(
      controls: run == null
          ? []
          : [
              MediaControl.skipToPrevious,
              playing ? MediaControl.pause : MediaControl.play,
              MediaControl.stop,
              MediaControl.skipToNext,
            ],
      playing: playing,
      processingState:
          run == null ? AudioProcessingState.idle : AudioProcessingState.ready,
      updatePosition: Duration.zero,
    ));
  }

  Future<bool> receive(Object owner, Map message,
      {required bool Function() current,
      required OnlineSpeechEvent emit}) async {
    final id = message['id'];
    if (!current() || id is! String || id.isEmpty || id.length > 96) {
      return false;
    }
    final op = message['op'];
    if (op == 'voices') {
      try {
        final voices = await _output.voices();
        if (!current()) return false;
        await emit({'id': id, 'event': 'voices', 'voices': voices});
        return true;
      } catch (_) {
        return false;
      }
    }
    if (op == 'begin') {
      if (_run != null || message['preview'] is! bool) return false;
      final run = _run = _Run(owner, id, message['preview'], current, emit);
      final started = await _serial(() async {
        if (!_live(run) || !await _focus(true) || !_live(run)) return false;
        if (run.preview) return true;
        const item = MediaItem(id: 'online-reading', title: 'Anx Reader');
        queue.add([item]);
        mediaItem.add(item);
        _publish(run);
        if (AnxPlatform.isAndroid &&
            !await AndroidMediaSession.waitForPlayback(() => _live(run))) {
          return false;
        }
        if (!_live(run)) return false;
        _endBackground?.cancel();
        background.value = true;
        return true;
      });
      if (!started && identical(run, _run)) await _end(run);
      return started;
    }
    final run = _run;
    if (run == null ||
        !identical(owner, run.owner) ||
        id != run.id ||
        !_live(run)) {
      return false;
    }
    switch (op) {
      case 'stop':
        await _end(run,
            replacing: message['replacing'] == true && !run.preview);
        return true;
      case 'pause':
      case 'resume':
        return _pause(run, op == 'pause');
      case 'volume':
        final volume = message['volume'];
        if (!_valid(volume, 0, 1)) return false;
        return _serial(() async {
          if (!_live(run)) return false;
          await _output.volume(volume.toDouble());
          return true;
        });
      case 'play':
        if (run.pending ||
            message['turn'] != run.turn + 1 ||
            !_valid(message['volume'], 0, 1) ||
            !_valid(message['rate'], .25, 2)) {
          return false;
        }
        final turn = ++run.turn;
        run.pending = true;
        bool currentTurn() => _live(run) && run.pending && run.turn == turn;
        void event(String name) {
          if (!currentTurn()) return;
          if (name == 'ended' || name == 'error') run.pending = false;
          if (name != 'playing' || !run.paused) unawaited(run.event(name));
        }
        final accepted = await _serial(() async {
          if (!currentTurn() || run.paused) return false;
          await _output
              .start(message, currentTurn, event)
              .timeout(const Duration(seconds: 15));
          return _live(run);
        });
        if (!accepted && currentTurn()) run.pending = false;
        return accepted;
      default:
        return false;
    }
  }

  Future<bool> _pause(_Run run, bool value) async {
    if (!_live(run)) return false;
    if (run.paused == value) return true;
    run.paused = value;
    _publish(run);
    final ok = await _serial(() async {
      if (!_live(run)) return false;
      if (!value && !await _focus(true)) return false;
      if (!_live(run)) return false;
      if (run.pending) {
        if (value) {
          await _output.pause();
        } else {
          await _output.resume();
        }
      }
      if (value) await _focus(false);
      return true;
    });
    if (!ok && _live(run)) await stop();
    return ok;
  }

  Future<void> _button(String event) async {
    final run = _run;
    if (run == null) return;
    if (!_live(run) || run.preview) return stop();
    if (event == 'pause' || event == 'play') {
      final pause = event == 'pause';
      if (run.paused == pause) return;
      final changing = _pause(run, pause);
      await run.event(event);
      await changing;
    } else {
      await run.event(event);
    }
  }

  @override
  Future<void> pause() => _button('pause');
  @override
  Future<void> play() => _button('play');
  @override
  Future<void> skipToNext() => _button('nexttrack');
  @override
  Future<void> skipToPrevious() => _button('previoustrack');
  @override
  Future<void> stop() async {
    final run = _run;
    if (run == null) return;
    if (_live(run)) unawaited(run.event('stop'));
    await _end(run);
  }

  @override
  Future<void> onTaskRemoved() => stop();

  Future<void> detach(Object owner) async {
    final run = _run;
    if (run != null && identical(owner, run.owner)) {
      await _end(run);
    }
  }

  Future<void> _end(_Run run, {bool replacing = false}) async {
    if (!identical(_run, run)) return;
    _run = null;
    _endBackground?.cancel();
    void retire() {
      _publish(null);
      mediaItem.add(null);
      queue.add([]);
      background.value = false;
    }

    if (replacing) {
      // A lock-screen skip replaces the run. Keep the Android foreground
      // service alive across the bridge calls, never the old audio.
      _endBackground = Timer(const Duration(milliseconds: 300), () {
        if (_run == null) retire();
      });
    } else {
      retire();
    }
    await _serial(() async {
      try {
        await _output.stop();
      } finally {
        await _focus(false);
      }
      return true;
    });
  }
}

bool _valid(dynamic value, double min, double max) =>
    value is num && value.isFinite && value >= min && value <= max;

/// Two local transports with no configuration store and no network client.
/// A new compressed clip gets its own player, so a delayed completion cannot
/// finish its successor. System speech uses the plugin's completion Future.
class OnlineSpeechOutput {
  late final _tts = FlutterTts();
  AudioPlayer? _player;
  bool _system = false, _paused = false, _startedSpeaking = false;
  int _speech = 0;
  String _text = '';
  void Function(String)? _event;
  Timer? _startTimeout;
  List<List<String>>? _available;

  Future<List<List<String>>> voices() async {
    final data = await _tts.getVoices.timeout(const Duration(seconds: 8));
    final result = <List<String>>[];
    if (data is! List) return result;
    for (final voice in data.whereType<Map>()) {
      final name = voice['name'], lang = voice['locale'];
      if (name is! String ||
          name.isEmpty ||
          lang is! String ||
          lang.isEmpty ||
          !const {null, '0', 0, false}.contains(voice['network_required']) ||
          (voice['features'] ?? '').toString().contains('notInstalled') ||
          RegExp(r'\b(online|cloud)\b|在线|雲端|云端|NaturalVoiceSAPIAdapter',
                  caseSensitive: false)
              .hasMatch('$name ${voice['identifier'] ?? ''}')) {
        continue;
      }
      result.add([name, name, lang]);
    }
    if (AnxPlatform.isAndroid && result.isNotEmpty) {
      final preferred = await _tts.getDefaultVoice
          .timeout(const Duration(seconds: 2), onTimeout: () => null);
      if (preferred is Map) {
        final index = result.indexWhere((v) => v.first == preferred['name']);
        if (index > 0) result.insert(0, result.removeAt(index));
      }
    }
    return _available = result;
  }

  Future<void> start(
      Map data, bool Function() current, void Function(String) emit) async {
    await stop();
    if (!current()) return;
    final text = data['text'], bytes = data['bytes'];
    final volume = (data['volume'] as num).toDouble();
    final rate = (data['rate'] as num).toDouble();
    _event = emit;
    if (text is String && bytes == null) {
      final voice = data['voice'];
      if (text.trim().isEmpty ||
          text.length > 32768 ||
          voice is! String ||
          !_valid(data['pitch'], .5, 2)) {
        throw const FormatException();
      }
      final available = _available ?? await voices();
      final selected =
          available.firstWhere((v) => voice.isEmpty || v.first == voice);
      if (!current()) return;
      if (await _tts.setVoice({'name': selected[1], 'locale': selected[2]}) !=
          1) {
        throw StateError('Voice unavailable');
      }
      await _tts.awaitSpeakCompletion(true);
      if (AnxPlatform.isAndroid) await _tts.setQueueMode(0);
      await _tts.setVolume(volume);
      // The plugin maps 0.5 to normal speed on both Android and Windows.
      await _tts.setSpeechRate(rate / 2);
      await _tts.setPitch((data['pitch'] as num).toDouble());
      if (!current()) return;
      _system = true;
      _text = AnxPlatform.isWindows ? const HtmlEscape().convert(text) : text;
      _tts.setStartHandler(_started);
      _tts.setContinueHandler(_started);
      _tts.setErrorHandler((_) => _event?.call('error'));
      _tts.setCancelHandler(() {
        if (!_paused && _startedSpeaking) _event?.call('error');
      });
      _speak();
      return;
    }
    final mime = data['mime'];
    if (text != null ||
        bytes is! String ||
        bytes.isEmpty ||
        bytes.length > ((16 << 20) + 2) ~/ 3 * 4 ||
        mime is! String ||
        !mime.startsWith('audio/') ||
        mime.length > 128) {
      throw const FormatException();
    }
    final audio = base64Decode(bytes);
    if (audio.length > 16 << 20) throw const FormatException();
    final player = _player = AudioPlayer()..positionUpdater = null;
    if (AnxPlatform.isAndroid) {
      await player.setAudioContext(AudioContext(
          android: const AudioContextAndroid(
              stayAwake: true,
              contentType: AndroidContentType.speech,
              audioFocus: AndroidAudioFocus.none)));
    }
    player.onPlayerComplete
        .listen((_) => emit('ended'), onError: (Object _) => emit('error'));
    await player.setVolume(volume);
    await player.setSource(BytesSource(audio, mimeType: mime));
    if (!current()) return;
    await player.resume();
    if (rate != 1 && current()) await player.setPlaybackRate(rate);
    if (current()) emit('playing');
  }

  void _started() {
    _startedSpeaking = true;
    _startTimeout?.cancel();
    if (!_paused) _event?.call('playing');
  }

  void _speak() {
    _startedSpeaking = false;
    final id = ++_speech;
    _startTimeout?.cancel();
    _startTimeout =
        Timer(const Duration(seconds: 10), () => _event?.call('error'));
    unawaited(_tts.speak(_text).then<void>((result) {
      if (id != _speech || _paused) return;
      _startTimeout?.cancel();
      _event?.call(result == 1 ? 'ended' : 'error');
    }, onError: (Object _) {
      if (id == _speech) _event?.call('error');
    }));
  }

  Future<void> pause() async {
    _paused = true;
    _startTimeout?.cancel();
    if (_system) {
      await _tts.pause();
    } else {
      await _player?.pause();
    }
  }

  Future<void> resume() async {
    _paused = false;
    if (_system) {
      if (AnxPlatform.isWindows) {
        // SAPI resumes the original speak Future, the resume call itself
        // returns immediately and must not advance the reading cursor.
        if (await _tts.speak(_text) != 1) throw StateError('Resume failed');
      } else {
        _speak();
      }
    } else {
      await _player?.resume();
      _event?.call('playing');
    }
  }

  Future<void> volume(double value) async {
    if (_system) {
      await _tts.setVolume(value);
    } else {
      await _player?.setVolume(value);
    }
  }

  Future<void> stop() async {
    _event = null;
    _startedSpeaking = false;
    _text = '';
    _startTimeout?.cancel();
    _speech++;
    _paused = false;
    final player = _player;
    _player = null;
    if (_system) {
      _system = false;
      await _tts.stop();
    }
    await player?.dispose();
  }
}
