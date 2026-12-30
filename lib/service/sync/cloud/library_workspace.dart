import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The library is fixed before the first database, cache or provider opens.
/// Only the selector for the *next* process changes during a switch.
abstract final class LibraryWorkspace {
  static const _reserved = '__anxLibrary.';
  static const _next = '${_reserved}next';
  static String? _scope;
  static String? get scope => _scope;
  static bool get cloud => _scope != null;
  static bool _opened = false;
  static bool _application = false;
  static bool get onlineLibrary => _application && cloud;

  /// Call before any plugin reads preferences. A cloud selector only authorizes
  /// contacting a server, never mounting a previous offline replica.
  static Future<void> startApplication() async {
    if (_opened) throw StateError('Library preferences already in use');
    _application = true;
    open(await SharedPreferences.getInstance());
  }

  static String? _profile(String? key) =>
      _application && key != null ? 'online.$key' : key;

  static final restartRequired = ValueNotifier(false);
  static bool get switching => restartRequired.value;
  static bool revokePending = false;
  static bool _preparing = false;
  static bool get transferBlocked => switching || _preparing;

  /// Hold new transfers during preview, authentication and logout. Acquiring
  /// is synchronous so there is no gap between the busy check and the hold.
  static bool beginChange({required bool busy}) {
    if (busy || transferBlocked) return false;
    _preparing = true;
    return true;
  }

  static void finishChange() => _preparing = false;
  static bool reserved(String key) => key.startsWith(_reserved);

  static String? identity(Map<String, dynamic> config) {
    final url = (config['url'] ?? '')
        .toString()
        .trim()
        .replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(url);
    final id = config['libraryId']?.toString().trim() ?? '';
    final generation = config['generation']?.toString().trim() ?? '';
    if (uri == null ||
        !{'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        id.isEmpty ||
        generation.isEmpty) {
      return null;
    }
    return sha256
        .convert(utf8.encode(jsonEncode([url, id, generation])))
        .toString();
  }

  static SharedPreferences open(SharedPreferences raw) {
    if (!_opened) {
      final next = raw.get(_next);
      if (next is String && RegExp(r'^[0-9a-f]{64}$').hasMatch(next)) {
        _scope = next;
      } else if (_application && raw.containsKey(_next)) {
        // A damaged selection is not permission to open the local library.
        _scope = 'invalid-selection';
      }
      _opened = true;
    }
    return _WorkspacePreferences(raw, _profile(_scope));
  }

  static bool owns(Map<String, dynamic> config) =>
      cloud && !switching && identity(config) == _scope;

  static Future<String> deviceId() async {
    final raw = await SharedPreferences.getInstance();
    const key = '${_reserved}device';
    final stored = raw.getString(key);
    if (stored != null) return stored;
    final id = const Uuid().v4();
    if (!await raw.setString(key, id)) {
      throw const FileSystemException('Cannot save device ID');
    }
    return id;
  }

  // The chosen name belongs to the target workspace even before its first
  // launch. Never write it into the library currently open during login.
  static Future<String?> deviceName(String scope) async =>
      (await SharedPreferences.getInstance())
          .getString('${_reserved}deviceName.$scope');

  static Future<void> saveDeviceName(String scope, String name) async {
    final raw = await SharedPreferences.getInstance();
    if (!await raw.setString('${_reserved}deviceName.$scope', name)) {
      throw const FileSystemException('Cannot save device name');
    }
  }

  static Future<void> scheduleCloud(Map<String, dynamic> config,
      {String? deviceName}) async {
    final target = identity(config);
    if (target == null ||
        const ['url', 'libraryId', 'generation', 'deviceId', 'token']
            .any((key) => config[key] is! String || (config[key] as String).trim().isEmpty)) {
      throw const FormatException('Missing cloud library identity');
    }
    final raw = await SharedPreferences.getInstance();
    final prefs = _WorkspacePreferences(raw, _profile(target));
    final source = _WorkspacePreferences(raw, _profile(_scope));
    // Only the cloud certificate explicitly accepted for this host and port.
    // Never inherit another endpoint's exception or a global trust switch.
    const trust = 'localTrustedCertificate.v1';
    final uri = Uri.parse(config['url']);
    if (uri.scheme == 'https' && source.getString(trust) != null) {
      final key = '${uri.host.toLowerCase()}:${uri.port}';
      Map<String, dynamic> readPins(SharedPreferences values) {
        try {
          final data = jsonDecode(values.getString(trust) ?? '{}');
          if (data is Map<String, dynamic>) return data;
        } on FormatException {/* ignore corrupt exceptions */}
        return {};
      }

      final pins = readPins(source)['anx-cloud'];
      final fingerprint = pins is Map ? pins[key] : null;
      if (fingerprint is String &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(fingerprint)) {
        final stored = readPins(prefs);
        final old = stored['anx-cloud'];
        stored['anx-cloud'] = {if (old is Map) ...old, key: fingerprint};
        if (!await prefs.setString(trust, jsonEncode(stored))) {
          throw const FileSystemException('Cannot save cloud certificate');
        }
      }
    }
    if (deviceName != null && deviceName.trim().isNotEmpty) {
      await saveDeviceName(target, deviceName.trim());
    }
    if (!await raw.setString('${_reserved}label.$target', uri.authority) ||
        !await prefs.setString('anxCloudInfo', jsonEncode(config)) ||
        (!_application && !await prefs.setBool('cloudSyncEnabled', true)) ||
        !await raw.setString(_next, target)) {
      throw const FileSystemException('Cannot save library selection');
    }
    restartRequired.value = true;
  }

  static Future<void> scheduleLocal() async {
    final raw = await SharedPreferences.getInstance();
    if (!await raw.remove(_next)) {
      throw const FileSystemException('Cannot save library selection');
    }
    restartRequired.value = true;
  }

  static Future<Directory> directory(Directory root) async {
    if (!cloud) return root;
    return Directory(p.join(
            root.path, onlineLibrary ? 'anx-online' : 'anx-cloud', _scope!))
        .create(recursive: true);
  }

  static Future<Directory> support() async =>
      directory(await getApplicationSupportDirectory());

  @visibleForTesting
  static void simulateRestart() {
    _application = false;
    _scope = null;
    restartRequired.value = false;
    revokePending = false;
    _preparing = false;
    _opened = false;
  }
}

/// Keep old local keys and paths untouched on upgrade. Neither a ZIP export
/// nor a server-supplied key can enumerate or address a different workspace.
final class _WorkspacePreferences implements SharedPreferences {
  _WorkspacePreferences(this._raw, String? scope)
      : _prefix = scope == null ? '' : '${LibraryWorkspace._reserved}$scope.';
  final SharedPreferences _raw;
  final String _prefix;
  String _key(String key) {
    if (LibraryWorkspace.reserved(key)) {
      throw ArgumentError('Reserved preference');
    }
    // Device transport and version acknowledgement are local to the
    // installation and are never exported as shared library preferences.
    if (const {
      'lastAppVersion',
      'httpProxyEnabled',
      'httpProxyHost',
      'httpProxyPort',
      'httpProxyTestUrl'
    }.contains(key)) return key;
    return '$_prefix$key';
  }

  @override
  Set<String> getKeys() => {
        for (final key in _raw.getKeys())
          if (key.startsWith(_prefix) &&
              !LibraryWorkspace.reserved(key.substring(_prefix.length)))
            key.substring(_prefix.length),
      };
  @override
  Object? get(String key) => _raw.get(_key(key));
  @override
  bool containsKey(String key) => _raw.containsKey(_key(key));
  @override
  String? getString(String key) => _raw.getString(_key(key));
  @override
  List<String>? getStringList(String key) => _raw.getStringList(_key(key));
  @override
  bool? getBool(String key) => _raw.getBool(_key(key));
  @override
  double? getDouble(String key) => _raw.getDouble(_key(key));
  @override
  int? getInt(String key) => _raw.getInt(_key(key));
  @override
  Future<bool> setString(String key, String value) =>
      _raw.setString(_key(key), value);
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _raw.setStringList(_key(key), value);
  @override
  Future<bool> setBool(String key, bool value) =>
      _raw.setBool(_key(key), value);
  @override
  Future<bool> setInt(String key, int value) => _raw.setInt(_key(key), value);
  @override
  Future<bool> setDouble(String key, double value) =>
      _raw.setDouble(_key(key), value);
  @override
  Future<bool> remove(String key) => _raw.remove(_key(key));
  @override
  Future<bool> clear() async {
    for (final key in getKeys()) {
      if (!await remove(key)) return false;
    }
    return true;
  }

  @override
  Future<void> reload() => _raw.reload();
  @override
  Future<bool> commit() async => true;
}
