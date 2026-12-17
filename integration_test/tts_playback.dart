import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/webView/in_app_epub_webview_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

/// The host sends HOME and SLEEP while the real media service and WebView
/// run. Stub only the speech plugin since AOSP images may have no voices.
void registerTtsPlaybackTest() {
  testWidgets('Android narration continues on Home and while asleep',
      (tester) async {
    final reader = EpubPlayerState();
    final ready = Completer<void>();
    await tester.pumpWidget(MaterialApp(
      home: InAppWebView(
        initialData: InAppWebViewInitialData(data: '''
          <!doctype html><body><script>
          let index = 0;
          function ttsHere() { return String(index) }
          function ttsNext() { return String(++index) }
          function ttsPrepare() { return String(index + 1) }
          </script></body>'''),
        onWebViewCreated: (controller) =>
            reader.webViewController = InAppEpubWebViewController(controller),
        onLoadStop: (_, __) {
          if (!ready.isCompleted) ready.complete();
        },
      ),
    ));
    for (var i = 0; i < 80 && !ready.isCompleted; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(ready.isCompleted, isTrue);
    expect(await reader.ttsPrepare(), '1');

    final spoken = <String>[];
    const channel = MethodChannel('flutter_tts');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'speak') {
        spoken.add(call.arguments['text'] as String);
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      return 1;
    });

    final oldService = Prefs().ttsService;
    await initAudioService();
    final handler = TtsHandler();
    addTearDown(() async {
      await handler.stop();
      await handler.switchTtsType(oldService);
      messenger.setMockMethodCallHandler(channel, null);
    });
    await handler.switchTtsType('system');
    await handler.init(reader.initTts, reader.ttsNext, reader.ttsPrev);
    unawaited(audioHandler.play());

    Future<void> waitFor(bool Function() check, String description) async {
      final timer = Stopwatch()..start();
      while (!check() && timer.elapsed < const Duration(seconds: 25)) {
        // Android does not deliver Flutter frames when the display is off.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(check(), isTrue, reason: description);
    }

    await waitFor(() => spoken.length >= 3, 'narration did not start');
    for (final event in ['HOME', 'SLEEP']) {
      debugPrint('ANX_TTS_$event');
      await waitFor(
          () => tester.binding.lifecycleState == AppLifecycleState.paused,
          'did not enter background during $event');
      final before = spoken.length;
      await waitFor(
          () => tester.binding.lifecycleState == AppLifecycleState.resumed,
          'did not resume after $event');
      expect(spoken.length - before, greaterThanOrEqualTo(2),
          reason: 'narration stalled during $event');
      expect(handler.isPlaying && handler.playbackState.value.playing, isTrue);
    }
    await audioHandler.pause();
    expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
    expect(handler.playbackState.value.playing, isFalse);
    expect(spoken, List.generate(spoken.length, (i) => '$i'));
    final count = spoken.length;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(spoken.length, count);
    unawaited(audioHandler.play());
    await waitFor(
        () => spoken.length >= count + 2, 'single play did not resume');
    expect(handler.isPlaying && handler.playbackState.value.playing, isTrue);
    final failed = spoken.last;
    await SystemTts().flutterTts.platformCallHandler(
        const MethodCall('speak.onError', 'simulated interruption'));
    expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
    expect(handler.playbackState.value.playing, isFalse);
    final retries = spoken.length;
    unawaited(audioHandler.play());
    await waitFor(() => spoken.length > retries, 'single play did not retry');
    expect(spoken[retries], failed);
    await audioHandler.stop();
    expect(handler.ttsStateNotifier.value, TtsStateEnum.stopped);
    await tester.pumpWidget(const SizedBox.shrink());
    debugPrint('Android background narration: PASS (simulated voice)');
  });
}
