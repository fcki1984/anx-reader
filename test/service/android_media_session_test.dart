import 'dart:async';

import 'package:anx_reader/service/tts/android_media_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('com.anxcye.anx_reader/narration');

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('wait for Android before allowing playback', () async {
    var attempts = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'isPlaying');
      return ++attempts == 2;
    });
    final ready = AndroidMediaSession.waitForPlayback(() => true);
    expect(await ready, isTrue);
    expect(attempts, 2);
  });

  test('inactive Android session times out, later retry can recover', () async {
    var playing = false;
    messenger.setMockMethodCallHandler(channel, (_) async => playing);
    final ready = AndroidMediaSession.waitForPlayback(() => true);
    expect(await ready, isFalse);
    playing = true;
    expect(await AndroidMediaSession.waitForPlayback(() => true), isTrue);
  });

  test('a stop during an Android check invalidates a late acknowledgement',
      () async {
    final reply = Completer<bool>();
    var current = true;
    messenger.setMockMethodCallHandler(channel, (_) => reply.future);
    final ready = AndroidMediaSession.waitForPlayback(() => current);
    current = false;
    reply.complete(true);
    expect(await ready, isFalse);
  });
}
