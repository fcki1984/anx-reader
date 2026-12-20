import 'dart:convert';

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';

typedef ProviderSyncCounts = ({int remote, int added});

/// Keep only provider IDs locally to distinguish a new connection from one
/// removed on this device. These IDs and counts never go into settings.json.
class ProviderSettingsSync {
  static const _historyKey = 'opt_provider_history';
  final Set<String> _known;
  final Set<String> _hadKeys;
  final ProviderSyncCounts counts;
  final Map<String, dynamic>? entry;

  ProviderSettingsSync._(this._known, this._hadKeys, this.counts, this.entry);

  static Future<ProviderSyncCounts?> lastCounts(SyncMetaStore store) async {
    final raw = await store.getKv(_historyKey);
    if (raw == null) return null;
    final data = jsonDecode(raw);
    return (remote: data['remote'] as int, added: data['added'] as int);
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
    // An explicitly emptied list from a pre-history build cannot tell us
    // which providers were deleted. Do not silently restore that snapshot.
    if (raw == null && local?['value'] == '[]' && known.isEmpty) {
      known.addAll(candidates.keys);
    }
    var added = 0;
    for (final row in candidates.entries) {
      final id = row.key;
      if (removed.contains(id)) continue;
      final existing = current[id];
      if (existing == null) {
        if (known.contains(id)) continue;
        current[id] = row.value;
      } else {
        final here = AiProvider.fromJson(existing);
        final there = AiProvider.fromJson(row.value);
        if (hadKeys.contains(id) ||
            here.apiKeys.isNotEmpty ||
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
    remember(current);
    return ProviderSettingsSync._(
        known,
        hadKeys,
        (remote: candidates.length, added: added),
        current.isEmpty
            ? null
            : {'type': 'string', 'value': jsonEncode(current.values.toList())});
  }

  Future<void> save(SyncMetaStore store) => store.setKv(
      _historyKey,
      jsonEncode({
        'known': _known.toList(),
        'hadKeys': _hadKeys.toList(),
        'remote': counts.remote,
        'added': counts.added,
      }));
}
