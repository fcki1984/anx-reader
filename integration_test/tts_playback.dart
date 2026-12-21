import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/tts/models/tts_sentence.dart';
import 'package:anx_reader/service/tts/narration.dart';
import 'package:anx_reader/service/tts/openai_tts_backend.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/service/tts/android_media_session.dart';
import 'package:anx_reader/service/tts/base_tts.dart';
import 'package:anx_reader/service/tts/system_tts.dart';
import 'package:anx_reader/service/tts/tts_handler.dart';
import 'package:anx_reader/utils/webView/in_app_epub_webview_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _NarrationReader extends Fake implements ActiveReaderBridge {
  _NarrationReader(this.reader);

  final EpubPlayerState reader;
  @override
  final book = Book.mock()..coverPath = 'cover/no-cover.png';
  @override
  String get chapterTitle => 'Background playback';
  @override
  void ttsStop() => reader.ttsStop();
  @override
  Future<void> ttsHighlightByLocation(String location) =>
      reader.ttsHighlightByCfi(location);
  @override
  Future<List<TtsSentence>> ttsCollectDetails({
    int count = 1,
    bool includeCurrent = false,
    int offset = 1,
  }) =>
      reader.ttsCollectDetails(
          count: count, includeCurrent: includeCurrent, offset: offset);
}

// Self-generated MPEG-1 Layer III mono tone, 32 kHz at 32 kb/s. Each
// 144-byte frame has two granules with a single non-zero coefficient in
// Huffman codebook 1 (eleven zero pairs then +1,0). Ten frames give 360 ms.
Uint8List _tone() {
  const data = [
    0xff,
    0xfb,
    0x18,
    0xc0,
    0x00,
    0x00,
    0x00,
    0x38,
    0x19,
    0x7c,
    0x00,
    0x84,
    0x20,
    0x00,
    0x07,
    0x03,
    0x2f,
    0x80,
    0x10,
    0x84,
    0x00,
    0xff,
    0xeb,
    0xff,
    0xa0
  ];
  final bytes = Uint8List(144 * 10);
  for (var offset = 0; offset < bytes.length; offset += 144) {
    bytes.setAll(offset, data);
  }
  return bytes;
}

/// The host sends HOME and SLEEP while the real media service and WebView
/// run. AOSP may have no voices, so simulate the system voice, then test
/// both OpenAI request formats with a real decoder and offline responses.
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
          function ttsHere() { index = 0; return String(index) }
          function ttsNext() { return String(++index) }
          function ttsPrepare() { return String(index + 1) }
          function ttsCollectDetails(count) {
            // Short sections require several real WebView refills.
            return Array.from({length: Math.min(count, 7)}, (_, i) =>
              ({text: String(index+i), cfi: 'p'+(index+i)}))
          }
          function ttsHighlightByCfi(cfi, visible) {
            if (visible && document.hidden) return new Promise(() => {})
            index = Number(cfi.slice(1))
            return true
          }
          function ttsStop() {}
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
    final oldConfig = Prefs().getOnlineTtsConfig('openai');
    final active = _NarrationReader(reader);
    ActiveReaderRegistry.attach(active);
    await initAudioService();
    final handler = TtsHandler();
    addTearDown(() async {
      ActiveReaderRegistry.detach(active);
      await handler.close(active);
      OpenAiTtsProvider().saveConfig(oldConfig);
      await handler.switchTtsType(oldService);
      messenger.setMockMethodCallHandler(channel, null);
    });
    await handler.switchTtsType('system');
    Narration book(ReadPassage next) => Narration(
          owner: active,
          book: active.book,
          chapter: () => active.chapterTitle,
          locate: reader.initTts,
          next: next,
          previous: reader.ttsPrev,
          collect: (count) =>
              active.ttsCollectDetails(count: count, includeCurrent: true),
          highlight: active.ttsHighlightByLocation,
          clear: active.ttsStop,
        );
    unawaited(handler.open(book(reader.ttsNext)));

    Future<void> waitFor(bool Function() check, String description) async {
      final timer = Stopwatch()..start();
      while (!check() && timer.elapsed < const Duration(seconds: 25)) {
        // Android does not deliver Flutter frames when the display is off.
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(check(), isTrue, reason: description);
    }

    await waitFor(() => spoken.length >= 3, 'narration did not start');
    Future<void> background(int Function() completed) async {
      for (final event in ['HOME', 'SLEEP']) {
        debugPrint('ANX_TTS_$event');
        await waitFor(
            () => tester.binding.lifecycleState == AppLifecycleState.paused,
            'did not enter background during $event');
        final before = completed();
        await Future<void>.delayed(const Duration(milliseconds: 750));
        expect(await AndroidMediaSession.isPlaying(), isTrue,
            reason: 'Android media session lost during $event');
        await waitFor(
            () => tester.binding.lifecycleState == AppLifecycleState.resumed,
            'did not resume after $event');
        expect(completed() - before, greaterThanOrEqualTo(2),
            reason: 'narration stalled during $event');
        expect(
            handler.isPlaying && handler.playbackState.value.playing, isTrue);
      }
    }

    Future<void> checkReleased(String action) async {
      await waitFor(() => !handler.playbackState.value.playing, action);
      // Give the host time to inspect the live Android stack before replay.
      await Future<void>.delayed(const Duration(milliseconds: 350));
      expect(await AndroidMediaSession.isPlaying(), isFalse);
      debugPrint('ANX_TTS_RELEASED $action');
      await Future<void>.delayed(const Duration(seconds: 2));
    }

    await background(() => spoken.length);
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
    await checkReleased('manual stop');
    await handler.preview('sample only', null);
    expect(spoken.last, 'sample only');
    await checkReleased('standalone sample');
    unawaited(handler.open(book(() async => ''), restart: true));
    await waitFor(() => spoken.last == '0', 'start finite narration');
    await waitFor(() => handler.ttsStateNotifier.value == TtsStateEnum.stopped,
        'natural completion');
    await checkReleased('natural completion');
    final beforeExit = spoken.length;
    unawaited(handler.open(book(reader.ttsNext), restart: true));
    await waitFor(() => spoken.length > beforeExit, 'playing before exit');
    handler.timer.setMinutes(10);
    await handler.close(active);
    expect(handler.timer.value, 0);
    await checkReleased('reader exit');
    final beforeTimer = spoken.length;
    unawaited(handler.open(book(reader.ttsNext)));
    await waitFor(() => spoken.length > beforeTimer, 'playing before timer');
    handler.timer.setMinutes(1);
    debugPrint('ANX_TTS_EXPIRE');
    await waitFor(
        () => tester.binding.lifecycleState == AppLifecycleState.paused,
        'background before expiry');
    await Future<void>.delayed(const Duration(seconds: 61));
    expect(handler.ttsStateNotifier.value, TtsStateEnum.stopped);
    expect(handler.timer.value, 0);
    expect(await AndroidMediaSession.isPlaying(), isFalse);
    await waitFor(
        () => tester.binding.lifecycleState == AppLifecycleState.resumed,
        'wake after expiry');
    final afterTimer = spoken.length;
    await handler.open(book(reader.ttsNext));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(spoken.length, afterTimer);
    expect(handler.timer.value, 0);
    debugPrint(
        'Android background narration: PASS (simulated voice and expiry)');

    final mp3 = _tone();
    await handler.switchTtsType('openai');
    for (final chat in [false, true]) {
      final completed = <int>[];
      var advances = 0;
      final requests = <int>[];
      final route = chat ? 'chat/completions' : 'audio/speech';
      OpenAiTtsProvider().saveConfig({
        'url': 'https://reader.invalid/v1/$route',
        'model': 'fixture-${DateTime.now().microsecondsSinceEpoch}',
        'voice': 'tone',
      });
      final online = book(() async {
        advances++;
        final next = await reader.ttsNext();
        completed.add(int.parse(next) - 1);
        return next;
      });
      await http.runWithClient(() async {
        // Recreate the failed Android acknowledgement before either protocol
        // has fetched a clip. Retry must start at the untouched cursor.
        const media = MethodChannel('com.anxcye.anx_reader/narration');
        messenger.setMockMethodCallHandler(media, (_) async => false);
        try {
          await handler
              .open(online, restart: true)
              .timeout(const Duration(seconds: 4));
          expect(handler.ttsStateNotifier.value, TtsStateEnum.paused);
          expect(handler.playbackState.value.playing, isFalse);
          expect(requests, isEmpty);
          expect(advances, 0);
        } finally {
          messenger.setMockMethodCallHandler(media, null);
        }
        debugPrint('Android narration: PASS no fetch on failed start ($route)');
        final playing = audioHandler.play();
        try {
          await waitFor(
              () => completed.length >= 2, 'MediaPlayer did not start');
          await background(() => completed.length);
          expect(completed, List.generate(completed.length, (i) => i));
          expect(requests.length, greaterThan(7));
          expect(requests.toSet().length, requests.length);
          expect(requests.length, lessThanOrEqualTo(completed.length + 11));
          // Count entry separately. At the end of each seven-sentence
          // window the last advance can still be waiting on the WebView.
          final count = advances;
          await audioHandler.pause();
          expect(handler.isPlaying, isFalse);
          expect(handler.playbackState.value.playing, isFalse);
          expect(advances, count, reason: 'advanced while pausing $route');
          if (completed.length != count) {
            debugPrint(
                'Android narration: $route finishing a pending WebView advance');
            await waitFor(
                () => completed.length == count, 'WebView transition');
          }
          await Future<void>.delayed(const Duration(milliseconds: 750));
          expect(advances, count,
              reason: 'started a new sentence while paused');
          expect(completed.length, count);
          expect(handler.isPlaying, isFalse);
          await audioHandler.play();
          await waitFor(() => completed.length > count, 'MediaPlayer resume');
          expect(completed, List.generate(completed.length, (i) => i));
          debugPrint(
              'Android MediaPlayer pause: PASS ($route, no advance, single resume)');
        } finally {
          await audioHandler.stop();
          await playing;
        }
      },
          () => MockClient((request) async {
                final body = jsonDecode(request.body);
                final id = int.parse(
                    chat ? body['messages'].last['content'] : body['input']);
                requests.add(id);
                if (chat) {
                  return http.Response(
                      jsonEncode({
                        'audio': {'data': base64Encode(mp3)}
                      }),
                      200,
                      headers: {'content-type': 'application/json'});
                }
                return http.Response.bytes(mp3, 200,
                    headers: {'content-type': 'audio/mpeg'});
              }));
      debugPrint('Android MediaPlayer background narration: PASS '
          '($route, ${completed.length} completed clips, offline audio)');
    }
    await checkReleased('online stop');
    OpenAiTtsProvider().saveConfig({
      'url': 'https://reader.invalid/v1/audio/speech',
      'model': 'failure-${DateTime.now().microsecondsSinceEpoch}',
    });
    await http.runWithClient(
      () => handler.open(book(reader.ttsNext), restart: true),
      () => MockClient((_) async => http.Response('offline', 400)),
    );
    expect(handler.ttsStateNotifier.value, TtsStateEnum.stopped);
    await checkReleased('synthesis failure');
    await handler.close(active);
    // Real Foliate rendition and real Android media controls. Only the voice
    // is simulated, so we can record exactly what was handed to the engine.
    const fixture = String.fromEnvironment('EPUB_NARRATION_TEST');
    final html = utf8
        .decode(gzip.decode(base64Decode(fixture)))
        .replaceAll('../assets/foliate-js/', './');
    final server = Server();
    await server.start(portOverride: 0);
    addTearDown(server.stop);
    Future<void> render() async {
      final loaded = Completer<void>();
      await tester.pumpWidget(MaterialApp(
        home: InAppWebView(
          key: UniqueKey(),
          initialData: InAppWebViewInitialData(
              data: html,
              baseUrl: WebUri(
                  'http://127.0.0.1:${server.port}/foliate-js/?style=%7B%7D&long&bundle')),
          onWebViewCreated: (controller) {
            reader.webViewController = InAppEpubWebViewController(controller);
            loaded.complete();
          },
        ),
      ));
      for (var i = 0; i < 160; i++) {
        await tester.pump(const Duration(milliseconds: 125));
        if (loaded.isCompleted &&
            await reader.webViewController
                    .evaluate('window.narrationReady === true') ==
                true) {
          return;
        }
      }
      fail('Long EPUB did not open');
    }

    await render();
    await handler.switchTtsType('system');
    final boundary = Completer<void>();
    final resumed = Completer<void>();
    final sentences = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'speak') return 1;
      final text = call.arguments['text'] as String;
      sentences.add(text);
      if (text == '“第144句。”') {
        if (!boundary.isCompleted) {
          boundary.complete();
          await resumed.future;
        } else {
          await Future<void>.delayed(const Duration(seconds: 5));
        }
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 65));
      }
      return 1;
    });
    unawaited(handler.open(book(reader.ttsNext)));
    await waitFor(() => sentences.isNotEmpty, 'long EPUB did not start');
    debugPrint('ANX_TTS_LONG_LOCK');
    await waitFor(
        () => tester.binding.lifecycleState == AppLifecycleState.paused,
        'screen did not turn off');
    final lockedAt = sentences.length;
    expect(lockedAt, lessThan(128));
    await waitFor(
        () => boundary.isCompleted, 'locked refill or chapter stalled');
    expect(tester.binding.lifecycleState, AppLifecycleState.paused);
    expect(sentences, List.generate(145, (i) => '“第$i句。”'));
    expect(await AndroidMediaSession.isPlaying(), isTrue);
    debugPrint('ANX_TTS_LONG_PAUSE');
    await waitFor(() => handler.ttsStateNotifier.value == TtsStateEnum.paused,
        'lock screen pause failed');
    resumed.complete();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(sentences.length, 145);
    expect(handler.playbackState.value.playing, isFalse);
    expect(await AndroidMediaSession.isPlaying(), isFalse);
    debugPrint('ANX_TTS_LONG_PLAY');
    await waitFor(() => sentences.length > 145, 'lock screen play failed');
    expect(sentences.last, '“第144句。”');
    expect(await AndroidMediaSession.waitForPlayback(() => handler.isPlaying),
        isTrue);
    expect(tester.binding.lifecycleState, AppLifecycleState.paused);
    await handler.pause();
    debugPrint('ANX_TTS_LONG_WAKE');
    await waitFor(
        () => tester.binding.lifecycleState == AppLifecycleState.resumed,
        'long EPUB did not resume');
    await tester.pump(const Duration(milliseconds: 500));
    final detail = await reader.ttsCurrentDetail();
    expect(detail?.text, sentences.last);
    final location = detail!.cfi!;
    expect(await reader.webViewController.evaluate('reader.view.oldValue'),
        location);
    await handler.close(active);
    await render();
    await reader.webViewController.callAsyncJavaScript(
        functionBody: 'await reader.view.goTo(${jsonEncode(location)})');
    expect(await reader.initTts(fromCfi: location), sentences.last);
    expect((await reader.ttsCurrentDetail())?.cfi, location);
    reader.ttsStop();
    debugPrint('Android locked Foliate: PASS (locked after $lockedAt, '
        '128 boundary, next chapter, pause/play, highlight and CFI reopen)');
    ActiveReaderRegistry.detach(active);
    await tester.pumpWidget(const SizedBox.shrink());
  }, timeout: const Timeout(Duration(minutes: 7)));
}
