import 'dart:async';

import 'package:flutter/services.dart';

/// AudioService publishes PlaybackState asynchronously. The Dart stream can
/// already say "playing" when Android has rejected the media controls.
class AndroidMediaSession {
  static const _channel = MethodChannel('com.anxcye.anx_reader/narration');

  static Future<bool> isPlaying() async {
    try {
      return await _channel
              .invokeMethod<bool>('isPlaying')
              .timeout(const Duration(milliseconds: 500)) ??
          false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } on TimeoutException {
      return false;
    }
  }

  /// Usually one platform round trip. A pause/stop wins even if a pending
  /// platform check later reports success.
  static Future<bool> waitForPlayback(bool Function() current) async {
    final elapsed = Stopwatch()..start();
    while (current() && elapsed.elapsed < const Duration(seconds: 1)) {
      if (await isPlaying()) return current();
      if (!current()) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return false;
  }
}
