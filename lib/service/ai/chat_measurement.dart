import 'package:flutter/foundation.dart';

/// Optional counters for the offline chat benchmark. No message content, IDs,
/// paths or attachment data cross this boundary. In release the hook is null.
typedef ChatSample = void Function(String event,
    {int? micros, int? bytes, int? index, int? length});

abstract final class ChatMeasurement {
  @visibleForTesting
  static ChatSample? onSample;
  static ChatSample? get record => kReleaseMode ? null : onSample;

  static Stopwatch? start() => record == null ? null : (Stopwatch()..start());
}
