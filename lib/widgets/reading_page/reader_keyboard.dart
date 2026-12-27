import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Bounds are in physical pixels. Null visibility means the IME is moving.
/// A terminal event comes from Android, independently of Flutter's last frame.
typedef KeyboardMotion = ({int upper, bool? visible});

class ReaderKeyboard {
  static const channel = MethodChannel('com.anxcye.anx_reader/keyboard');
  static final motion = ValueNotifier<KeyboardMotion?>(null);

  // Android can dispatch Back between the native start callback and the
  // first non-zero Flutter inset. Guard that frame as well as visible input.
  static bool get moving {
    final current = motion.value;
    return current != null && current.upper > 0 && current.visible == null;
  }

  static void listen() {
    channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'start':
          motion.value = (upper: call.arguments as int, visible: null);
        case 'end':
          final last = motion.value;
          if (last == null) return;
          motion.value = (upper: last.upper, visible: call.arguments as bool);
        case 'reset':
          motion.value = null;
      }
    });
  }
}
