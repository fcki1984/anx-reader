import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_services.dart';
import 'package:anx_reader/service/config/service_endpoint.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:uuid/uuid.dart';

typedef ProviderSyncCounts = ({int remote, int added});

/// Keep only provider IDs locally to distinguish a new connection from one
/// removed on this device. These IDs and counts never go into settings.json.
class ProviderSettingsSync {
  static const _historyKey = 'opt_provider_history';
  final Set<String> _known;
  final Set<String> _hadKeys;
  final Set<String> _legacyRemoved;
  final ProviderSyncCounts counts;

  /// The app has one local provider list. Credentials restored through
  /// another account must not reappear in this account's deleted slots.
  final Map<String, dynamic>? entry;
  final Map<String, dynamic>? localEntry;

  ProviderSettingsSync._(this._known, this._hadKeys, this._legacyRemoved,
      this.counts, this.entry, this.localEntry);

  static Future<ProviderSyncCounts?> lastCounts(SyncMetaStore store) async {
    final raw = await store.getKv(_historyKey);
    if (raw == null) return null;
    if (jsonDecode(raw) case {'remote': int remote, 'added': int added}) {
      return (remote: remote, added: added);
    }
    return null;
  }

  static Future<ProviderCredentialHistory> credentialHistory(
      SyncMetaStore store) async {
    final raw = await store.getKv(_historyKey);
    return ProviderCredentialHistory._(
        raw == null ? null : jsonDecode(raw),
        store.accountScope == null ||
            store.accountScope == Prefs().legacySyncAccountScope);
  }

  /// Older installations store each default in the credentials record.
  /// Export only these two IDs to the independently authorized general group.
  static Map<String, String> defaultModels(dynamic local) {
    final rows = _read(local);
    if (rows == null) return {};
    return {
      for (final row in rows.entries)
        if (row.value['model'] case String model when model.trim().isNotEmpty)
          row.key: model.trim(),
    };
  }

  /// Reject a malformed list as a unit. Never overwrite unreadable local data
  /// with a subset or pair a key with a different server.
  static Map<String, Map<String, dynamic>>? _read(dynamic entry) {
    if (entry == null) return {};
    if (entry is! Map || entry['type'] != 'string') return null;
    try {
      final rows =
          (jsonDecode(entry['value']) as List).cast<Map<String, dynamic>>();
      final byId = <String, Map<String, dynamic>>{};
      for (final row in rows) {
        final provider = AiProvider.fromJson(row);
        if (provider.id.trim().isEmpty || byId.containsKey(provider.id)) {
          return null;
        }
        byId[provider.id] = row;
      }
      final result = <String, Map<String, dynamic>>{};
      for (final provider in effectiveAiProviders(rows)) {
        final row = byId[provider.id]!;
        result[provider.id] =
            (row['apiKeys'] as List?)?.length == provider.apiKeys.length
                ? row
                : {...row, 'apiKeys': provider.apiKeys};
      }
      return result;
    } catch (_) {
      return null;
    }
  }

  static Future<ProviderSettingsSync?> merge({
    required SyncMetaStore store,
    required dynamic local,
    required dynamic previous,
    required List<Map<String, dynamic>> snapshots,
    required Set<String> removed,
  }) async {
    final current = _read(local);
    if (current == null) return null;
    final raw = await store.getKv(_historyKey);
    final history = raw == null ? null : jsonDecode(raw);
    final known = <String>{...?(history?['known'] as List?)?.cast<String>()};
    final hadKeys = <String>{
      ...?(history?['hadKeys'] as List?)?.cast<String>()
    };
    void remember(Map<String, Map<String, dynamic>> rows) {
      known.addAll(rows.keys);
      for (final row in rows.entries) {
        if (AiProvider.fromJson(row.value).apiKeys.isNotEmpty) {
          hadKeys.add(row.key);
        }
      }
    }

    remember(_read(previous) ?? {});
    final candidates = <String, Map<String, dynamic>>{};
    final stamps = <String, HlcTimestamp>{};
    for (final device in snapshots) {
      final item = device['aiProviders'];
      if (item is! Map) continue;
      final stamp = HlcTimestamp.parse(item['hlc']?.toString());
      final rows = _read(item['entry']);
      if (rows == null) continue;
      for (final row in rows.entries) {
        if (!AiProvider.fromJson(row.value).hasValidKey) continue;
        if (!stamps.containsKey(row.key) || stamp > stamps[row.key]!) {
          candidates[row.key] = row.value;
          stamps[row.key] = stamp;
        }
      }
    }
    // Older builds may have removed a provider without recording its ID.
    // Infer these once on adoption. Later an empty local list can equally
    // mean another account removed the same ID from this shared installation.
    final legacyRemoved = <String>{
      ...?(history?['legacyRemoved'] as List?)?.cast<String>(),
    };
    if (store.accountScope == null ||
        (store.accountScope == Prefs().legacySyncAccountScope &&
            history?['legacyRemoved'] == null)) {
      if (raw == null && local?['value'] == '[]' && known.isEmpty) {
        legacyRemoved.addAll(candidates.keys);
      }
      for (final id in known) {
        final row = current[id];
        if (row == null ||
            hadKeys.contains(id) && AiProvider.fromJson(row).apiKeys.isEmpty) {
          legacyRemoved.add(id);
        }
      }
    }
    var added = 0;
    for (final row in candidates.entries) {
      final id = row.key;
      if (removed.contains(id) || legacyRemoved.contains(id)) continue;
      final existing = current[id];
      if (existing == null) {
        current[id] = row.value;
      } else {
        final here = AiProvider.fromJson(existing);
        final there = AiProvider.fromJson(row.value);
        if (here.apiKeys.isNotEmpty ||
            here.url.trim().isEmpty ||
            here.url != there.url ||
            here.protocol != there.protocol ||
            // A model override can switch API paths and authentication
            // headers even when the provider's default protocol matches.
            here.availableModels.any((model) =>
                here.protocolFor(model) != there.protocolFor(model))) {
          continue;
        }
        current[id] = {...existing, 'apiKeys': row.value['apiKeys']};
      }
      added++;
    }
    Map<String, dynamic>? encode(Map<String, Map<String, dynamic>> rows) =>
        rows.isEmpty
            ? null
            : {'type': 'string', 'value': jsonEncode(rows.values.toList())};

    final localEntry = encode(current);
    final outgoing = removed.isEmpty
        ? current
        : (Map.of(current)..removeWhere((id, _) => removed.contains(id)));
    remember(outgoing);
    return ProviderSettingsSync._(
        known,
        hadKeys,
        legacyRemoved,
        (remote: candidates.length, added: added),
        removed.isEmpty ? localEntry : encode(outgoing),
        localEntry);
  }

  Future<void> save(SyncMetaStore store) => store.setKv(
      _historyKey,
      jsonEncode({
        'known': _known.toList(),
        'hadKeys': _hadKeys.toList(),
        'legacyRemoved': _legacyRemoved.toList(),
        'remote': counts.remote,
        'added': counts.added,
      }));
}

/// Import the legacy account's deletion evidence once. Subsequent revisions
/// belong to the per-object register, even if a different account changes the
/// shared installation's provider list.
class ProviderCredentialHistory {
  ProviderCredentialHistory._(this._data, this._adopt);
  final Map<String, dynamic>? _data;
  final bool _adopt;
  late final _removed = _ids('legacyRemoved');

  Set<String> _ids(String field) =>
      {...?(_data?[field] as List?)?.whereType<String>()};

  void protectRemovals(Map<String, dynamic> current, Iterable<String> incoming,
      {required bool emptyList}) {
    final first = _adopt && _data?['legacyRemoved'] == null;
    if (first) {
      for (final id in _ids('known')) {
        if (!current.containsKey('provider.$id')) _removed.add(id);
      }
    }
    for (final key in incoming.where((k) => k.startsWith('provider.'))) {
      final id = key.substring('provider.'.length);
      // A pre-migration, explicitly empty list used to block first fill.
      if (first && _data == null && emptyList) _removed.add(id);
      if (_removed.contains(id)) current.putIfAbsent(key, () => null);
    }
  }

  /// Keep the original report semantics. A rotation is not a newly filled
  /// slot and multiple devices with a conflicting credential count once.
  Future<void> saveCredentialCounts(SyncMetaStore store,
      {required Map<String, ThoughtVersions> incoming,
      required Map<String, dynamic> before,
      required Map<String, dynamic> after,
      Iterable<Map<String, dynamic>> legacy = const []}) {
    bool usable(dynamic value) =>
        value is Map &&
        value['apiKeys'] is List &&
        (value['apiKeys'] as List).any((key) =>
            key['enabled'] != false &&
            (key['key'] as String).trim().isNotEmpty);
    final available = <String>{
      for (final e in incoming.entries)
        if (e.key.startsWith('provider.') &&
            e.value.heads.values
                .whereType<String>()
                .any((v) => usable(jsonDecode(v))))
          e.key,
      for (final entries in legacy)
        for (final e in entries.entries)
          if (e.key.startsWith('provider.') && usable(e.value)) e.key,
    };
    final added =
        available.where((key) => !usable(before[key]) && usable(after[key]));
    return store.setKv(
        ProviderSettingsSync._historyKey,
        jsonEncode({
          ...?_data,
          'legacyRemoved': _removed.toList(),
          'remote': available.length,
          'added': added.length,
        }));
  }
}

/// Only used after the account's AI and translation credentials opt-in.
/// Addresses, protocol overrides and keys form one indivisible object. Default
/// models and routes belong to the separately selected preferences group.
abstract final class ProviderCredentialsCodec {
  static const _providers = 'aiProviders';
  static const _translation = 'translateServiceConfig_';
  static const _translations = {'deepl', 'microsoftApi', 'googleApi'};
  static const _deepLUrl = 'https://api-free.deepl.com/v2/translate';
  static const _invalid = FormatException('Invalid provider credentials');
  static final _id = RegExp(r'^[a-zA-Z0-9_.-]{1,256}$');
  static final _control = RegExp(r'[\x00-\x1f\x7f]');

  static dynamic _read(Object? raw) {
    if (raw is String) {
      try {
        return jsonDecode(raw);
      } on FormatException {
        // A JSON parser error can contain part of a credential.
      }
    }
    throw _invalid;
  }

  /// Keep the original rows for patching. Replacing the list with only the
  /// received IDs would lose unrelated connections and local-only metadata.
  static Map<String, Map<String, dynamic>> _rows(Object? raw) {
    final result = <String, Map<String, dynamic>>{};
    if (raw == null) return result;
    final rows = _read(raw);
    if (rows is! List) throw _invalid;
    for (final row in rows) {
      if (row is! Map<String, dynamic>) throw _invalid;
      final id = row['id'];
      if (id is! String || !_id.hasMatch(id) || result.containsKey(id)) {
        throw _invalid;
      }
      result[id] = row;
    }
    return result;
  }

  static String _credential(Object? value) {
    if (value is! String || _control.hasMatch(value)) throw _invalid;
    return value;
  }

  static Map<String, dynamic>? _provider(String id, dynamic row,
      {required bool local}) {
    if (row is! Map ||
        row['id'] != id ||
        row['title'] is! String ||
        row['url'] is! String ||
        (!(local && row['protocol'] == null) &&
            !AiProtocol.values.any((p) => p.code == row['protocol'])) ||
        (!local && (row['apiKeys'] is! List || row['models'] is! List))) {
      throw _invalid;
    }
    final AiProvider provider;
    try {
      provider = AiProvider.fromJson({
        for (final field in [
          'id',
          'title',
          'url',
          'protocol',
          'apiKeys',
          'models',
          'modelProtocols',
          'modelContextLimits',
          if (local) 'model',
          if (local) 'reasoningEffort',
        ])
          field: row[field],
      });
    } catch (_) {
      throw _invalid;
    }
    if (provider.modelProtocols.values
        .any((code) => !AiProtocol.values.any((p) => p.code == code))) {
      throw _invalid;
    }
    final keys = row['apiKeys'] as List? ?? const [];
    for (final key in keys) {
      _credential(key['key']);
      if (key['label'] != null && key['label'] is! String) throw _invalid;
    }
    final effective = effectiveAiProviders([provider]).firstOrNull;
    if (effective == null) {
      if (local) return null;
      throw _invalid;
    }
    if (!validServiceAddress(provider.url)) throw _invalid;
    // Older lists stored the only installed model in "model". Do not let
    // choosing a different default reorder the catalog in the sync record.
    final models = {
      for (final m in provider.models)
        if (m.trim().isNotEmpty) m.trim(),
      if (local && provider.model.trim().isNotEmpty) provider.model.trim(),
    };
    return {
      'id': id,
      'title': provider.title,
      'url': provider.url.trim(),
      'protocol': provider.protocol.code,
      'models': models.toList(),
      'modelProtocols': provider.modelProtocols,
      'modelContextLimits': provider.modelContextLimits,
      // UUIDs, rotation cursors and timestamps can differ on devices with
      // identical credentials. None are part of the shared configuration.
      'apiKeys': [
        for (final key in effective.apiKeys)
          if (key.key.trim().isNotEmpty)
            {
              'key': key.key,
              'enabled': key.enabled,
              if (key.label != null) 'label': key.label,
            },
      ],
    };
  }

  static Map<String, String> _translate(String id, dynamic row,
      {required bool local}) {
    if (row is! Map) throw _invalid;
    final result = {'api_key': _credential(row['api_key'])};
    if (id == 'deepl') {
      final url = row['api_url'] ?? (local ? _deepLUrl : null);
      if (url is! String || !validServiceAddress(url)) throw _invalid;
      result['api_url'] = url.trim();
    }
    if (id == 'microsoftApi') {
      final region = row['region'] ?? (local ? '' : null);
      if (region is! String || region.isNotEmpty && !validAzureRegion(region)) {
        throw _invalid;
      }
      result['region'] = region;
    }
    return result;
  }

  static Map<String, dynamic> encode(Map<String, dynamic> local,
      {required Set<String> removedProviders,
      required Set<String> removedTranslations}) {
    final result = <String, dynamic>{
      for (final id in removedProviders)
        if (_id.hasMatch(id)) 'provider.$id': null,
    };
    final rows = _rows(local[_providers]);
    for (final row in rows.values) {
      final id = row['id'] as String;
      final data = _provider(id, row, local: true);
      if (data == null) continue;
      // A provider with its last key removed is still a usable catalog.
      // A key restored under another account must not undo a local deletion.
      if (removedProviders.contains(id) &&
          (data['apiKeys'] as List).isNotEmpty) {
        continue;
      }
      result['provider.$id'] = data;
    }
    for (final id in _translations) {
      final raw = local['$_translation$id'];
      if (removedTranslations.contains(id)) {
        result['translation.$id'] = null;
      } else if (raw != null) {
        result['translation.$id'] = _translate(id, _read(raw), local: true);
      }
    }
    return result;
  }

  /// Use the same migration as the editor before writing a modern list.
  /// A saved list, even [], always takes precedence over stale aiConfig_*.
  static void migrateLocal() {
    final prefs = Prefs().prefs;
    if (!prefs.containsKey(_providers) &&
        buildDefaultAiServices()
            .any((s) => prefs.containsKey('aiConfig_${s.identifier}'))) {
      loadAiProviders();
    }
  }

  /// One-time input from an older device's settings.json entries. Old
  /// snapshots omit deleted objects, so absence never produces a tombstone.
  static Map<String, dynamic> fromLegacy(Map<String, dynamic> entries) {
    final result = <String, dynamic>{};
    if (!entries.containsKey(_providers)) {
      for (final option in buildDefaultAiServices()) {
        final id = option.identifier;
        if (entries['aiConfig_$id']
            case {'entry': {'type': 'string', 'value': String value}}) {
          try {
            final row = _read(value);
            if (row is! Map || row['api_key'] is! String) continue;
            final key = (row['api_key'] as String).trim();
            // The fixed OpenAI ID historically shipped with two unrelated
            // default hosts. Never infer the sender's host from this build.
            if (key.isEmpty ||
                key == option.defaultApiKey ||
                (id == 'openai' && row['url'] == null)) {
              continue;
            }
            final data = _provider(
                id,
                {
                  ...option.template.toJson(),
                  'url': row['url'] ?? option.defaultUrl,
                  'model': row['model'] ?? option.defaultModel,
                  'apiKeys': [
                    {'key': key}
                  ],
                },
                local: true);
            if (data != null) result['provider.$id'] = data;
          } on FormatException {
            // Keep independent, readable legacy services available.
          }
        }
      }
    }
    for (final key in [
      _providers,
      for (final id in _translations) '$_translation$id'
    ]) {
      if (entries[key]
          case {'entry': {'type': 'string', 'value': String value}}) {
        try {
          result.addAll(encode({key: value},
              removedProviders: {}, removedTranslations: {}));
        } on FormatException {
          // A malformed old record is not a deletion of any other service.
        }
      }
    }
    return result;
  }

  static Map<String, dynamic> sanitize(Map<String, dynamic> remote) {
    final result = <String, dynamic>{};
    for (final e in remote.entries) {
      if (e.key.startsWith('provider.')) {
        final id = e.key.substring('provider.'.length);
        if (!_id.hasMatch(id)) throw _invalid;
        result[e.key] =
            e.value == null ? null : _provider(id, e.value, local: false);
      } else if (e.key.startsWith('translation.')) {
        final id = e.key.substring('translation.'.length);
        if (!_translations.contains(id)) continue;
        result[e.key] =
            e.value == null ? null : _translate(id, e.value, local: false);
      }
    }
    return result;
  }

  static List<AiApiKey> _localKeys(Map<String, dynamic> row) {
    try {
      return AiProvider.fromJson(row).apiKeys.toList();
    } catch (_) {
      throw _invalid;
    }
  }

  static Map<String, dynamic> decode(
      Map<String, dynamic> remote, Map<String, dynamic> local) {
    final patch = <String, dynamic>{};
    Map<String, Map<String, dynamic>>? rows;
    for (final entry in sanitize(remote).entries) {
      final data = entry.value;
      if (entry.key.startsWith('translation.')) {
        final id = entry.key.substring('translation.'.length);
        patch['$_translation$id'] = data == null ? null : jsonEncode(data);
        continue;
      }
      final id = entry.key.substring('provider.'.length);
      rows ??= _rows(local[_providers]);
      if (data == null) {
        rows.remove(id);
        continue;
      }
      final old = rows[id];
      final models = data['models'] as List;
      final previous = old == null ? <AiApiKey>[] : _localKeys(old);
      final keys = <Map<String, dynamic>>[];
      for (final key in data['apiKeys'] as List) {
        final index = previous.indexWhere((k) => k.key == key['key']);
        final existing = index < 0 ? null : previous.removeAt(index);
        keys.add({
          'id': existing?.id ?? const Uuid().v4(),
          if (existing?.createdAt != null)
            'createdAt': existing!.createdAt!.toIso8601String(),
          ...key as Map<String, dynamic>,
        });
      }
      rows[id] = {
        ...?old,
        ...data as Map<String, dynamic>,
        'model': models.contains(old?['model']) ? old!['model'] : '',
        'apiKeys': keys,
      };
    }
    // Persist [] to prevent pre-migration aiConfig_* keys from resurfacing.
    if (rows != null) patch[_providers] = jsonEncode(rows.values.toList());
    return patch;
  }
}
