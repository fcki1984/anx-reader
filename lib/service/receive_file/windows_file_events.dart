import 'dart:async';

import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

/// Receives file-open requests forwarded by the Windows runner's single
/// instance. The native side keeps requests until this bridge drains them.
abstract final class WindowsFileEvents {
  static const _channel =
      MethodChannel('com.anxcye.anx_reader/windows_file_events');
  static final _events = StreamController<List<String>>.broadcast(
      onListen: () => scheduleMicrotask(_flush));
  static final _waiting = <List<String>>[];
  static Future<List<String>>? _initializing;

  static Stream<List<String>> get files => _events.stream;

  /// The runner holds early requests until Dart is listening. Later
  /// messages are drained from the same queue, once per notification.
  static Future<List<String>> initialize({AnxPlatformEnum? platform}) {
    if ((platform ?? AnxPlatform.type) != AnxPlatformEnum.windows) {
      return Future.value(const []);
    }
    return _initializing ??= _start();
  }

  static Future<List<String>> _start() {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'filesAvailable') throw MissingPluginException();
      final blocked = LibraryWorkspace.transferBlocked;
      final paths = await _takePending();
      if (blocked || LibraryWorkspace.transferBlocked || paths.isEmpty) return;
      if (_events.hasListener) {
        _events.add(paths);
      } else {
        _waiting.add(paths);
      }
    });
    return _takePending();
  }

  @visibleForTesting
  static void resetForTest() {
    _channel.setMethodCallHandler(null);
    _initializing = null;
    _waiting.clear();
  }

  static Future<List<String>> _takePending() async {
    try {
      final result = await _channel.invokeListMethod<String>('takePending');
      return result?.where((path) => path.isNotEmpty).toList(growable: false) ??
          const [];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static void _flush() {
    if (LibraryWorkspace.transferBlocked) {
      _waiting.clear();
      return;
    }
    while (_events.hasListener && _waiting.isNotEmpty) {
      _events.add(_waiting.removeAt(0));
    }
  }
}
