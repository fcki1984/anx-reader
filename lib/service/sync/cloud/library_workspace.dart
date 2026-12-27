import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SavedCloudLibrary {
  const SavedCloudLibrary(this.scope, this.host, this.modified);
  final String scope;
  final String? host;
  final DateTime modified;
  String get shortId => scope.substring(0, 8);
}

/// The library is fixed before the first database, cache or provider opens.
/// Only the selector for the *next* process changes during a switch.
abstract final class LibraryWorkspace {
  static const _reserved = '__anxLibrary.';
  static const _next = '${_reserved}next';
  static String? _scope;
  static String? get scope => _scope;
  static bool get cloud => _scope != null;
  static bool _opened = false;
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
      }
      _opened = true;
    }
    return _WorkspacePreferences(raw, _scope);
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
        (config['deviceId'] ?? '').toString().isEmpty ||
        (config['token'] ?? '').toString().isEmpty) {
      throw const FormatException('Missing cloud library identity');
    }
    final raw = await SharedPreferences.getInstance();
    final prefs = _WorkspacePreferences(raw, target);
    final source = _WorkspacePreferences(raw, _scope);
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
        !await prefs.setBool('cloudSyncEnabled', true) ||
        !await raw.setString(_next, target)) {
      throw const FileSystemException('Cannot save library selection');
    }
    restartRequired.value = true;
  }

  // Only a display label is retained on sign-out. It cannot authorize a
  // request. Older workspaces are discovered from their actual directories.
  static Future<List<SavedCloudLibrary>> savedLibraries(
      {Directory? supportRoot}) async {
    final parent = Directory(p.join(
        (supportRoot ?? await getApplicationSupportDirectory()).path,
        'anx-cloud'));
    if (!parent.existsSync() || FileSystemEntity.isLinkSync(parent.path))
      return [];
    final raw = await SharedPreferences.getInstance();
    final copies = <SavedCloudLibrary>[];
    await for (final child in parent.list(followLinks: false)) {
      if (child is! Directory) continue;
      final scope = p.basename(child.path);
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(scope)) continue;
      final db = File(p.join(child.path, 'databases', 'app_database.db'));
      if (FileSystemEntity.isLinkSync(db.parent.path) ||
          FileSystemEntity.isLinkSync(db.path) ||
          !await db.exists() ||
          await db.length() == 0) continue;
      var label = raw.getString('${_reserved}label.$scope');
      if (label == null) {
        final saved =
            _WorkspacePreferences(raw, scope).getString('anxCloudInfo');
        if (saved != null) {
          try {
            final c = jsonDecode(saved);
            if (c is Map<String, dynamic> && identity(c) == scope)
              label = Uri.parse(c['url']).authority;
          } on FormatException {
            /* A missing display label does not hide a copy. */
          }
        }
      }
      copies.add(SavedCloudLibrary(scope, label, (await db.stat()).modified));
    }
    copies.sort((a, b) => a.modified == b.modified
        ? a.scope.compareTo(b.scope)
        : b.modified.compareTo(a.modified));
    return copies;
  }

  static Future<void> scheduleOffline(String scope,
      {Directory? supportRoot}) async {
    if (switching ||
        scope == _scope ||
        !(await savedLibraries(supportRoot: supportRoot))
            .any((e) => e.scope == scope)) {
      throw StateError('Saved library unavailable');
    }
    final raw = await SharedPreferences.getInstance();
    final target = _WorkspacePreferences(raw, scope);
    if (!await target.setBool('cloudSyncEnabled', false) ||
        !await raw.setString(_next, scope)) {
      throw const FileSystemException('Cannot open saved library');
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
    return Directory(p.join(root.path, 'anx-cloud', _scope!))
        .create(recursive: true);
  }

  static Future<Directory> support() async =>
      directory(await getApplicationSupportDirectory());

  @visibleForTesting
  static void simulateRestart() {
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
