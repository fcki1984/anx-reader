import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

// Target SDK 36 enforces edge-to-edge. Control visibility separately from
// layout, without entering immersive navigation or intercepting Android Back.
const _readerBars = OptionalMethodChannel('com.anxcye.anx_reader/reader_bars');

void hideStatusBar() {
  if (defaultTargetPlatform == TargetPlatform.android) {
    _readerBars.invokeMethod<void>('setStatusHidden', true);
    return;
  }
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
}

void showStatusBar() {
  if (defaultTargetPlatform == TargetPlatform.android) {
    _readerBars.invokeMethod<void>('setStatusHidden', false);
    return;
  }
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: SystemUiOverlay.values,
  );
}

void showStatusBarWithoutResize() {
  if (defaultTargetPlatform == TargetPlatform.android) {
    showStatusBar();
    return;
  }
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
}

void onlyStatusBar() {
  SystemChrome.setEnabledSystemUIMode(
    SystemUiMode.manual,
    overlays: [SystemUiOverlay.top],
  );
}

/// The previous reader can be disposing while a new one is already visible.
/// Only the current owner may restore the bars when leaving a reader.
abstract final class ReaderSystemBars {
  static Object? _owner;

  static void enter(Object owner, {required bool immersive}) {
    _owner = owner;
    chrome(owner, visible: !immersive);
  }

  // The directory, including its closing animation, never changes the bars.
  static void chrome(Object owner, {required bool visible}) {
    if (!identical(_owner, owner)) return;
    if (visible) {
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
