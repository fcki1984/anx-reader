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

  Future<void> _save(Future<void>? previous, {bool closing = false}) async {
    await previous;
    try {
      final current = await _read();
      if (current != null && current != Prefs().windowInfo) {
        await _write(current);
      }
    } catch (e) {
      // The bounded shutdown step must report a failed final write as such.
      if (closing) rethrow;
      AnxLog.warning('Cannot save desktop window bounds (${e.runtimeType})');
    }
  }

  Future<void> flush() {
    if (!_closed) {
      dispose();
      _pending = _save(_pending, closing: true);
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

/// 执行一步关闭清理：记录耗时、设置超时；返回是否在超时内完成。
Future<bool> runWindowCloseStep(
  String name,
  Future<void> Function() action,
  Duration timeout,
) async {
  final stopwatch = Stopwatch()..start();
  try {
    await action().timeout(timeout);
    AnxLog.info(
        'onWindowClose: $name done in ${stopwatch.elapsedMilliseconds}ms');
    return true;
  } catch (e) {
    AnxLog.warning('onWindowClose: $name failed or timed out after '
        '${stopwatch.elapsedMilliseconds}ms (${e.runtimeType})');
    return false;
  }
}
