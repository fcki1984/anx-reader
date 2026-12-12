import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';

/// Optional Sync v2 modules:
/// 1. AI Conversation History (`Prefs().syncAiHistory`, default OFF)
/// 2. Grouped App Settings:
///    - General & AI config (`Prefs().syncGeneralSettings`, default OFF)
///    - Optional API keys (`Prefs().syncAiApiKeys`, default OFF)
///    - Reading Layout & Appearance (`Prefs().syncAppearanceSettings`, default OFF)
class SyncOptionalModules {
  static const String _kvAiTombstones = 'opt_ai_tombstones_json';
  static const String _kvAiLastIds = 'opt_ai_last_ids_json';
  static const String _kvAiLastHash = 'opt_ai_last_hash';
  static const String _kvSettingsMeta = 'opt_settings_hlc_json';
  static const String _kvSettingsLastHash = 'opt_settings_last_hash';

  static const int _maxSyncedInlineDataUrlChars = 32 * 1024;

  // ---- Key allowlists for grouped settings sync ----

  /// Non-secret general / AI workflow preferences (safe across phone & tablet).
  static const Set<String> generalSettingKeys = {
    'locale',
    'aiReadingPersona',
    'aiCustomSystemPrompt',
    'aiQuickPrompts',
    'aiEnabledTools',
    'enabledAiTools',
    'userPrompts',
    'aiPromptOverrides',
    'selectedAiService',
    'aiTranslateServiceId',
    'aiVisionServiceId',
    'aiTranslateProviderId',
    'aiVisionProviderId',
    'translateService',
    'translateFrom',
    'translateTo',
    'autoTranslateSelection',
    'fullTextTranslateService',
    'ttsService',
    'ttsRate',
    'ttsPitch',
    'ttsVolume',
    'maxAiCacheCount',
  };

  /// Sensitive AI/translation provider credential prefixes (ONLY included when
  /// the user explicitly opts into `syncAiApiKeys`).
  static const List<String> secretKeyPrefixes = [
    'aiConfig_',
    'aiProvidersV1',
    'translateServiceConfig_',
  ];

  /// Device-specific layout & reading appearance preferences (OFF by default
  /// so phones and tablets keep independent font sizes/margins/layouts).
  static const Set<String> appearanceSettingKeys = {
    'themeMode',
    'themeColor',
    'trueDarkMode',
    'eInkMode',
    'bookStyle',
    'readStyle',
    'readTheme',
    'font',
    'pageTurnStyle',
    'pageTurningType',
    'writingMode',
    'textAlignment',
    'useBookStyles',
    'customCSS',
    'customCSSEnabled',
    'readingInfo',
    'bgimg',
    'bgimgFit',
    'autoAdjustReadingTheme',
    'annotationType',
    'annotationColor',
    'hideStatusBar',
    'awakeTime',
    'openBookAnimation',
  };

  // =========================================================================
  // 1. AI Conversation History Sync
  // =========================================================================

  static Future<String?> syncAiHistory({
    required SyncClientBase client,
    required SyncMetaStore metaStore,
    required String localDeviceId,
    required List<String> remoteDeviceIds,
    required Map<int, String> localBookIdToKey,
    required Map<String, int> bookKeyToLocalId,
    Future<List<AiChatHistoryEntry>> Function()? readLocalHistory,
    Future<void> Function(List<AiChatHistoryEntry> entries)? replaceLocalHistory,
  }) async {
    final readHistoryFn = readLocalHistory ?? AiHistoryStore.readHistory;
    final replaceHistoryFn =
        replaceLocalHistory ?? AiHistoryStore.replaceAllHistory;

    final localEntries = await readHistoryFn();
    final tombstones = await _loadAiTombstones(metaStore);
    final prevIds = await _loadAiLastIds(metaStore);

    // Detect conversations deleted locally since the last AI sync.
    final currentLocalIds = localEntries.map((e) => e.id).toSet();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    for (final oldId in prevIds) {
      if (!currentLocalIds.contains(oldId)) {
        tombstones[oldId] = (tombstones[oldId] ?? 0) > nowMs
            ? tombstones[oldId]!
            : nowMs;
      }
    }
    // If a conversation was re-created/updated later than its tombstone, lift it.
    for (final entry in localEntries) {
      final deletedAt = tombstones[entry.id];
      if (deletedAt != null && entry.updatedAt > deletedAt) {
        tombstones.remove(entry.id);
      }
    }

    // Build map of merged conversations starting from local.
    final merged = <String, _SyncedAiConversation>{};
    for (final entry in localEntries) {
      final bookKey =
          entry.bookId != null ? localBookIdToKey[entry.bookId!] : null;
      merged[entry.id] = _SyncedAiConversation(
        entry: entry,
        bookKey: bookKey,
      );
    }

    // Pull other devices' ai_history.json files and merge deterministically.
    var localChanged = false;
    for (final devId in remoteDeviceIds) {
      if (devId == localDeviceId) continue;
      Uint8List? rawBytes;
      try {
        rawBytes = await client.readBytes(
          'anx/sync_v2/devices/$devId/ai_history.json',
        );
      } catch (e) {
        AnxLog.warning('SyncV2: failed to read AI history for $devId: $e');
        continue;
      }
      if (rawBytes == null || rawBytes.isEmpty) continue;
      try {
        final decoded = jsonDecode(utf8.decode(rawBytes));
        if (decoded is! Map) continue;

        final remoteTombstones = decoded['tombstones'];
        if (remoteTombstones is Map) {
          for (final t in remoteTombstones.entries) {
            final ts = (t.value as num?)?.toInt() ?? 0;
            if (ts > (tombstones[t.key.toString()] ?? 0)) {
              tombstones[t.key.toString()] = ts;
            }
          }
        }

        final remoteItems = decoded['conversations'];
        if (remoteItems is List) {
          for (final item in remoteItems) {
            if (item is! Map) continue;
            final map = item.map((k, v) => MapEntry(k.toString(), v));
            final parsed = AiChatHistoryEntry.fromJson(map);
            if (parsed.id.isEmpty) continue;
            final rBookKey = map['bookKey']?.toString();
            final mappedBookId = (rBookKey != null && rBookKey.isNotEmpty)
                ? bookKeyToLocalId[rBookKey]
                : parsed.bookId;
            final remapped = parsed.copyWith(bookId: mappedBookId);

            final deletedAt = tombstones[remapped.id];
            if (deletedAt != null && deletedAt >= remapped.updatedAt) {
              continue;
            }

            final existing = merged[remapped.id];
            if (existing == null) {
              merged[remapped.id] = _SyncedAiConversation(
                entry: remapped,
                bookKey: rBookKey,
              );
              localChanged = true;
            } else if (_shouldPreferIncomingAi(existing.entry, remapped)) {
              merged[remapped.id] = _SyncedAiConversation(
                entry: remapped,
                bookKey: rBookKey ?? existing.bookKey,
              );
              localChanged = true;
            }
          }
        }
      } catch (e) {
        AnxLog.warning('SyncV2: invalid AI history JSON for $devId: $e');
      }
    }

    // Apply tombstones to merged set.
    final keysToRemove = <String>[];
    for (final entry in merged.entries) {
      final deletedAt = tombstones[entry.key];
      if (deletedAt != null && deletedAt >= entry.value.entry.updatedAt) {
        keysToRemove.add(entry.key);
      }
    }
    if (keysToRemove.isNotEmpty) {
      for (final k in keysToRemove) {
        merged.remove(k);
      }
      localChanged = true;
    }

    // Persist merged list locally if changed.
    final sortedMerged = merged.values.toList()
      ..sort((a, b) => b.entry.updatedAt.compareTo(a.entry.updatedAt));
    if (localChanged) {
      await replaceHistoryFn(
        sortedMerged.map((e) => e.entry).toList(growable: false),
      );
    }

    // Build sanitized own payload and upload ONLY if hash changed.
    final sanitizedConversations = sortedMerged.map((item) {
      final map = _sanitizeAiEntryForSync(item.entry).toJson();
      if (item.bookKey != null && item.bookKey!.isNotEmpty) {
        map['bookKey'] = item.bookKey;
      }
      return map;
    }).toList(growable: false);

    final payload = {
      'schemaVersion': syncV2SchemaVersion,
      'deviceId': localDeviceId,
      'tombstones': {
        for (final k in (tombstones.keys.toList()..sort())) k: tombstones[k],
      },
      'conversations': sanitizedConversations,
    };
    final encoded = jsonEncode(payload);
    final hash = sha256.convert(utf8.encode(encoded)).toString();
    final lastHash = await metaStore.getKv(_kvAiLastHash);

    if (hash != lastHash) {
      await client.writeBytesAtomic(
        'anx/sync_v2/devices/$localDeviceId/ai_history.json',
        Uint8List.fromList(utf8.encode(encoded)),
      );
      await metaStore.setKv(_kvAiLastHash, hash);
    }

    await metaStore.setKv(_kvAiTombstones, jsonEncode(tombstones));
    await metaStore.setKv(
      _kvAiLastIds,
      jsonEncode(sortedMerged.map((e) => e.entry.id).toList()),
    );
    return hash;
  }

  static bool _shouldPreferIncomingAi(
    AiChatHistoryEntry existing,
    AiChatHistoryEntry incoming,
  ) {
    if (incoming.updatedAt != existing.updatedAt) {
      return incoming.updatedAt > existing.updatedAt;
    }
    return incoming.messages.length > existing.messages.length;
  }

  static AiChatHistoryEntry _sanitizeAiEntryForSync(AiChatHistoryEntry entry) {
    bool changed = false;
    final sanitizedMessages = <ChatMessage>[];
    for (final msg in entry.messages) {
      if (msg is! HumanChatMessage) {
        sanitizedMessages.add(msg);
        continue;
      }
      final content = msg.content;
      if (content is ChatMessageContentImage) {
        if (_shouldStripImage(content)) {
          changed = true;
          sanitizedMessages.add(
            HumanChatMessage(
              content: ChatMessageContent.text(
                '[Image attachment kept on origin device]',
              ),
            ),
          );
        } else {
          sanitizedMessages.add(msg);
        }
      } else if (content is ChatMessageContentMultiModal) {
        bool partsChanged = false;
        final nextParts = <ChatMessageContent>[];
        for (final part in content.parts) {
          if (part is ChatMessageContentImage && _shouldStripImage(part)) {
            partsChanged = true;
            nextParts.add(
              ChatMessageContent.text(
                '[Image attachment kept on origin device]',
              ),
            );
          } else {
            nextParts.add(part);
          }
        }
        if (partsChanged) {
          changed = true;
          sanitizedMessages.add(
            HumanChatMessage(
              content: ChatMessageContentMultiModal(parts: nextParts),
            ),
          );
        } else {
          sanitizedMessages.add(msg);
        }
      } else {
        sanitizedMessages.add(msg);
      }
    }
    return changed ? entry.copyWith(messages: sanitizedMessages) : entry;
  }

  static bool _shouldStripImage(ChatMessageContentImage image) {
    final raw = image.data.trim();
    return raw.length > _maxSyncedInlineDataUrlChars ||
        raw.startsWith(AiHistoryStore.imageCacheScheme);
  }

  static Future<Map<String, int>> _loadAiTombstones(
    SyncMetaStore metaStore,
  ) async {
    final raw = await metaStore.getKv(_kvAiTombstones);
    if (raw == null) return <String, int>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return {
          for (final e in decoded.entries)
            if (e.value is num) e.key.toString(): (e.value as num).toInt(),
        };
      }
    } catch (_) {}
    return <String, int>{};
  }

  static Future<Set<String>> _loadAiLastIds(SyncMetaStore metaStore) async {
    final raw = await metaStore.getKv(_kvAiLastIds);
    if (raw == null) return <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toSet();
      }
    } catch (_) {}
    return <String>{};
  }

  // =========================================================================
  // 2. Opt-in Grouped App Settings Sync
  // =========================================================================

  static Future<String?> syncSettings({
    required SyncClientBase client,
    required SyncMetaStore metaStore,
    required HlcClock clock,
    required String localDeviceId,
    required List<String> remoteDeviceIds,
    required bool syncGeneral,
    required bool syncApiKeys,
    required bool syncAppearance,
    Future<Map<String, dynamic>> Function()? readLocalPrefsBackup,
    Future<void> Function(Map<String, dynamic> entries)? applyLocalPrefsEntries,
  }) async {
    if (!syncGeneral && !syncAppearance) {
      return null;
    }

    final readBackup =
        readLocalPrefsBackup ?? () => Prefs().buildPrefsBackupMap();
    final applyEntries = applyLocalPrefsEntries ??
        (Map<String, dynamic> entries) => Prefs().applyPrefsBackupMap(entries);

    // Load previously stored per-key HLC + value map.
    final prevMeta = await _loadSettingsMeta(metaStore);
    final isFirstSettingsBootstrap = prevMeta.isEmpty;

    // Fetch remote devices' settings FIRST so a brand-new device joining
    // settings sync for the first time does not clobber existing cloud
    // settings with its local factory defaults.
    final remoteEntriesList = <Map<String, dynamic>>[];
    for (final devId in remoteDeviceIds) {
      if (devId == localDeviceId) continue;
      Uint8List? rawBytes;
      try {
        rawBytes = await client.readBytes(
          'anx/sync_v2/devices/$devId/settings.json',
        );
      } catch (e) {
        AnxLog.warning('SyncV2: failed to read settings for $devId: $e');
        // A failed read is not an empty cloud. Retry without publishing defaults.
        rethrow;
      }
      if (rawBytes == null || rawBytes.isEmpty) continue;
      try {
        final decoded = jsonDecode(utf8.decode(rawBytes));
        if (decoded is Map && decoded['entries'] is Map) {
          remoteEntriesList.add(
            (decoded['entries'] as Map)
                .map((k, v) => MapEntry(k.toString(), v)),
          );
        }
      } catch (e) {
        AnxLog.warning('SyncV2: invalid settings JSON for $devId: $e');
      }
    }

    // Prefs backups are flat. Older adapters wrap the typed entries.
    // Read after the network round trip so edits made while waiting are kept.
    final fullBackup = await readBackup();
    final rawEntries = fullBackup['entries'] is Map
        ? fullBackup['entries'] as Map
        : fullBackup;
    final localEntries = <String, dynamic>{};
    for (final e in rawEntries.entries) {
      final key = e.key.toString();
      if (rawEntries.containsKey('aiProviders') && _legacyAiKey(key)) {
        // Migrated configs may still contain credentials since deleted in the UI.
        continue;
      }
      if (_isKeySelectedForSync(
            key,
            syncGeneral: syncGeneral,
            syncApiKeys: syncApiKeys,
            syncAppearance: syncAppearance,
          ) &&
          _validSetting(key, e.value)) {
        localEntries[key] = e.value;
      }
    }

    final hasRemoteSettings = remoteEntriesList.isNotEmpty;
    final merged = <String, _SettingHlcEntry>{};

    for (final entry in localEntries.entries) {
      final prev = prevMeta[entry.key];
      final encodedVal = jsonEncode(entry.value);
      if (prev == null) {
        final stamp = (isFirstSettingsBootstrap && hasRemoteSettings)
            ? HlcTimestamp(wallTimeMs: 1, counter: 0, nodeId: localDeviceId)
            : clock.tick();
        merged[entry.key] = _SettingHlcEntry(
          value: entry.value,
          hlc: stamp,
        );
      } else if (jsonEncode(prev.value) != encodedVal) {
        merged[entry.key] = _SettingHlcEntry(
          value: entry.value,
          hlc: clock.tick(),
        );
      } else {
        merged[entry.key] = prev;
      }
    }

    // Merge ONLY keys belonging to the groups THIS device opted into!
    final toApplyLocally = <String, dynamic>{};
    // Credentials are a bootstrap aid, never an instruction to replace an
    // existing device's provider list or revive a key removed there.
    final hasLocalAi = rawEntries.keys
        .any((key) => key == 'aiProviders' || _legacyAiKey(key.toString()));
    final hasModernRemote =
        remoteEntriesList.any((entries) => entries.containsKey('aiProviders'));
    for (final items in remoteEntriesList) {
      for (final e in items.entries) {
        final key = e.key;
        if ((key == 'aiProviders' || _legacyAiKey(key)) &&
            (hasLocalAi || (_legacyAiKey(key) && hasModernRemote))) {
          continue;
        }
        if (key.startsWith('translateServiceConfig_') &&
            rawEntries.containsKey(key)) {
          continue;
        }
        if (!_isKeySelectedForSync(
          key,
          syncGeneral: syncGeneral,
          syncApiKeys: syncApiKeys,
          syncAppearance: syncAppearance,
        )) {
          continue;
        }
        if (e.value is! Map) continue;
        final valMap =
            (e.value as Map).map((k, v) => MapEntry(k.toString(), v));
        final incHlc = HlcTimestamp.parse(valMap['hlc']?.toString());
        clock.observe(incHlc);
        final incVal = valMap['entry'];
        if (!_validSetting(key, incVal)) continue;
        final cur = merged[key];
        if (cur == null || incHlc > cur.hlc) {
          merged[key] = _SettingHlcEntry(value: incVal, hlc: incHlc);
          toApplyLocally[key] = incVal;
        }
      }
    }

    if (toApplyLocally.isNotEmpty) {
      await applyEntries(toApplyLocally);
    }

    await _saveSettingsMeta(metaStore, merged);

    final sortedKeys = merged.keys.toList()..sort();
    final payload = {
      'schemaVersion': syncV2SchemaVersion,
      'deviceId': localDeviceId,
      'entries': {
        for (final k in sortedKeys)
          k: {
            'hlc': merged[k]!.hlc.encode(),
            'entry': merged[k]!.value,
          },
      },
    };
    final encoded = jsonEncode(payload);
    final hash = sha256.convert(utf8.encode(encoded)).toString();
    final lastHash = await metaStore.getKv(_kvSettingsLastHash);

    if (hash != lastHash) {
      await client.writeBytesAtomic(
        'anx/sync_v2/devices/$localDeviceId/settings.json',
        Uint8List.fromList(utf8.encode(encoded)),
      );
      await metaStore.setKv(_kvSettingsLastHash, hash);
    }
    return hash;
  }

  static bool _legacyAiKey(String key) =>
      key.startsWith('aiConfig_') || key.startsWith('aiProvidersV1');

  static bool _isKeySelectedForSync(
    String key, {
    required bool syncGeneral,
    required bool syncApiKeys,
    required bool syncAppearance,
  }) {
    final isSecret = key == 'aiProviders' ||
        secretKeyPrefixes.any((prefix) => key.startsWith(prefix));
    if (isSecret) {
      return syncGeneral && syncApiKeys;
    }
    if (syncGeneral &&
        (generalSettingKeys.contains(key) ||
            key.startsWith('aiRoute_') ||
            key.startsWith('aiPrompt_'))) {
      return true;
    }
    if (syncAppearance && appearanceSettingKeys.contains(key)) {
      return true;
    }
    return false;
  }

  static bool _validSetting(String key, dynamic entry) {
    if (entry is! Map) return false;
    final value = entry['value'];
    if (key.startsWith('aiRoute_')) {
      if (entry['type'] != 'string' || value is! String) return false;
      if (value.isEmpty) return true;
      try {
        final route = jsonDecode(value);
        return route is Map &&
            route.length == 2 &&
            route['providerId'] is String &&
            route['model'] is String;
      } on FormatException {
        return false;
      }
    }
    if (key == 'aiProviders') {
      if (entry['type'] != 'string' || value is! String) return false;
      try {
        final providers = jsonDecode(value) as List;
        return providers.isNotEmpty &&
            providers.every((p) =>
                AiProvider.fromJson(p as Map<String, dynamic>).id.isNotEmpty);
      } catch (_) {
        return false;
      }
    }
    return true;
  }

  static Future<Map<String, _SettingHlcEntry>> _loadSettingsMeta(
    SyncMetaStore metaStore,
  ) async {
    final raw = await metaStore.getKv(_kvSettingsMeta);
    if (raw == null) return <String, _SettingHlcEntry>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        final out = <String, _SettingHlcEntry>{};
        for (final e in decoded.entries) {
          if (e.value is Map) {
            final m = (e.value as Map).map((k, v) => MapEntry(k.toString(), v));
            out[e.key.toString()] = _SettingHlcEntry(
              value: m['entry'],
              hlc: HlcTimestamp.parse(m['hlc']?.toString()),
            );
          }
        }
        return out;
      }
    } catch (_) {}
    return <String, _SettingHlcEntry>{};
  }

  static Future<void> _saveSettingsMeta(
    SyncMetaStore metaStore,
    Map<String, _SettingHlcEntry> map,
  ) async {
    final encoded = jsonEncode({
      for (final e in map.entries)
        e.key: {
          'hlc': e.value.hlc.encode(),
          'entry': e.value.value,
        },
    });
    await metaStore.setKv(_kvSettingsMeta, encoded);
  }
}

class _SyncedAiConversation {
  const _SyncedAiConversation({
    required this.entry,
    this.bookKey,
  });

  final AiChatHistoryEntry entry;
  final String? bookKey;
}

class _SettingHlcEntry {
  const _SettingHlcEntry({
    required this.value,
    required this.hlc,
  });

  final dynamic value;
  final HlcTimestamp hlc;
}
