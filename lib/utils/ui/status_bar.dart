import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

void hideStatusBar() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: [],
  );
}

void showStatusBar() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: SystemUiOverlay.values,
  );
}

void showStatusBarWithoutResize() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.edgeToEdge,
  );
}

void onlyStatusBar() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: [
      SystemUiOverlay.top,
    ],
  );
}

/// The previous reader can be disposing while a new one is already visible.
/// Only the current owner may restore the bars when leaving a reader.
abstract final class ReaderSystemBars {
  static Object? _owner;

  static void enter(Object owner, {required bool immersive}) {
    _owner = owner;
    if (immersive) {
      hideStatusBar();
    } else {
      showStatusBarWithoutResize();
    }
  }

  static void hideChrome(Object owner, {required bool openingDirectory}) {
    if (!identical(_owner, owner)) return;
    if (openingDirectory && defaultTargetPlatform == TargetPlatform.android) {
      return;
    }
    hideStatusBar();
  }

  /// Android may use the first edge gesture just to reveal an immersive
  /// navigation bar. Keep the system's Back gesture available for the
  /// lifetime of the directory, without resizing the page behind it.
  static void directory(Object owner,
      {required bool open, required bool immersive}) {
    if (!identical(_owner, owner) ||
        defaultTargetPlatform != TargetPlatform.android) {
      return;
    }
    if (open || !immersive) {
      showStatusBarWithoutResize();
    } else {
      hideStatusBar();
    }
  }

  static void leave(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    showStatusBar();
  }
}
