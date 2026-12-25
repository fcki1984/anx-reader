import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

/// Run the same DOM fixtures in desktop Chromium and Android's actual
/// WebView. Only the test APK receives fixtures. The reader serves its own JS.
void registerPageCurlTest() {
  _registerFixture(
      'motion and turns', const String.fromEnvironment('EPUB_MOTION_TEST'),
      ownBridge: true);
  _registerFixture(
      'page turns', const String.fromEnvironment('EPUB_CURL_TEST'));
  _registerFixture('translation annotations',
      const String.fromEnvironment('EPUB_ANNOTATION_TEST'),
      ownBridge: true);
  _registerFixture(
      'narration chapters', const String.fromEnvironment('EPUB_NARRATION_TEST'),
      ownBridge: true);
  _registerFixture('sentence translation',
      const String.fromEnvironment('EPUB_SENTENCE_TEST'));
  _registerFixture(
      'passage navigation', const String.fromEnvironment('EPUB_PASSAGE_TEST'));
  _registerFixture(
      'chapter outline', const String.fromEnvironment('EPUB_OUTLINE_TEST'));
  _registerFixture(
      'focus reading', const String.fromEnvironment('EPUB_FOCUS_TEST'),
      captureFocus: true);
  _registerFixture(
      'touch and rotation', const String.fromEnvironment('EPUB_TOUCH_TEST'),
      nativeInput: true);
}

void _registerFixture(String name, String fixture,
    {bool captureFocus = false,
    bool ownBridge = false,
    bool nativeInput = false}) {
  if (fixture.isEmpty) return;
  testWidgets('EPUB $name in Android WebView', (tester) async {
    final server = Server();
    await server.start(portOverride: 0);
    addTearDown(server.stop);
    final bytes = base64Decode(fixture);
    final html = utf8
        .decode(bytes.first == 0x1f ? gzip.decode(bytes) : bytes)
        .replaceFirst('/* mixedChapterRule */ null',
            getDefaultChapterSplitRule().toJson())
        .replaceAll('../assets/foliate-js/', './');
    InAppWebViewController? webView;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: InAppWebView(
          // The focus fixture supplies its own bridge in both reader frames.
          // Android's document-start bridge must not replace its callbacks.
          initialSettings: InAppWebViewSettings(
              javaScriptBridgeEnabled: !captureFocus && !ownBridge),
          initialData: InAppWebViewInitialData(
            data: html,
            baseUrl: WebUri(
                'http://127.0.0.1:${server.port}/foliate-js/?style=%7B%7D'),
          ),
          onWebViewCreated: (controller) => webView = controller,
          onConsoleMessage: (_, message) =>
              debugPrint('WebView: ${message.message}'),
        ),
      ),
    ));
    final timer = Stopwatch()..start();
    var result = '';
    var captured = false;
    final inputs = <String>{};
    if (nativeInput) {
      final previous = tester.binding.shouldPropagateDevicePointerEvents;
      tester.binding.shouldPropagateDevicePointerEvents = true;
      addTearDown(() {
        tester.binding.shouldPropagateDevicePointerEvents = previous;
        debugPrint('ANX_SPREAD_DONE');
      });
    }
    while (timer.elapsed < const Duration(seconds: 60)) {
      await tester.pump(const Duration(milliseconds: 250));
      if (nativeInput) {
        final step = await webView?.evaluateJavascript(source: 'window.step');
        if (step is String && inputs.add(step)) {
          if (step == 'tap') {
            final center = tester.getCenter(find.byType(InAppWebView)) *
                tester.view.devicePixelRatio;
            debugPrint(
                'ANX_VIEW_TAP ${center.dx.round()} ${center.dy.round()}');
          } else if (step == 'landscape' || step == 'portrait') {
            debugPrint('ANX_SPREAD_${step.toUpperCase()}');
          }
        }
      }
      if (captureFocus &&
          !captured &&
          await webView?.evaluateJavascript(
                  source: 'window.focusReady === true') ==
              true) {
        // Hold the real WebView still for the host's Android screencap.
        debugPrint('ANX_FOCUS_VISIBLE');
        await tester.pump(const Duration(seconds: 3));
        await webView?.evaluateJavascript(source: 'window.focusChecked = true');
        captured = true;
      }
      final value = await webView?.evaluateJavascript(
        source: "document.body?.innerText || ''",
      );
      if (value is String &&
          (value.startsWith('PASS') || value.startsWith('FAIL'))) {
        result = value;
        break;
      }
    }
    await tester.pumpWidget(const SizedBox.shrink());
    expect(result, startsWith('PASS'),
        reason: result.isEmpty
            ? 'Timed out waiting for the $name fixture'
            : result);
    if (captureFocus) expect(captured, isTrue);
    debugPrint('Android WebView: $result');
  });
}
