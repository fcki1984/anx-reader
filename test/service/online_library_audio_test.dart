import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/service/tts/online_library_audio.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Output implements OnlineSpeechOutput {
  final calls = <String>[];
  final events = <void Function(String)>[];
  Completer<void>? preparing;
  @override
  Future<List<List<String>>> voices() async => [
        ['local', 'Local', 'zh-CN']
      ];
  @override
  Future<void> start(
      Map data, bool Function() current, void Function(String) emit) async {
    calls.add('start');
    events.add(emit);
    await preparing?.future;
    if (current()) {
      calls.add('playing');
      emit('playing');
    }
  }

  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> resume() async {
    calls.add('resume');
    events.last('playing');
  }

  @override
  Future<void> stop() async => calls.add('stop');
  @override
  Future<void> volume(double value) async => calls.add('volume=$value');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late OnlineLibraryAudio audio;
  late _Output output;
  late Object owner;
  late bool connected;
  late List<Map<String, dynamic>> received;
  setUp(() {
    owner = Object();
    connected = true;
    output = _Output();
    audio = OnlineLibraryAudio.forTest(output);
    received = [];
    addTearDown(() => audio.detach(owner));
  });

  Future<bool> send(String op,
          {int turn = 1,
          String id = 'reader',
          Object? source,
          bool preview = false}) =>
      audio.receive(
          source ?? owner,
          {
            'id': id,
            'op': op,
            'turn': turn,
            'preview': preview,
            'rate': 1,
            'pitch': 1,
            'volume': .7,
            'text': 'Synthetic',
            'voice': '',
          },
          current: () => connected,
          emit: (e) async => received.add(e));

  test(
      'voice discovery is silent and an audition cannot claim an active reader',
      () async {
    expect(await send('voices'), isTrue);
    expect(received.single['voices'], [
      ['local', 'Local', 'zh-CN']
    ]);
    expect(output.calls, isEmpty);
    expect(audio.backgroundActive, isFalse);
    expect(await send('begin'), isTrue);
    expect(audio.backgroundActive, isTrue);
    expect(await send('begin', id: 'preview', preview: true), isFalse);
    expect(await send('play', source: Object()), isFalse);
    expect(await send('play', turn: 2), isFalse);
    expect(await send('play'), isTrue);
    expect(await send('play'), isFalse);
    expect(output.calls, ['start', 'playing']);
    await audio.detach(Object());
    expect(audio.backgroundActive, isTrue);
    await audio.detach(owner);
    expect(audio.backgroundActive, isFalse);
    expect(await send('begin', preview: true), isTrue);
    expect(audio.backgroundActive, isFalse);
    expect(audio.playbackState.value.playing, isFalse);
  });

  test('hardware actions go to the active Web cursor and control one player',
      () async {
    await send('begin');
    await send('play');
    expect(audio.playbackState.value.controls, contains(MediaControl.pause));
    await audio.pause();
    await send('pause'); // Web acknowledgement.
    expect(output.calls.last, 'pause');
    expect(audio.backgroundActive, isTrue);
    expect(audio.playbackState.value.playing, isFalse);
    await audio.play();
    await send('resume');
    await send('volume');
    await audio.skipToNext();
    await audio.skipToPrevious();
    expect(output.calls, ['start', 'playing', 'pause', 'resume', 'volume=0.7']);
    expect(received.map((e) => e['event']),
        ['playing', 'pause', 'play', 'playing', 'nexttrack', 'previoustrack']);
    await audio.stop();
    expect(received.last['event'], 'stop');
    expect(
        audio.playbackState.value.processingState, AudioProcessingState.idle);
    expect(output.calls.last, 'stop');
    expect(await send('resume'), isFalse);
    await audio.play();
    expect(output.calls.last, 'stop');
  });

  test(
      'late completions, duplicate turns and a detached visit cannot advance another clip',
      () async {
    await send('begin');
    await send('play');
    final first = output.events.single;
    first('ended');
    first('ended');
    expect(await send('play', turn: 2), isTrue);
    first('error');
    expect(received.map((e) => e['event']), ['playing', 'ended', 'playing']);
    connected = false;
    await audio.detach(owner);
    expect(await send('play', turn: 3), isFalse);
    output.events.last('ended');
    expect(received, hasLength(3));
    expect(audio.backgroundActive, isFalse);
    connected = true;
    expect(await send('begin', id: 'replacement'), isTrue);
    expect(await send('stop'), isFalse);
    expect(await send('play', id: 'replacement'), isTrue);
    expect(received.last['id'], 'replacement');
    await audio.onTaskRemoved();
    expect(output.calls.last, 'stop');
  });

  test('a disconnect while preparing a clip fences the final play call',
      () async {
    await send('begin');
    final blocked = output.preparing = Completer<void>();
    final waiting = send('play');
    await Future<void>.delayed(Duration.zero);
    connected = false;
    final leaving = audio.detach(owner);
    expect(audio.backgroundActive, isFalse);
    blocked.complete();
    await leaving;
    expect(await waiting, isFalse);
    expect(output.calls, ['start', 'stop']);
    expect(received, isEmpty);
  });

  test(
      'system transport applies local voice, converted speed and pitch, and rejects missing voices',
      () async {
    const channel = MethodChannel('flutter_tts');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final result = Completer<int>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'getVoices') {
        return [
          {'name': 'online-only', 'locale': 'zh-CN', 'network_required': '1'},
          {'name': 'cloud', 'locale': 'zh-CN'},
          {'name': 'unavailable', 'locale': 'en', 'features': 'notInstalled'},
          {'name': 'local', 'locale': 'zh-CN', 'network_required': '0'}
        ];
      }
      if (call.method == 'speak') return result.future;
      return 1;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final system = OnlineSpeechOutput();
    addTearDown(system.stop);
    expect(await system.voices(), [
      ['local', 'local', 'zh-CN']
    ]);
    final data = {
      'text': 'Local only',
      'volume': .35,
      'rate': 1.4,
      'pitch': .9,
      'voice': 'local'
    };
    final events = <String>[];
    await expectLater(
        system.start({...data, 'voice': 'missing'}, () => true, events.add),
        throwsStateError);
    expect(calls.any((call) => call.method == 'speak'), isFalse);
    await system.start(data, () => true, events.add);
    expect(calls.singleWhere((c) => c.method == 'setVoice').arguments,
        {'name': 'local', 'locale': 'zh-CN'});
    expect(calls.singleWhere((c) => c.method == 'setSpeechRate').arguments, .7);
    expect(calls.singleWhere((c) => c.method == 'setPitch').arguments, .9);
    expect(calls.singleWhere((c) => c.method == 'setVolume').arguments, .35);
    expect(
        calls.singleWhere((c) => c.method == 'speak').arguments, 'Local only');
    expect(events, isEmpty);
    await system.stop();
    result.complete(1);
    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
  });

  test(
      'a lock-screen skip replaces only the clip without dropping the media service',
      () async {
    await send('begin');
    await send('play');
    expect(
        await audio.receive(
            owner, {'id': 'reader', 'op': 'stop', 'replacing': true},
            current: () => connected, emit: (e) async => received.add(e)),
        isTrue);
    expect(output.calls.last, 'stop');
    expect(audio.backgroundActive, isTrue);
    expect(
        audio.playbackState.value.processingState, AudioProcessingState.ready);
    await send('begin', id: 'continued');
    await send('play', id: 'continued');
    await Future<void>.delayed(const Duration(milliseconds: 320));
    expect(audio.backgroundActive, isTrue);
    await audio.detach(owner);
    expect(audio.backgroundActive, isFalse);
  });

  test(
      'the audio plugin receives in-memory bytes, playback rate, pause and disposal once',
      () async {
    const prefix = 'xyz.luan/audioplayers';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final calls = <MethodCall>[];
    late String events;
    Future<void> emit(String event) => messenger.handlePlatformMessage(
        events,
        const StandardMethodCodec()
            .encodeSuccessEnvelope({'event': 'audio.$event', 'value': true}),
        (_) {});
    for (final suffix in ['.global', '.global/events']) {
      messenger.setMockMethodCallHandler(
          MethodChannel('$prefix$suffix'), (_) async => null);
    }
    messenger.setMockMethodCallHandler(const MethodChannel(prefix),
        (call) async {
      calls.add(call);
      if (call.method == 'create') {
        events = '$prefix/events/${call.arguments['playerId']}';
        messenger.setMockMethodCallHandler(
            MethodChannel(events), (_) async => null);
      } else if (call.method == 'setSourceBytes') {
        await emit('onPrepared');
      }
      return null;
    });
    final host = OnlineLibraryAudio.forTest(OnlineSpeechOutput());
    addTearDown(() => host.detach(owner));
    Future<bool> command(String op) => host.receive(
        owner,
        {
          'id': 'wave',
          'op': op,
          'turn': 1,
          'preview': true,
          'bytes': base64Encode([73, 68, 51, 2]),
          'mime': 'audio/mpeg',
          'volume': .35,
          'rate': 1.4
        },
        current: () => true,
        emit: (e) async => received.add(e));
    expect(await command('begin'), isTrue);
    expect(await command('play'), isTrue);
    expect(
        calls
            .singleWhere((c) => c.method == 'setSourceBytes')
            .arguments['bytes'],
        [73, 68, 51, 2]);
    expect(
        calls
            .singleWhere((c) => c.method == 'setPlaybackRate')
            .arguments['playbackRate'],
        1.4);
    expect(calls.any((c) => c.method == 'setSourceUrl'), isFalse);
    expect(received.single['event'], 'playing');
    await command('pause');
    await command('resume');
    await emit('onComplete');
    await Future<void>.delayed(Duration.zero);
    expect(received.map((e) => e['event']), ['playing', 'playing', 'ended']);
    await command('stop');
    expect(calls.where((c) => c.method == 'dispose'), hasLength(1));
  });
}
