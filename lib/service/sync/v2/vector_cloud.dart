import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/sync_protocol.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/service/sync/account_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';

/// Consent belongs to this device and this destination. Never restore it
/// from a preferences backup or carry it over to a different WebDAV account.
class VectorSettings {
  static const prefix = 'localVectorCloud.';
  static int _consentChange = 0;
  static String _account(Map<String, dynamic> config) => sha256
      .convert(utf8.encode(jsonEncode([config['url'], config['username']])))
      .toString();

  static Map<String, dynamic> get _config =>
      Prefs().getSyncInfo(SyncProtocol.webdav);
  static bool get configured =>
      Prefs().webdavStatus &&
      Prefs().syncV2Enabled &&
      SyncClientFactory.getCurrentSyncProtocol() == SyncProtocol.webdav &&
      ['url', 'username', 'password']
          .every((k) => (_config[k] as String?)?.isNotEmpty == true);
  static bool get enabled =>
      configured &&
      Prefs().prefs.getString('${prefix}account') == _account(_config);
  static bool get upload => Prefs().prefs.getBool('${prefix}upload') ?? false;
  static bool get download =>
      Prefs().prefs.getBool('${prefix}download') ?? true;
  static bool get wifi => Prefs().prefs.getBool('${prefix}wifi') ?? true;

  // These local flags bypass Prefs' listeners. SharedPreferences updates its
  // in-memory value synchronously, so stop old requests before awaiting disk.
  static Future<bool> _savePermission(Future<bool> saved) {
    SyncClientFactory.permissionsChanged();
    return saved;
  }

  static Future<void> enable(bool value) async {
    final prefs = Prefs().prefs;
    final change = ++_consentChange;
    final account = value && configured ? _account(_config) : null;
    await _savePermission(prefs.remove('${prefix}account'));
    // A later opt-out or account switch must win while the flags are saved.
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

  static Future<bool> allowed(SyncClientBase client) async {
    if (!enabled || _account(client.config) != _account(_config)) return false;
    if (!wifi && !Prefs().onlySyncWhenWifi) return true;
    final networks = await Connectivity().checkConnectivity();
    return networks.contains(ConnectivityResult.wifi) ||
        networks.contains(ConnectivityResult.ethernet);
  }

  static SyncClientBase client() {
    if (!enabled) throw StateError('Cloud indexes disabled');
    if (SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    final client = SyncClientFactory.currentClient;
    if (client == null || _account(client.config) != _account(_config)) {
      throw StateError('WebDAV session changed');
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
  String get path => '${VectorCloud.root}/$id.bin';
  String get marker => '${VectorCloud.root}/$id.deleted';

  static final _idPattern =
      RegExp(r'^[a-f0-9]{32}_[A-Za-z0-9][A-Za-z0-9.-]{1,95}$');
  factory CloudIndex.forBook(String fingerprint, LocalModel model, int bytes) {
    final id = '${fingerprint}_${model.key}';
    if (!_idPattern.hasMatch(id))
      throw const FormatException('Invalid vector key');
    return CloudIndex._(id, bytes);
  }
}

class VectorNetworkBlocked implements Exception {
  const VectorNetworkBlocked();
}

/// One shared payload per edition and model revision. The catalogue consists
/// of the directory entries themselves, so devices never overwrite a shared
/// JSON manifest. An old device can continue to use Sync v2 unchanged.
class VectorCloud {
  VectorCloud(this.client, {this.allowed = VectorSettings.allowed});
  final SyncClientBase client;
  final Future<bool> Function(SyncClientBase) allowed;
  static const root = 'anx/sync_v2/vector_cache/v${VectorArchive.version}';
  final files = <String, CloudIndex>{};
  final deleted = <String>{};

  // Never expose a previous login's task or resume a revoked transfer.
  bool get currentSession =>
      client is! AccountSyncClient ||
      identical(client, SyncClientFactory.currentClient);

  Future<void> check() async {
    if (!await allowed(client)) throw const VectorNetworkBlocked();
  }

  final _byFingerprint = <String, String>{};
  String? modelFor(String fingerprint) => _byFingerprint[fingerprint];

  Future<void> refresh() async {
    await check();
    final list = await client.safeReadDir(root);
    files.clear();
    deleted.clear();
    for (final file in list) {
      final name = file.name;
      if (name == null || file.isDir == true) continue;
      final ext = name.endsWith('.bin')
          ? '.bin'
          : name.endsWith('.deleted')
              ? '.deleted'
              : null;
      if (ext == null) continue;
      final id = name.substring(0, name.length - ext.length);
      if (!CloudIndex._idPattern.hasMatch(id)) continue;
      if (ext == '.deleted') {
        deleted.add(id);
      } else {
        files[id] = CloudIndex._(id, file.size ?? 0);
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
    final removed = await client.isExist(index.marker);
    if (!restore && (removed || await client.isExist(index.path))) return false;
    await check();
    await client.writeBytesAtomic(index.path, bytes);
    if (removed && restore) {
      await check();
      await client.remove(index.marker);
      deleted.remove(index.id);
    } else if (await client.isExist(index.marker)) {
      // A concurrent cleanup won, including when our directory view was old.
      deleted.add(index.id);
      await check();
      if (await client.isExist(index.path)) await client.remove(index.path);
      return false;
    }
    files[index.id] = index;
    return true;
  }

  Future<Uint8List?> download(CloudIndex index, int expected) async {
    if (deleted.contains(index.id)) return null;
    if (expected > VectorArchive.maxBytes ||
        (index.bytes != 0 && index.bytes != expected)) {
      throw const FormatException('Wrong vector length');
    }
    await check();
    final data = await client.readBytes(index.path);
    if (data == null || data.length != expected)
      throw const FormatException('Incomplete vectors');
    return data;
  }

  /// Marker first. If removing the large file fails, it remains visible to
  /// cleanup, but can no longer be fetched or republished by automatic sync.
  Future<void> remove(CloudIndex index) async {
    await check();
    await client.writeBytesAtomic(index.marker, Uint8List.fromList([1]));
    deleted.add(index.id);
    await check();
    if (await client.isExist(index.path)) await client.remove(index.path);
    files.remove(index.id);
  }
}

/// Approximate vector bytes only. No extraction, encoding, or extra network
/// requests are needed to preview a transfer. The payload is verified later.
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
