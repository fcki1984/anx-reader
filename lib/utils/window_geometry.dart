import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/window_info.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:window_manager/window_manager.dart';

/// Store only settled geometry. Moving a window has no effect on a reader's
/// theme or synced preferences. Flush one final sample before native teardown.
class WindowGeometry with WindowListener {
  WindowGeometry(
      {Future<WindowInfo?> Function()? read,
      Future<void> Function(WindowInfo)? write})
      : _read = read ?? _nativeBounds,
        _write = write ?? Prefs().saveWindowInfo;

  final Future<WindowInfo?> Function() _read;
  final Future<void> Function(WindowInfo) _write;
  Timer? _timer;
  Future<void>? _pending;
  bool _closed = false;
  static Future<WindowInfo?> _nativeBounds() async {
    if (await windowManager.isMinimized()) return null;
    final bounds = await windowManager.getBounds();
    if (bounds.isEmpty || !bounds.isFinite) return null;
    return WindowInfo(
        x: bounds.left,
        y: bounds.top,
        width: bounds.width,
        height: bounds.height,
        isMaximized: await windowManager.isMaximized());
  }

  void _changed() {
    if (_closed) return;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 180), () {
      _pending = _save(_pending);
    });
  }

  Future<void> _save(Future<void>? previous) async {
    await previous;
    try {
      final current = await _read();
      if (current != null && current != Prefs().windowInfo) {
        await _write(current);
      }
    } catch (e) {
      AnxLog.warning('Cannot save desktop window bounds (${e.runtimeType})');
    }
  }

  Future<void> flush() {
    if (!_closed) {
      dispose();
      _pending = _save(_pending);
    }
    return _pending ?? Future.value();
  }

  void dispose() {
    _closed = true;
    _timer?.cancel();
  }

  @override
  void onWindowMoved() => _changed();
  @override
  void onWindowMaximize() => _changed();
  @override
  void onWindowUnmaximize() => _changed();
  @override
  void onWindowResized() => _changed();
}
