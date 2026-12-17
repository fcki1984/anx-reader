import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/utils/webView/epub_webview_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Controller extends Fake implements EpubWebViewController {
  @override
  Future<dynamic> evaluate(String source) async => 'next';

  @override
  Future<EpubJavaScriptResult> callAsyncJavaScript(
      {required String functionBody}) async {
    expect(functionBody, contains('ttsHere()'));
    return const EpubJavaScriptResult(value: 'first');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_tts');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late SystemTts engine;
  late Completer<int> utterance;
  late List<String> spoken;
  late int advances;
  late Completer<String> next;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    engine = SystemTts.androidForTesting();
    spoken = [];
    advances = 0;
    next = Completer<String>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setQueueMode') expect(call.arguments, 0);
      if (call.method == 'awaitSpeakCompletion') expect(call.arguments, true);
      if (call.method == 'speak') {
        final args = call.arguments;
        spoken.add(args is Map ? args['text'] as String : args as String);
        utterance = Completer<int>();
        return utterance.future;
      }
      if (call.method == 'stop' &&
          spoken.isNotEmpty &&
          !utterance.isCompleted) {
        utterance.complete(0);
      }
      return 1;
    });
    final reader = EpubPlayerState()..webViewController = _Controller();
    await engine.init(reader.initTts, () async {
      advances++;
      return next.future;
    }, () async => 'previous');
  });

  tearDown(() async {
    await engine.stop();
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('Android finishes each highlighted portion before turning', () async {
    final playback = engine.speak();
    await pumpEventQueue();
    expect(spoken, ['first']);
    expect(advances, 0);
    utterance.complete(1);
    next.complete('next');
    await pumpEventQueue();
    expect(spoken, ['first', 'next']);
    expect(advances, 1);
    await engine.pause();
    await playback;
    expect(engine.ttsStateNotifier.value, TtsStateEnum.paused);
    final resumed = engine.resume();
    await pumpEventQueue();
    expect(spoken, ['first', 'next', 'next']);
    expect(advances, 1);
    await engine.stop();
    await resumed;
    expect(engine.ttsStateNotifier.value, TtsStateEnum.stopped);
  });

  test('pause during a page turn resumes the pending text once', () async {
    final playback = engine.speak();
    await pumpEventQueue();
    utterance.complete(1);
    await pumpEventQueue();
    expect(advances, 1);
    await engine.pause();
    final resumed = engine.resume();
    next.complete('next');
    await pumpEventQueue();
    expect(spoken, ['first', 'next']);
    expect(advances, 1);
    await engine.stop();
    await Future.wait([playback, resumed]);
  });

  test('stopping discards a late page result', () async {
    final playback = engine.speak();
    await pumpEventQueue();
    utterance.complete(1);
    await pumpEventQueue();
    await engine.stop();
    next.complete('stale');
    await playback;
    expect(spoken, ['first']);
    expect(engine.isPlaying, isFalse);
  });

  test('EPUB preview reads raw WebView text without advancing', () async {
    final reader = EpubPlayerState()..webViewController = _Controller();
    expect(await reader.ttsPrepare(), 'next');
  });
}
