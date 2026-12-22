import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import 'book_settings_codec.dart';
import 'preference_groups.dart';
import 'provider_settings_sync.dart';
import 'retired_devices.dart';
import 'settings_source_view.dart';
import 'sync_meta_store.dart';
import 'sync_optional_modules.dart';
import 'thought_versions.dart';
import 'work_preferences_codec.dart';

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

  static Future<String> cachedGeneration(SyncMetaStore store) async =>
      await store.getKv(_lastSource) ?? '';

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
  static Future<void> probe(SyncClientBase client) async {
    _capable[client] = null;
    final nonce = const Uuid().v4();
    final target = 'anx/sync_v2/.source_$nonce.tmp';
    final first = Uint8List.fromList(utf8.encode(nonce));
    final next = Uint8List.fromList(first)..[0] ^= 1;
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
      await mustReject(match: tag);
    } finally {
      await client.remove(target);
    }
    _capable[client] = true;
  }

  /// Applied only after an explicit selection or an edit on the source.
  Future<SettingsSource> _put(SyncClientBase client, SyncMetaStore store,
      String? id, String label, Map<String, dynamic> settings,
      {required bool newGeneration, void Function()? checkPermissions}) async {
    if (newGeneration || _capable[client] != true) await probe(client);
    checkPermissions?.call();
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

  static Map<String, dynamic> filter(Map raw, Set<SourceGroup> groups) {
    if (groups.isEmpty || raw.isEmpty) return {};
    final access = PreferenceAccess.current();
    return {
      for (final e in raw.entries)
        if (e.key is String &&
            managedPreference(e.key) &&
            access.legacyAllows(e.key) &&
            groups.contains(sourceGroup(e.key)) &&
            SyncOptionalModules.validSetting(e.key, e.value))
          e.key as String: e.value,
    };
  }

  Future<SettingsSource> publish(
      SyncClientBase client,
      SyncMetaStore store,
      Map<String, dynamic> local,
      Set<SourceGroup> groups,
      String localName) async {
    // When the source stops sharing a group, followers keep the last local
    // value. No empty/default value is manufactured for a missing preference.
    final access = PreferenceAccess.current();
    final allowed = _legacyGroups(access);
    void check() =>
        _checkPermissions(store, allowed, _authorized(access), access.grants);
    check();
    if (device == null ||
        device != await store.getOrCreateDeviceId() ||
        !sourceGroups(access.general, access.appearance).containsAll(groups)) {
      throw StateError('Settings source changed');
    }
    check();
    final selected = filter(local, groups);
    if (mapEqualsByValue(values, selected) && name == localName) return this;
    return _put(client, store, device, localName, selected,
        newGeneration: false, checkPermissions: check);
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

  static Set<PreferenceGroup> _authorized(PreferenceAccess access) =>
      access.active.difference({PreferenceGroup.credentials});

  static Set<SourceGroup> _legacyGroups(PreferenceAccess access) {
    final prefs = Prefs();
    final groups =
        sourceGroups(prefs.syncGeneralSettings, prefs.syncAppearanceSettings);
    // A migrated translation or model group must not also appear as a second
    // switch under its former permission.
    if (!access.legacyAllows('translateService')) {
      groups.remove(SourceGroup.translation);
    }
    if (!access.legacyAllows('selectedAiService')) {
      groups.remove(SourceGroup.models);
    }
    return groups;
  }

  static void _checkPermissions(SyncMetaStore store, Set<SourceGroup> allowed,
      Set<PreferenceGroup> active, Set<Enum> grants) {
    final p = Prefs();
    final access = PreferenceAccess.current();
    if (store.accountScope == null ||
        store.accountScope != p.syncAccountScope ||
        !p.webdavStatus ||
        (allowed.isEmpty && active.isEmpty) ||
        !setEquals(allowed, _legacyGroups(access)) ||
        !setEquals(active, _authorized(access)) ||
        !setEquals(grants, access.grants)) {
      throw StateError('Settings permissions changed');
    }
  }

  /// Only count conflict-free, recognized records. Never copy a preference
  /// snapshot into settings_source.json, even when choosing this device.
  static Future<Map<PreferenceGroup, Map<String, dynamic>>> _published(
      SyncClientBase client, String id, Set<PreferenceGroup> groups,
      {required String? generation, required void Function() check}) async {
    final result = <PreferenceGroup, Map<String, dynamic>>{};
    for (final group in groups) {
      check();
      final name = group.name;
      final bytes = await client
          .readBytes('anx/sync_v2/devices/$id/preferences-$name.json');
      if (bytes == null) {
        continue;
      }
      try {
        final doc = jsonDecode(utf8.decode(bytes));
        if (doc is! Map ||
            doc['version'] != 1 ||
            doc['device'] != id ||
            doc['generation'] is! String ||
            (generation != null && doc['generation'] != generation) ||
            doc['entries'] is! Map<String, dynamic>) {
          continue;
        }
        final values = <String, dynamic>{};
        for (final entry in (doc['entries'] as Map<String, dynamic>).entries) {
          final versions = ThoughtVersions.fromJson(entry.value as Map);
          if (versions.pending || versions.deleted) {
            continue;
          }
          final value = jsonDecode(versions.visible!);
          if (value != null) values[entry.key] = value;
        }
        final data = group.sanitize(values, includeKeys: false);
        if (data.isNotEmpty) result[group] = data;
      } on FormatException {
        // A bad or unsupported group cannot suppress other usable settings.
        continue;
      } on TypeError {
        continue;
      }
    }
    return result;
  }

  static Future<Map<PreferenceGroup, Map<String, dynamic>>> _localPreferences(
      Set<PreferenceGroup> groups) async {
    if (groups.isEmpty) return {};
    final p = Prefs();
    final local = {for (final k in p.prefs.getKeys()) k: p.prefs.get(k)};
    final books = groups.contains(PreferenceGroup.books) &&
            local.keys.any(BookSettingsCodec.matchesKey)
        ? await BookSettingsCodec.verifiedBooks(await DBHelper().database,
            local: local, remoteBookKeys: const {})
        : const <int, String>{};
    final result = <PreferenceGroup, Map<String, dynamic>>{};
    for (final group in groups) {
      try {
        final data = group.encode(local,
            books: books,
            includeKeys: false,
            removedProviders: p.removedAiProviders,
            removedTranslations: p.removedTranslationServices);
        data.removeWhere((_, value) => value == null);
        if (data.isNotEmpty) result[group] = data;
      } on FormatException {
        // A corrupt local group is unavailable for preview. Other groups
        // remain selectable and this preview never repairs personal data.
        continue;
      }
    }
    return result;
  }

  // The chooser must not retain raw preference maps. Even a non-secret group
  // may include prompts, device paths, identifiers, private text or a URL path.
  static Object? _previewValue(String key, dynamic value) {
    if (value is bool || value is num) return value;
    if (value is Map) {
      if (key == 'onlineTtsConfig_azure') return value['region'];
      if (key == 'localTavily' ||
          key == 'onlineTtsConfig_openai' ||
          key == 'onlineTtsConfig_aliyun') {
        return Uri.parse(value['url'] as String).origin;
      }
    }
    if (value is! String) return null;
    switch (key) {
      case 'font':
      case 'readStyle':
      case 'readTheme':
      case 'bgimg':
        final data = jsonDecode(value) as Map;
        if (key == 'bgimg') return data['type'] != 'none';
        final fields = switch (key) {
          'font' => ['label'],
          'readTheme' => ['paper', 'backgroundColor', 'textColor'],
          _ => ['fontSize', 'lineHeight', 'sideMargin']
        };
        return jsonEncode({
          for (final field in fields)
            if (data.containsKey(field)) field: data[field]
        });
      case 'ttsService':
      case 'pageTurnStyle':
      case 'translateService':
      case 'fullTextTranslateService':
      case 'translateFrom':
      case 'translateTo':
      case 'fullTextTranslateFrom':
      case 'fullTextTranslateTo':
      case 'pageTurnMode':
      case 'comicDefaultMode':
      case 'comicDefaultLayout':
      case 'sortField':
      case 'sortOrder':
      case 'notesLayout':
        return value;
      default:
        return key.startsWith('aiEffort_') ? value : null;
    }
  }

  static SourceDevice _device({
    required String id,
    required String name,
    required DateTime? uploadedAt,
    required Map<String, dynamic> values,
    required Map<PreferenceGroup, Map<String, dynamic>> preferences,
  }) {
    final comparison = <PreferenceGroup, Map<String, dynamic>>{};
    final unavailable = <PreferenceGroup, Set<String>>{};
    final p = Prefs();
    final local = {for (final k in p.prefs.getKeys()) k: p.prefs.get(k)};
    for (final entry in preferences.entries) {
      final group = entry.key;
      if (group == PreferenceGroup.books ||
          group == PreferenceGroup.credentials) {
        continue;
      }
      final missing = <String>{};
      final values = group.service
          ? entry.value
          : WorkPreferencesCodec.decode(group.name, entry.value, local,
              unavailable: missing,
              removedTranslations: p.removedTranslationServices);
      if (missing.isNotEmpty) {
        unavailable[group] = Set.unmodifiable(missing.map((key) =>
            key.startsWith(aiDefaultModelPrefix) ? 'selectedAiService' : key));
      }
      final safe = <String, dynamic>{};
      for (final item in values.entries) {
        final preview = _previewValue(item.key, item.value);
        if (preview != null) safe[item.key] = {'value': preview};
      }
      if (safe.isNotEmpty) comparison[group] = Map.unmodifiable(safe);
    }
    return SourceDevice(
      comparison: Map.unmodifiable(comparison),
      unavailable: Map.unmodifiable(unavailable),
      id: id,
      name: name,
      uploadedAt: uploadedAt,
      values: values,
      supported: true,
      preferenceCounts: Map.unmodifiable({
        for (final entry in preferences.entries) entry.key: entry.value.length,
      }),
      preferenceRevision: _digest({
        for (final entry in preferences.entries) entry.key.name: entry.value,
      }),
    );
  }

  static Future<SettingsSourceView> preview(
      SyncClientBase client, SyncMetaStore store) async {
    final access = PreferenceAccess.current();
    final groups = _legacyGroups(access);
    final preferences = _authorized(access);
    final followed = preferences.where(access.follows).toSet();
    void check() =>
        _checkPermissions(store, groups, preferences, access.grants);
    check();
    final active = await read(client, store);
    final localId = await store.getOrCreateDeviceId();
    check();
    final devices = <SourceDevice>[
      _device(
          id: localId,
          name: await store.getOrCreateDeviceName(),
          uploadedAt: active.device == localId ? active.uploadedAt : null,
          values: groups.isEmpty ? {} : await localValues(groups),
          preferences: await _localPreferences(preferences))
    ];
    const root = 'anx/sync_v2/devices';
    // Never initiate a normal sync just to list candidates. That would
    // merge the preferences the reader is trying to compare.
    final dirs = await client.isExist(root) ? await client.readDir(root) : null;
    final retired = await RetiredDevices.read(client, store,
        listed: dirs?.any((e) => e.name == 'retired.json') ?? false);
    if (retired.entries.containsKey(localId)) throw const DeviceRemoved();
    // In a race with removal, keep the option to release or change the
    // source, but never offer the removed installation as a candidate.
    if (active.device != null &&
        active.device != localId &&
        !retired.entries.containsKey(active.device)) {
      check();
      devices.add(_device(
          id: active.device!,
          name: active.name,
          uploadedAt: active.uploadedAt,
          values: filter(active.values, groups),
          preferences: await _published(client, active.device!, preferences,
              generation: active.generation, check: check)));
    }
    if (dirs != null) {
      for (final dir in dirs) {
        final id = dir.name?.replaceAll('/', '').trim() ?? '';
        if (dir.isDir != true ||
            !_id.hasMatch(id) ||
            retired.entries.containsKey(id) ||
            devices.any((d) => d.id == id)) {
          continue;
        }
        check();
        final base = '$root/$id';
        final manifest = await client.readBytes('$base/manifest.json');
        if (manifest == null) {
          continue;
        }
        var name = id;
        try {
          final meta = jsonDecode(utf8.decode(manifest));
          if (meta is! Map || meta['deviceId'] != id) {
            continue;
          }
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
              json['entries'] is! Map) {
            throw const FormatException('Unsupported settings');
          }
          final sameGeneration =
              (json['sourceGeneration'] ?? '') == active.generation;
          // Prior independent snapshots may identify a candidate, but only
          // matching-generation legacy entries can be used immediately.
          final entries = <String, dynamic>{
            if (sameGeneration)
              for (final e in (json['entries'] as Map).entries)
                if (e.value is Map) e.key: e.value['entry'],
          };
          final published = await _published(client, id, preferences,
              generation: null, check: check);
          if (!sameGeneration && published.isEmpty) {
            throw const FormatException('Previous generation');
          }
          devices.add(_device(
              id: id,
              name: name,
              uploadedAt:
                  (await client.readProps('$base/settings.json'))?.mTime,
              values: filter(entries, groups),
              preferences: published));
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
    check();
    return SettingsSourceView(
        localId: localId,
        sourceId: active.device,
        accountScope: store.accountScope,
        devices: List.unmodifiable(devices),
        allowed: Set.unmodifiable(groups),
        paused: active.paused,
        grants: Set.unmodifiable(access.grants),
        preferenceGroups: Set.unmodifiable(preferences),
        followed: Set.unmodifiable(followed),
        revision: active.revision);
  }

  static Future<void> choose(
      SyncClientBase client, SyncMetaStore store, SettingsSourceView before,
      {required String? sourceId, required Set<SourceGroup> paused}) async {
    void check() => _checkPermissions(
        store, before.allowed, before.preferenceGroups, before.grants);
    check();
    final selected = before.selectedFollowing;
    if (before.accountScope != store.accountScope ||
        !before.preferenceGroups.containsAll(selected) ||
        !before.allowed.containsAll(paused.difference(before.paused))) {
      throw StateError('Settings permissions changed');
    }
    final current = await read(client, store);
    if (before.localId != await store.getOrCreateDeviceId() ||
        current.revision != before.revision ||
        before.sourceId != current.device ||
        !setEquals(before.paused, current.paused)) {
      throw const SyncPreconditionFailedException(path);
    }
    final switching = sourceId != current.device;
    final original = before.devices.where((d) => d.id == sourceId).firstOrNull;
    if (sourceId != null &&
        (switching || !setEquals(selected, before.followed))) {
      final again = await preview(client, store);
      final local = before.devices.firstWhere((d) => d.id == before.localId);
      final currentLocal =
          again.devices.firstWhere((d) => d.id == again.localId);
      final candidate =
          again.devices.where((d) => d.id == sourceId).firstOrNull;
      if (original == null ||
          candidate == null ||
          !candidate.supported ||
          (switching &&
              candidate.values.isEmpty &&
              candidate.preferenceCounts.isEmpty &&
              candidate.id != before.localId) ||
          !mapEqualsByValue(original.values, candidate.values) ||
          original.preferenceRevision != candidate.preferenceRevision ||
          !mapEqualsByValue(local.values, currentLocal.values) ||
          local.preferenceRevision != currentLocal.preferenceRevision ||
          again.revision != before.revision) {
        throw const SyncPreconditionFailedException(path);
      }
    }
    if (switching) {
      if (current.revision == null) await client.mkdirAll('anx/sync_v2');
      check();
      final written = await current._put(
          client,
          store,
          sourceId,
          original?.name ?? '',
          filter(
              original?.values ?? current.values,
              sourceId == before.localId
                  ? before.allowed.difference(paused)
                  : before.allowed),
          newGeneration: true,
          checkPermissions: check);
      if (sourceId != null) {
        // The source and device register are independently conditional.
        // Confirm both after the PUT. In a race, undo only our own version.
        final registry = await RetiredDevices.read(client, store,
            listed: false, editing: true);
        if (registry.entries.containsKey(sourceId) ||
            registry.entries.containsKey(before.localId)) {
          await written._put(
              client, store, current.device, current.name, current.values,
              newGeneration: true, checkPermissions: check);
          throw const SyncPreconditionFailedException(RetiredDevices.path);
        }
      }
    } else {
      await current.checkCurrent(client);
    }
    check();
    // Releasing ownership never opts a private group back into sync.
    if (sourceId == null && switching) return;
    await store.setKv(_paused, paused.map((g) => g.name).join(','));
    check();
    final access = PreferenceAccess.current();
    for (final group in before.preferenceGroups) {
      final follow = selected.contains(group);
      if (follow != before.followed.contains(group)) {
        await access.setFollow(group, follow);
      }
    }
  }
}
