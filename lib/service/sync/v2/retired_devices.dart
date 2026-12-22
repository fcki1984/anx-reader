import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../sync_client_base.dart';
import 'sync_meta_store.dart';
import 'sync_v2_models.dart';

class DeviceRemoved implements Exception {
  const DeviceRemoved();
}

class TransferSourceFirst implements Exception {
  const TransferSourceFirst();
}

/// A non-directory entry is invisible to old v2 readers. The live directory
/// remains intact. A frozen snapshot keeps the original writer's counters,
/// including previously applied time deletions, available to new installations.
class RetiredDevices {
  static const path = 'anx/sync_v2/devices/retired.json';
  static const _cache = 'devices.retired.v1';
  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  static String archive(DeviceManifest entry) =>
      'anx/sync_v2/retired/${entry.deviceId}-${entry.stateHash}.json';

  const RetiredDevices(this.entries, this.revision);
  final Map<String, DeviceManifest> entries;
  final String? revision;

  static Future<Map<String, String>> cached(SyncMetaStore store) async =>
      Map<String, String>.from(
          jsonDecode(await store.getKv(_cache) ?? '{}') as Map);

  /// The device list was read at the beginning of this sync. A concurrent
  /// retirement and promotion must not turn a removed device into a source.
  static Future<void> checkSource(SyncMetaStore store, String? id) async {
    if (id != null && (await cached(store)).containsKey(id)) {
      throw const SyncPreconditionFailedException(path);
    }
  }

  static Future<RetiredDevices> read(SyncClientBase client, SyncMetaStore store,
      {required bool listed, bool editing = false}) async {
    final old = await store.getKv(_cache);
    if (!listed && old == null && !editing) return RetiredDevices({}, null);
    final bytes = await client.readBytes(path);
    if (bytes == null) {
      if (listed || old != null)
        throw const FormatException('Missing device register');
      return RetiredDevices({}, null);
    }
    final doc = jsonDecode(utf8.decode(bytes));
    if (doc is! Map || doc['version'] != 1 || doc['devices'] is! Map) {
      throw const FormatException('Invalid device register');
    }
    final entries = <String, DeviceManifest>{};
    for (final item in (doc['devices'] as Map).entries) {
      final manifest =
          DeviceManifest.fromJson(item.value as Map<String, dynamic>);
      if (item.key != manifest.deviceId ||
          !_id.hasMatch(manifest.deviceId) ||
          manifest.schemaVersion != syncV2SchemaVersion ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(manifest.stateHash)) {
        throw const FormatException('Invalid retired device');
      }
      entries[manifest.deviceId] = manifest;
    }
    String? tag;
    if (editing) {
      tag = (await client.readProps(path))?.eTag;
      if (tag == null || !tag.startsWith('"') || !tag.endsWith('"'))
        throw UnsupportedError('Missing revision');
      if (!listEquals(bytes, await client.readBytes(path)))
        throw const SyncPreconditionFailedException(path);
    }
    final names = jsonEncode(
        {for (final e in entries.entries) e.key: e.value.deviceName});
    if (old != names) await store.setKv(_cache, names);
    return RetiredDevices(entries, tag);
  }

  Future<void> save(SyncClientBase client, SyncMetaStore store) async {
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode({
      'version': 1,
      'devices': {for (final e in entries.entries) e.key: e.value.toJson()}
    })));
    await client.writeBytes(path, bytes,
        ifMatchEtag: revision, ifNoneMatchAny: revision == null);
    final actual = await read(client, store, listed: true);
    if (!mapEquals(
        {for (final e in actual.entries.entries) e.key: e.value.stateHash},
        {for (final e in entries.entries) e.key: e.value.stateHash})) {
      throw const SyncPreconditionFailedException(path);
    }
  }
}
