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

  static void leave(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    showStatusBar();
  }
}
