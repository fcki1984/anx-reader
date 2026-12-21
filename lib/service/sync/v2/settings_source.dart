import 'dart:convert';
import 'package:uuid/uuid.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'provider_settings_sync.dart';
import 'settings_source_view.dart';
import 'sync_meta_store.dart';
import 'sync_optional_modules.dart';

SourceGroup sourceGroup(String key) {
  if (SyncOptionalModules.appearanceSettingKeys.contains(key)) {
    return SourceGroup.appearance;
  }
  if (key.startsWith('translate') || key == 'fullTextTranslateService') {
    return SourceGroup.translation;
  }
  if (key.startsWith(aiDefaultModelPrefix) ||
      key.startsWith('aiRoute_') ||
      key.startsWith('aiEffort_') ||
      key == 'selectedAiService' ||
      key.endsWith('ProviderId') ||
      key.endsWith('ServiceId')) {
    return SourceGroup.models;
  }
  return SourceGroup.general;
}

Set<SourceGroup> sourceGroups(bool general, bool appearance) => {
      if (appearance) SourceGroup.appearance,
      if (general) ...[
        SourceGroup.general,
        SourceGroup.models,
        SourceGroup.translation
      ],
    };

bool managedPreference(String key) =>
    SyncOptionalModules.isKeySelectedForSync(key,
        syncGeneral: true, syncApiKeys: false, syncAppearance: true);

/// A single conditional document pins the source AND its last published
/// values. A stale writer can neither change the pointer nor its contents.
/// No code path requires the chosen device to be reachable during a pull.
class SettingsSource {
  static const path = 'anx/sync_v2/settings_source.json';
  static const _lastSource = 'settings_source_seen';
  static const _paused = 'settings_source_paused';
  static const _name = 'settings_source_name';
  static const appliedEpoch = 'settings_source_applied';
  static final _id = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
  final String? device;
  final String name;
  final String generation;
  final Map<String, dynamic> values;
  final DateTime? uploadedAt;
  final String? revision;
  final Set<SourceGroup> paused;

  SettingsSource._(this.device, this.name, this.generation, this.values,
      this.uploadedAt, this.revision, this.paused);

  static Future<String?> cachedName(SyncMetaStore store) => store.getKv(_name);

  static String _digest(Map<String, dynamic> data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();

  static Future<SettingsSource> read(
      SyncClientBase client, SyncMetaStore store) async {
    final bytes = await client.readBytes(path);
    final seen = await store.getKv(_lastSource);
    if (bytes == null) {
      // A voluntary release always leaves a new epoch on the server. A
      // disappearing file is not permission to resume sending local edits.
      if (seen != null) throw const FormatException('Missing settings source');
      return SettingsSource._(null, '', '', {}, null, null, {});
    }
    final doc = jsonDecode(utf8.decode(bytes));
    if (doc is! Map<String, dynamic>) {
      throw const FormatException('Invalid settings source');
    }
    final digest = doc.remove('digest');
    final id = doc['deviceId'];
    final name = doc['name'];
    final gen = doc['generation'];
    final when = DateTime.tryParse(doc['updatedAt']?.toString() ?? '');
    final data = doc['values'];
    if (digest != _digest(doc) ||
        doc['schema'] != 1 ||
        !doc.containsKey('deviceId') ||
        (id != null && (id is! String || !_id.hasMatch(id))) ||
        name is! String ||
        (id != null && name.trim().isEmpty) ||
        gen is! String ||
        !_id.hasMatch(gen) ||
        when == null ||
        data is! Map<String, dynamic> ||
        data.entries.any((e) =>
            !managedPreference(e.key) ||
            !SyncOptionalModules.validSetting(e.key, e.value))) {
      throw const FormatException('Invalid settings source');
    }
    final props = await client.readProps(path);
    final tag = props?.eTag;
    if (props == null) throw const SyncPreconditionFailedException(path);
    if (!_strong(tag)) throw UnsupportedError('Missing strong ETag');
    // GET doesn't expose the response ETag on all supported clients. Never
    // pair an old preview with a newer version obtained by PROPFIND.
    if (!listEquals(bytes, await client.readBytes(path))) {
      throw const SyncPreconditionFailedException(path);
    }
    final inactive = (await store.getKv(_paused))?.split(',') ?? const [];
    await store.setKv(_lastSource, gen);
    await store.setKv(_name, id == null ? null : name);
    return SettingsSource._(id, name, gen, data, when, tag, {
      for (final g in SourceGroup.values)
        if (inactive.contains(g.name)) g
    });
  }

  static bool _strong(String? etag) =>
      etag != null &&
      etag.length > 2 &&
      etag.startsWith('"') &&
      etag.endsWith('"');
  static final _capable = Expando<bool>();

  // Some servers silently discard conditional headers. A successful PUT
  // followed by a GET can then look valid despite overwriting another writer.
  // Verify rejection and success on a unique disposable path, never on a
  // configuration or book. Recheck on each explicit ownership change.
  static Future<void> _probe(SyncClientBase client) async {
    _capable[client] = null;
    final nonce = const Uuid().v4();
    final target = 'anx/sync_v2/.source_$nonce.tmp';
    final first = Uint8List.fromList(utf8.encode(nonce));
    final next = Uint8List.fromList(utf8.encode('updated-$nonce'));
    Future<void> mustReject({String? match}) async {
      try {
        await client.writeBytes(target, next,
            ifNoneMatchAny: match == null, ifMatchEtag: match);
      } on SyncPreconditionFailedException {
        return;
      }
      throw UnsupportedError('Server ignored conditional request');
    }

    await client.writeBytes(target, first, ifNoneMatchAny: true);
    try {
      final tag = (await client.readProps(target))?.eTag;
      if (!_strong(tag)) throw UnsupportedError('Missing strong ETag');
      await mustReject();
      await mustReject(match: '"invalid-$nonce"');
      try {
        await client.writeBytes(target, next, ifMatchEtag: tag);
      } on SyncPreconditionFailedException {
        throw UnsupportedError('Server rejected a valid conditional write');
      }
      final updated = (await client.readProps(target))?.eTag;
      if (!_strong(updated) ||
          updated == tag ||
          !listEquals(await client.readBytes(target), next)) {
        throw UnsupportedError('Cannot verify revision');
      }
    } finally {
      await client.remove(target);
    }
    _capable[client] = true;
  }

  /// Applied only after an explicit selection or an edit on the source.
  Future<SettingsSource> _put(SyncClientBase client, SyncMetaStore store,
      String? id, String label, Map<String, dynamic> settings,
      {required bool newGeneration}) async {
    if (newGeneration || _capable[client] != true) await _probe(client);
    final gen = newGeneration ? const Uuid().v4() : generation;
    final doc = <String, dynamic>{
      'schema': 1,
      'generation': gen,
      'deviceId': id,
      'name': label,
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
      'values': {
        for (final k in (settings.keys.toList()..sort())) k: settings[k]
      },
    };
    doc['digest'] = _digest(doc);
    try {
      await client.writeBytes(
          path, Uint8List.fromList(utf8.encode(jsonEncode(doc))),
          ifNoneMatchAny: revision == null, ifMatchEtag: revision);
    } on SyncPreconditionFailedException {
      await read(client, store);
      rethrow;
    }
    final actual = await read(client, store);
    if (actual.generation != gen ||
        actual.device != id ||
        !mapEqualsByValue(actual.values, settings)) {
      throw const SyncPreconditionFailedException(path);
    }
    return actual;
  }

  static bool mapEqualsByValue(
          Map<String, dynamic> a, Map<String, dynamic> b) =>
      a.length == b.length &&
      a.entries.every((e) => jsonEncode(e.value) == jsonEncode(b[e.key]));

  static Map<String, dynamic> filter(Map raw, Set<SourceGroup> groups) => {
        for (final e in raw.entries)
          if (e.key is String &&
              managedPreference(e.key) &&
              groups.contains(sourceGroup(e.key)) &&
              SyncOptionalModules.validSetting(e.key, e.value))
            e.key as String: e.value,
      };

  Future<SettingsSource> publish(
      SyncClientBase client,
      SyncMetaStore store,
      Map<String, dynamic> local,
      Set<SourceGroup> groups,
      String localName) async {
    // When the source stops sharing a group, followers keep the last local
    // value. No empty/default value is manufactured for a missing preference.
    final selected = filter(local, groups);
    if (mapEqualsByValue(values, selected) && name == localName) return this;
    return _put(client, store, device, localName, selected,
        newGeneration: false);
  }

  Future<void> checkCurrent(SyncClientBase client) async {
    if (generation.isEmpty) {
      if (await client.readBytes(path) != null) {
        throw const SyncPreconditionFailedException(path);
      }
      return;
    }
    if ((await client.readProps(path))?.eTag != revision) {
      throw const SyncPreconditionFailedException(path);
    }
  }

  static Future<Map<String, dynamic>> localValues(
      Set<SourceGroup> allowed) async {
    final p = Prefs();
    final data = await p.buildPrefsBackupMap();
    return filter({
      for (final model
          in ProviderSettingsSync.defaultModels(data['aiProviders']).entries)
        if (!p.removedAiProviders.contains(model.key))
          '$aiDefaultModelPrefix${model.key}': {
            'type': 'string',
            'value': model.value
          },
      for (final e in data.entries)
        if (!e.key.startsWith(aiDefaultModelPrefix) ||
            !p.removedAiProviders
                .contains(e.key.substring(aiDefaultModelPrefix.length)))
          e.key: e.value,
    }, allowed);
  }

  static void _checkPermissions(SyncMetaStore store, Set<SourceGroup> allowed) {
    final p = Prefs();
    if (store.accountScope != p.syncAccountScope ||
        !p.webdavStatus ||
        !p.syncV2Enabled ||
        !setEquals(allowed,
            sourceGroups(p.syncGeneralSettings, p.syncAppearanceSettings))) {
      throw StateError('Settings permissions changed');
    }
  }

  static Future<SettingsSourceView> preview(
      SyncClientBase client, SyncMetaStore store) async {
    final p = Prefs();
    final groups =
        sourceGroups(p.syncGeneralSettings, p.syncAppearanceSettings);
    _checkPermissions(store, groups);
    final active = await read(client, store);
    final localId = await store.getOrCreateDeviceId();
    final devices = <SourceDevice>[
      SourceDevice(
          id: localId,
          name: await store.getOrCreateDeviceName(),
          uploadedAt: active.device == localId ? active.uploadedAt : null,
          values: await localValues(groups),
          supported: true)
    ];
    if (active.device != null && active.device != localId) {
      devices.add(SourceDevice(
          id: active.device!,
          name: active.name,
          uploadedAt: active.uploadedAt,
          values: filter(active.values, groups),
          supported: true));
    }
    const root = 'anx/sync_v2/devices';
    // Never initiate a normal sync just to list candidates. That would
    // merge the preferences the reader is trying to compare.
    if (await client.isExist(root)) {
      for (final dir in await client.readDir(root)) {
        final id = dir.name?.replaceAll('/', '').trim() ?? '';
        if (dir.isDir != true ||
            !_id.hasMatch(id) ||
            devices.any((d) => d.id == id)) {
          continue;
        }
        final base = '$root/$id';
        final manifest = await client.readBytes('$base/manifest.json');
        if (manifest == null) continue;
        var name = id;
        try {
          final meta = jsonDecode(utf8.decode(manifest));
          if (meta is! Map || meta['deviceId'] != id) continue;
          name = meta['deviceName']?.toString() ?? id;
          final snapshot = await client.readBytes('$base/settings.json');
          if (snapshot == null ||
              meta['settingsHash'] != sha256.convert(snapshot).toString()) {
            throw const FormatException('No published settings');
          }
          final json = jsonDecode(utf8.decode(snapshot));
          if (json is! Map ||
              json['deviceId'] != id ||
              json['sourceCapable'] != true ||
              json['entries'] is! Map ||
              (json['sourceGeneration'] ?? '') != active.generation) {
            throw const FormatException('Unsupported settings');
          }
          final entries = <String, dynamic>{
            for (final e in (json['entries'] as Map).entries)
              if (e.value is Map) e.key: e.value['entry'],
          };
          devices.add(SourceDevice(
              id: id,
              name: name,
              uploadedAt:
                  (await client.readProps('$base/settings.json'))?.mTime,
              values: filter(entries, groups),
              supported: true));
        } on FormatException {
          devices.add(SourceDevice(
              id: id,
              name: name,
              uploadedAt: null,
              values: const {},
              supported: false));
        }
      }
    }
    await active.checkCurrent(client);
    _checkPermissions(store, groups);
    return SettingsSourceView(
        localId: localId,
        sourceId: active.device,
        devices: devices,
        allowed: groups,
        paused: active.paused,
        revision: active.revision);
  }

  static Future<void> choose(
      SyncClientBase client, SyncMetaStore store, SettingsSourceView before,
      {required String? sourceId, required Set<SourceGroup> paused}) async {
    _checkPermissions(store, before.allowed);
    final current = await read(client, store);
    if (before.localId != await store.getOrCreateDeviceId() ||
        current.revision != before.revision ||
        before.sourceId != current.device ||
        !setEquals(before.paused, current.paused)) {
      throw const SyncPreconditionFailedException(path);
    }
    if (sourceId != current.device) {
      final original =
          before.devices.where((d) => d.id == sourceId).firstOrNull;
      if (sourceId != null) {
        final again = await preview(client, store);
        final candidate =
            again.devices.where((d) => d.id == sourceId).firstOrNull;
        if (original == null ||
            candidate == null ||
            !candidate.supported ||
            (candidate.values.isEmpty && candidate.id != before.localId) ||
            !mapEqualsByValue(original.values, candidate.values) ||
            again.revision != before.revision) {
          throw const SyncPreconditionFailedException(path);
        }
      }
      if (current.revision == null) await client.mkdirAll('anx/sync_v2');
      _checkPermissions(store, before.allowed);
      await current._put(client, store, sourceId, original?.name ?? '',
          original?.values ?? current.values,
          newGeneration: true);
    } else {
      await current.checkCurrent(client);
    }
    _checkPermissions(store, before.allowed);
    await store.setKv(
        _paused, sourceId == null ? null : paused.map((g) => g.name).join(','));
  }
}
