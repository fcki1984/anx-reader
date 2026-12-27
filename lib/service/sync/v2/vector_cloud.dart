import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

/// Consent belongs to this device and this Anx Cloud library. Never restore it
/// from a preferences backup or carry it over to a different cloud library.
class VectorSettings {
  static const prefix = 'localVectorCloud.';
  static int _consentChange = 0;

  static String? _account(Map<String, dynamic> config) =>
      CloudSyncClient.computeAccountScope(config);

  static Map<String, dynamic> get _config =>
      Prefs().getSyncInfo(SyncProtocol.anxCloud);

  static bool get configured =>
      Prefs().cloudSyncEnabled &&
      _account(_config) != null &&
      (_config['token'] as String?)?.isNotEmpty == true;

  static bool get enabled =>
      configured &&
      Prefs().prefs.getString('${prefix}account') == _account(_config);

  static bool get upload => Prefs().prefs.getBool('${prefix}upload') ?? false;
  static bool get download =>
      Prefs().prefs.getBool('${prefix}download') ?? true;
  static bool get wifi => Prefs().prefs.getBool('${prefix}wifi') ?? true;

  static Future<bool> _savePermission(Future<bool> saved) {
    SyncClientFactory.permissionsChanged();
    return saved;
  }

  static Future<void> enable(bool value) async {
    final prefs = Prefs().prefs;
    final change = ++_consentChange;
    final account = value && configured ? _account(_config) : null;
    await _savePermission(prefs.remove('${prefix}account'));
    bool current() =>
        change == _consentChange && configured && account == _account(_config);
    if (account == null || !current()) return;
    await setFlag('upload', false);
    if (!current()) return;
    await setFlag('download', true);
    if (!current()) return;
    await setFlag('wifi', true);
    if (!current()) return;
    await _savePermission(prefs.setString('${prefix}account', account));
  }

  static Future<void> setFlag(String key, bool value) async {
    await _savePermission(Prefs().prefs.setBool('$prefix$key', value));
  }

  static Future<bool> allowed(CloudSyncClient client) async {
    if (!enabled || _account(client.config) != _account(_config)) return false;
    if (!wifi && !Prefs().onlySyncWhenWifi) return true;
    final networks = await Connectivity().checkConnectivity();
    return networks.contains(ConnectivityResult.wifi) ||
        networks.contains(ConnectivityResult.ethernet);
  }

  static CloudSyncClient client() {
    if (!enabled) throw StateError('Cloud indexes disabled');
    if (SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    final client = SyncClientFactory.currentClient;
    if (client == null || _account(client.config) != _account(_config)) {
      throw StateError('Cloud sync session changed');
    }
    return client;
  }
}

class CloudIndex {
  const CloudIndex._(this.id, this.bytes);
  final String id;
  final int bytes;
  String get fingerprint => id.substring(0, 32);
  String get modelKey => id.substring(33);
  String get modelName =>
      LocalModel.values.where((m) => m.key == modelKey).firstOrNull?.title ??
      modelKey;
  String get assetName => 'v${VectorArchive.version}_$id.bin';
  String get markerName => 'v${VectorArchive.version}_$id.deleted';

  static final _idPattern =
      RegExp(r'^[a-f0-9]{32}_[A-Za-z0-9][A-Za-z0-9.-]{1,95}$');

  factory CloudIndex.forBook(String fingerprint, LocalModel model, int bytes) {
    final id = '${fingerprint}_${model.key}';
    if (!_idPattern.hasMatch(id)) {
      throw const FormatException('Invalid vector key');
    }
    return CloudIndex._(id, bytes);
  }
}

class VectorNetworkBlocked implements Exception {
  const VectorNetworkBlocked();
}

/// Stores shared book vector indexes on Anx Cloud via `/api/assets/vector`.
class VectorCloud {
  VectorCloud(this.client, {this.allowed = VectorSettings.allowed});

  final CloudSyncClient client;
  final Future<bool> Function(CloudSyncClient) allowed;
  static const assetKind = 'vector';

  final files = <String, CloudIndex>{};
  final _markers = <String, String>{};
  Iterable<String> get deleted => _markers.keys;
  final _byFingerprint = <String, String>{};

  bool get currentSession => identical(client, SyncClientFactory.currentClient);

  Future<void> check() async {
    if (!await allowed(client)) throw const VectorNetworkBlocked();
  }

  String? modelFor(String fingerprint) => _byFingerprint[fingerprint];

  Future<void> refresh() async {
    await check();
    final list = await client.listAssets(assetKind);
    files.clear();
    _markers.clear();
    final prefix = 'v${VectorArchive.version}_';
    for (final asset in list) {
      if (!asset.name.startsWith(prefix)) continue;
      final rest = asset.name.substring(prefix.length);
      final ext = rest.endsWith('.bin')
          ? '.bin'
          : rest.endsWith('.deleted')
              ? '.deleted'
              : null;
      if (ext == null) continue;
      final id = rest.substring(0, rest.length - ext.length);
      if (!CloudIndex._idPattern.hasMatch(id)) continue;
      if (ext == '.deleted') {
        _markers[id] = asset.sha256;
      } else {
        files[id] = CloudIndex._(id, asset.sizeBytes);
      }
    }
    _byFingerprint.clear();
    for (final entry in files.values) {
      if (!deleted.contains(entry.id)) {
        _byFingerprint[entry.fingerprint] = entry.modelName;
      }
    }
  }

  Future<bool> publish(CloudIndex index, Uint8List bytes,
      {bool restore = false}) async {
    await check();
    if (bytes.length != index.bytes || bytes.length > VectorArchive.maxBytes) {
      throw const FormatException('Invalid vector length');
    }
    final marker = _markers[index.id];
    if (!restore && (marker != null || files.containsKey(index.id))) {
      return false;
    }
    // A batch can spend minutes encoding books after its initial listing.
    // Avoid sending any vector bytes if another device already cleared it.
    final latest = await client.downloadAsset(assetKind, index.markerName);
    final current = latest == null ? null : sha256.convert(latest).toString();
    if (current != marker) {
      await refresh();
      return false;
    }
    await check();
    try {
      await client.uploadAsset(assetKind, index.assetName, bytes,
          restoreVectorMarker: restore ? marker : null);
    } on CloudVectorCleared {
      await refresh();
      return false;
    }
    _markers.remove(index.id);
    files[index.id] = index;
    _byFingerprint[index.fingerprint] = index.modelName;
    return true;
  }

  Future<Uint8List?> download(CloudIndex index, int expected) async {
    if (deleted.contains(index.id)) return null;
    if (expected > VectorArchive.maxBytes ||
        (index.bytes != 0 && index.bytes != expected)) {
      throw const FormatException('Wrong vector length');
    }
    await check();
    final data = await client.downloadAsset(assetKind, index.assetName);
    if (data == null || data.length != expected) {
      return null;
    }
    return data;
  }

  Future<void> remove(CloudIndex index) async {
    await check();
    final marker = utf8.encode(const Uuid().v4());
    // The server removes the binding in the same transaction. A second
    // DELETE could otherwise erase another user's subsequent restore.
    await client.uploadAsset(assetKind, index.markerName, marker);
    files.remove(index.id);
    _markers[index.id] = sha256.convert(marker).toString();
    _byFingerprint.remove(index.fingerprint);
  }
}

class VectorEstimate {
  VectorEstimate(this.model);
  final LocalModel model;
  final _uploads = <String>{};
  int cloudBytes = 0, passages = 0;
  bool unknown = false;

  int get localBytes =>
      passages * model.dimensions * Float32List.bytesPerElement;

  void upload(String id, int total) {
    final bytes = VectorArchive.size(total, model.dimensions);
    if (total > 0 && bytes <= VectorArchive.maxBytes && _uploads.add(id)) {
      cloudBytes += bytes;
    }
  }

  void download(int bytes, int? total, int done) {
    final header = VectorArchive.size(0, model.dimensions);
    final row = VectorArchive.size(1, model.dimensions) - header;
    total ??= (bytes - header) ~/ row;
    final expected = VectorArchive.size(total, model.dimensions);
    if (total <= done ||
        expected > VectorArchive.maxBytes ||
        (bytes != 0 && bytes != expected)) {
      unknown = true;
      return;
    }
    passages += total - done;
  }
}
