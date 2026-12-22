import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/sync/v2/preference_groups.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/retired_devices.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/translate/index.dart' show TranslateService;
import 'package:anx_reader/service/tts/tts_service.dart' show TtsService;
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';

/// Optional Sync v2 modules:
/// 1. AI Conversation History (`Prefs().syncAiHistory`, default OFF)
/// 2. Grouped App Settings:
///    - General & AI config (`Prefs().syncGeneralSettings`, default OFF)
///    - Optional API keys (`Prefs().syncAiApiKeys`, default OFF)
///    - Reading Layout & Appearance (`Prefs().syncAppearanceSettings`, default OFF)
class SyncOptionalModules {
  static void _requireAccount(SyncMetaStore store) {
    if (store.accountScope != null &&
        store.accountScope != Prefs().syncAccountScope) {
      throw StateError('Sync account changed');
    }
  }

  static const String _kvAiTombstones = 'opt_ai_tombstones_json';
  static const String _kvAiLastIds = 'opt_ai_last_ids_json';
  static const String _kvAiLastHash = 'opt_ai_last_hash';
  static const String _kvSettingsMeta = 'opt_settings_hlc_json';
  static const String _kvSettingsLastHash = 'opt_settings_last_hash';

  // ---- Key allowlists for grouped settings sync ----

  /// Non-secret general / AI workflow preferences (safe across phone & tablet).
  static const Set<String> generalSettingKeys = {
    'locale',
    'aiReadingPersona',
    'aiCustomSystemPrompt',
    'aiQuickPrompts',
    'userPrompts',
    'aiPromptOverrides',
    'selectedAiService',
    'aiTranslateServiceId',
    'aiVisionServiceId',
    'aiTranslateProviderId',
    'aiVisionProviderId',
    'aiRoute_chat',
    'aiRoute_inline',
    'aiRoute_translate',
    'aiRoute_ocr',
    'aiRoute_title',
    'translateService',
    'translateFrom',
    'translateTo',
    'fullTextTranslateService',
    'ttsService',
    'ttsRate',
    'ttsPitch',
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
    'bookshelfListView',
    'themeMode',
    'themeColor',
    'trueDarkMode',
    'eInkMode',
    'bookStyle',
    'readStyle',
    'readTheme',
    'font',
    'pageTurnStyle',
    'pageCurlEnabled',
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
    Set<String> expectedRemoteDeviceIds = const {},
    void Function()? onUploaded,
    void Function()? onApplied,
    required Map<int, String> localBookIdToKey,
    required Map<String, int> bookKeyToLocalId,
    Future<List<AiChatHistoryEntry>> Function()? readLocalHistory,
    Future<void> Function(List<AiChatHistoryEntry> entries)?
        replaceLocalHistory,
  }) async {
    if (readLocalHistory == null) _requireAccount(metaStore);
    final snapshot =
        readLocalHistory == null ? await AiHistoryStore.readForSync() : null;
    final localEntries = snapshot?.entries ?? await readLocalHistory!();
    final tombstones = await _loadAiTombstones(metaStore);
    final prevIds = await _loadAiLastIds(metaStore);
    final lastHash = await metaStore.getKv(_kvAiLastHash);

    // Missing cache entries are never evidence of deletion.
    for (final event
        in snapshot?.deletes.entries ?? const <MapEntry<String, int>>[]) {
      if (event.value > (tombstones[event.key] ?? 0)) {
        tombstones[event.key] = event.value;
      }
    }
    final deletedMessages =
        snapshot?.deletedMessages ?? <String, Set<String>>{};

    final ordinaryClears = snapshot?.ordinaryClears ?? <String, Set<String>>{};

    // A numeric book ID belongs only to its originating installation.
    // Once we have a stable key, never fall back to another book's local ID.
    AiChatHistoryEntry mapBook(AiChatHistoryEntry entry,
        {required bool local}) {
      final key =
          entry.bookKey ?? (local ? localBookIdToKey[entry.bookId] : null);
      final id = key == null && local
          ? entry.bookId
          : key != null && !key.startsWith('title:')
              ? bookKeyToLocalId[key]
              : null;
      if (key == entry.bookKey && id == entry.bookId) return entry;
      return entry.copyWith(bookKey: key, bookId: id, clearBookId: id == null);
    }

    var remappedLocally = false;
    final merged = <String, AiChatHistoryEntry>{};
    for (final entry in localEntries) {
      final mapped = mapBook(entry, local: true);
      if (!identical(mapped, entry)) remappedLocally = true;
      merged[entry.id] = mapped;
    }

    // Keep the only cloud copy of a conversation even when this device has
    // evicted it locally. Last IDs are a hint to fetch our old snapshot only.
    final devices = remoteDeviceIds.toSet()..remove(localDeviceId);
    if (prevIds.any((id) => !merged.containsKey(id)) ||
        (prevIds.isEmpty && lastHash != null)) {
      devices.add(localDeviceId);
    }
    final beforeMerge = Map.of(merged);
    for (final devId in devices) {
      final decoded = await _readOptionalFile(
        client,
        devId,
        'ai_history.json',
        requiredFile: expectedRemoteDeviceIds.contains(devId),
      );
      if (decoded == null) continue;
      final remoteItems = decoded['conversations'];
      final remoteTombstones = decoded['tombstones'];
      if (remoteItems is! List ||
          (remoteTombstones != null && remoteTombstones is! Map)) {
        throw const FormatException('Invalid AI history snapshot');
      }
      if (remoteTombstones is Map) {
        for (final t in remoteTombstones.entries) {
          final ts = (t.value as num?)?.toInt() ?? 0;
          if (ts > (tombstones[t.key.toString()] ?? 0)) {
            tombstones[t.key.toString()] = ts;
          }
        }
      }

      final clears = decoded['ordinaryClears'];
      if (clears != null) {
        for (final e in (clears as Map).entries) {
          (ordinaryClears[e.key] ??= <String>{})
              .addAll(List<String>.from(e.value));
        }
      }
      final seen = decoded['deletedMessages'];
      if (seen is Map) {
        for (final entry in seen.entries) {
          // A different device snapshot may carry the tombstone. Resolve
          // its presence only after reading all peers, in either order.
          (deletedMessages[entry.key] ??= <String>{})
              .addAll(List<String>.from(entry.value));
        }
      }

      for (final item in remoteItems) {
        final incoming = mapBook(
            _sanitizeAiEntryForSync(AiChatHistoryEntry.fromSyncJson(item),
                incoming: true),
            local: false);
        if (tombstones.containsKey(incoming.id)) continue;

        final existing = merged[incoming.id];
        final result = existing == null
            ? incoming
            : _mergeConversation(existing, incoming);
        merged[incoming.id] = result;
      }
    }

    deletedMessages.removeWhere((key, _) => !tombstones.containsKey(key));
    // A later timestamp does not prove that the deletion was observed.
    // Review only this device's own transcript, never a stale forwarded copy.
    for (final id in tombstones.keys) {
      deletedMessages.putIfAbsent(id, () => <String>{});
      merged.remove(id);
    }
    // Resolve only after all peers have contributed edits and branches.
    // Older clients ignore this optional field and never see a hard delete.
    merged.removeWhere((id, item) =>
        !item.pinned &&
        !item.archived &&
        ordinaryClears[id]?.contains(item.cleanupVersion) == true);
    final localChanged = beforeMerge.length != merged.length ||
        merged.entries.any((e) => !identical(beforeMerge[e.key], e.value));
    final sortedMerged = merged.values.toList()
      ..sort((a, b) {
        final time = b.updatedAt.compareTo(a.updatedAt);
        return time != 0 ? time : a.id.compareTo(b.id);
      });

    // Keep the legacy messages array, without exporting a device-local ID.
    final sanitizedConversations = sortedMerged.map((entry) {
      return _sanitizeAiEntryForSync(entry).toJson()..remove('bookId');
    }).toList(growable: false);

    final payload = {
      'schemaVersion': syncV2SchemaVersion,
      'deviceId': localDeviceId,
      'tombstones': {
        for (final k in (tombstones.keys.toList()..sort())) k: tombstones[k],
      },
      if (tombstones.isNotEmpty)
        'deletedMessages': {
          for (final key in tombstones.keys.toList()..sort())
            key: deletedMessages[key]!.toList()..sort(),
        },
      if (ordinaryClears.isNotEmpty)
        'ordinaryClears': {
          for (final key in ordinaryClears.keys.toList()..sort())
            key: ordinaryClears[key]!.toList()..sort(),
        },
      'conversations': sanitizedConversations,
    };
    final encoded = jsonEncode(payload);
    final hash = sha256.convert(utf8.encode(encoded)).toString();
    if (hash != lastHash) {
      await client.writeBytesAtomic(
        'anx/sync_v2/devices/$localDeviceId/ai_history.json',
        Uint8List.fromList(utf8.encode(encoded)),
      );
      onUploaded?.call();
      await metaStore.setKv(_kvAiLastHash, hash);
    }

    await metaStore.setKv(_kvAiTombstones, jsonEncode(tombstones));
    await metaStore.setKv(
      _kvAiLastIds,
      jsonEncode(sortedMerged.map((e) => e.id).toList()),
    );
    final entries = localChanged || remappedLocally ? sortedMerged : null;
    if (snapshot != null) {
      _requireAccount(metaStore);
      await AiHistoryStore.completeSync(
          snapshot: snapshot,
          entries: entries,
          ordinaryClears: ordinaryClears,
          deletedMessages: deletedMessages);
    } else if (entries != null) {
      await (replaceLocalHistory ?? AiHistoryStore.replaceAllHistory)(entries);
    }
    if (localChanged) onApplied?.call();
    return hash;
  }

  static Future<Map<String, dynamic>?> _readOptionalFile(
    SyncClientBase client,
    String deviceId,
    String filename, {
    required bool requiredFile,
  }) async {
    final bytes =
        await client.readBytes('anx/sync_v2/devices/$deviceId/$filename');
    if (bytes == null) {
      if (requiredFile) throw StateError('Missing published $filename');
      return null;
    }
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map<String, dynamic>) {
      throw FormatException('Invalid $filename');
    }
    return decoded;
  }

  static AiChatHistoryEntry _mergeConversation(
    AiChatHistoryEntry local,
    AiChatHistoryEntry remote,
  ) {
    final updates = <String, int>{};
    T choose<T>(String field, T a, T b) {
      final left = local.fieldUpdates[field] ?? 0;
      final right = remote.fieldUpdates[field] ?? 0;
      if (left > 0 || right > 0) updates[field] = left > right ? left : right;
      if (left != right) return left > right ? a : b;
      // Legacy records have no field timestamps. Preserve non-empty values
      // and use a stable tie break so peers converge regardless of read order.
      if (a is List<String> && b is List<String>) {
        if (a.isEmpty != b.isEmpty) return a.isEmpty ? b : a;
        return jsonEncode(a).compareTo(jsonEncode(b)) >= 0 ? a : b;
      }
      return (a?.toString() ?? '').compareTo(b?.toString() ?? '') >= 0 ? a : b;
    }

    final title = choose('customTitle', local.customTitle, remote.customTitle);
    final generated =
        choose('generatedTitle', local.generatedTitle, remote.generatedTitle);
    final pinned = choose('pinned', local.pinned, remote.pinned);
    final archived = choose('archived', local.archived, remote.archived);
    final latest = remote.updatedAt > local.updatedAt ||
            (remote.updatedAt == local.updatedAt &&
                remote.completed &&
                !local.completed)
        ? remote
        : local;
    final book =
        local.bookKey != null || remote.bookKey == null ? local : remote;
    final transcript = _mergeMessages(local, remote);
    final evidenceByMessage = <String, BookEvidence>{};
    final sentByMessage = <String, int>{};
    final usageByMessage = <String, AiMessageUsage>{};
    for (final entry in [local, remote]) {
      final ids = entry.messageVersions;
      for (final item in entry.evidence.entries) {
        if (item.key < 0 || item.key >= ids.length) continue;
        final id = ids[item.key];
        final candidate = item.value;
        final previous = evidenceByMessage[id];
        if (previous == null ||
            jsonEncode(candidate.toJson()).compareTo(
                  jsonEncode(previous.toJson()),
                ) <
                0) {
          evidenceByMessage[id] = candidate;
        }
      }
      for (final item in entry.sentAt.entries) {
        if (item.key < 0 || item.key >= ids.length) continue;
        final id = ids[item.key];
        final earlier = sentByMessage[id];
        if (earlier == null || item.value < earlier) {
          sentByMessage[id] = item.value;
        }
      }
      for (final item in entry.usage.entries) {
        if (item.key < 0 || item.key >= ids.length) continue;
        usageByMessage.putIfAbsent(ids[item.key], () => item.value);
      }
    }
    final evidence = <int, BookEvidence>{};
    final usage = <int, AiMessageUsage>{};
    for (var i = 0; i < transcript.ids.length; i++) {
      final citation = evidenceByMessage[transcript.ids[i]];
      if (citation != null) evidence[i] = citation;
      final messageUsage = usageByMessage[transcript.ids[i]];
      if (messageUsage != null) usage[i] = messageUsage;
    }
    final merged = latest.copyWith(
      customTitle: title,
      clearCustomTitle: title == null,
      generatedTitle: generated,
      customTags: choose('customTags', local.customTags, remote.customTags),
      generatedTags:
          choose('generatedTags', local.generatedTags, remote.generatedTags),
      pinned: pinned,
      archived: archived,
      fieldUpdates: updates,
      bookKey: book.bookKey,
      bookId: book.bookId,
      clearBookId: book.bookId == null,
      bookTitle: book.bookTitle,
      messages: transcript.messages,
      messageParents: transcript.parents,
      attachmentHashes: transcript.attachments,
      evidence: evidence,
      usage: usage,
      sentAt: {
        for (var i = 0; i < transcript.ids.length; i++)
          if (sentByMessage[transcript.ids[i]] case final t?) i: t,
      },
    );
    return jsonEncode(local.toJson()) == jsonEncode(merged.toJson())
        ? local
        : merged;
  }

  // The runner rewrites its final base64 reply tag as each token arrives.
  // Compare decoded text so separate snapshots of that tag can be recognized.
  static bool _extendsDraft(AIChatMessage previous, AIChatMessage next) {
    if (!next.reasoningContent.startsWith(previous.reasoningContent)) {
      return false;
    }
    if (next.content.startsWith(previous.content)) return true;
    if (!previous.content.contains('<reply ') &&
        !previous.content.contains('<tool-step ') &&
        !previous.content.contains('<think-block ')) {
      return false;
    }
    try {
      final before = parseReasoningContent(previous.content).timeline;
      final after = parseReasoningContent(next.content).timeline;
      if (before.isEmpty || before.length > after.length) return false;
      for (var i = 0; i < before.length; i++) {
        final a = before[i], b = after[i];
        if (a.type != b.type) return false;
        if (a.toolStep case final step?) {
          if (step.name != b.toolStep?.name ||
              step.input != b.toolStep?.input) {
            return false;
          }
        } else if (!(b.text ?? '').startsWith(a.text ?? '')) {
          return false;
        }
      }
      return true;
    } on FormatException {
      return false;
    } on ArgumentError {
      return false;
    }
  }

  /// Flatten sibling branches in deterministic depth-first
  /// order, remembering only where the parent differs from the previous row.
  static ({
    List<ChatMessage> messages,
    Map<int, int> parents,
    Map<int, String> attachments,
    List<String> ids
  }) _mergeMessages(AiChatHistoryEntry local, AiChatHistoryEntry remote) {
    final messages = <String, ChatMessage>{};
    final children = <String, Set<String>>{};
    final drafts = <String, int>{};
    final finished = <String>{};
    final attachmentById = <String, String>{};
    for (final entry in [local, remote]) {
      final ids = entry.messageVersions;
      for (var i = 0; i < ids.length; i++) {
        final index = entry.messageParents[i] ?? i - 1;
        final parent = index < 0 ? '' : ids[index];
        final id = ids[i];
        if (!messages.containsKey(id)) {
          messages[id] = entry.messages[i];
          if (entry.attachmentHashes[i] case final hash?) {
            attachmentById[id] = hash;
          }
        }
        (children[parent] ??= {}).add(id);
        if (entry.messages[i] is AIChatMessage) {
          if (!entry.completed && i == ids.length - 1) {
            drafts[id] = entry.updatedAt;
          } else {
            finished.add(id);
          }
        }
      }
    }
    // A draft is stored only at the end of a conversation. If we flatten two
    // checkpoints as siblings now, the older one will look final on next sync.
    drafts.removeWhere((id, _) => finished.contains(id));
    bool supersedes(String next, String previous) {
      if (next == previous || messages[next] is! AIChatMessage) return false;
      if (!drafts.containsKey(next)) return true;
      final a = messages[previous] as AIChatMessage;
      final b = messages[next] as AIChatMessage;
      if (!_extendsDraft(a, b)) return false;
      if (!_extendsDraft(b, a)) return true;
      final order = drafts[next]!.compareTo(drafts[previous]!);
      return order > 0 || (order == 0 && next.compareTo(previous) > 0);
    }

    final result = <ChatMessage>[];
    final parents = <int, int>{};
    final resultIds = <String>[];
    final stack = <(String, int)>[('', -1)];
    while (stack.isNotEmpty) {
      final (id, parent) = stack.removeLast();
      if (id.isNotEmpty) {
        if (parent != result.length - 1) parents[result.length] = parent;
        result.add(messages[id]!);
        resultIds.add(id);
      }
      final next = children[id];
      if (next == null) continue;
      for (final child in (next.toList()..sort()).reversed) {
        if (drafts.containsKey(child) &&
            !children.containsKey(child) &&
            next.any((sibling) => supersedes(sibling, child))) {
          continue;
        }
        stack.add((child, result.length - 1));
      }
    }
    return (
      messages: result,
      parents: parents,
      ids: resultIds,
      attachments: {
        for (var i = 0; i < resultIds.length; ++i)
          if (attachmentById[resultIds[i]] case final hash?) i: hash,
      }
    );
  }

  static AiChatHistoryEntry _sanitizeAiEntryForSync(AiChatHistoryEntry entry,
      {bool incoming = false}) {
    // Older snapshots can contain real inline images. A cache path, on
    // the other hand, can never identify a file on a different device.
    bool omit(ChatMessageContentImage image) => incoming
        ? image.data.trim().startsWith(AiHistoryStore.imageCacheScheme)
        : AiHistoryStore.excludesImageFromSync(image);
    bool changed = false;
    final sanitizedMessages = <ChatMessage>[];
    for (final msg in entry.messages) {
      if (msg is! HumanChatMessage) {
        sanitizedMessages.add(msg);
        continue;
      }
      final content = msg.content;
      if (content is ChatMessageContentImage) {
        if (omit(content)) {
          changed = true;
          sanitizedMessages.add(
            HumanChatMessage(
              content: ChatMessageContent.text(chatImagePlaceholder),
            ),
          );
        } else {
          sanitizedMessages.add(msg);
        }
      } else if (content is ChatMessageContentMultiModal) {
        bool partsChanged = false;
        final nextParts = <ChatMessageContent>[];
        for (final part in content.parts) {
          if (part is ChatMessageContentImage && omit(part)) {
            partsChanged = true;
            nextParts.add(
              ChatMessageContent.text(chatImagePlaceholder),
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
    return changed
        ? entry.copyWith(messages: sanitizedMessages, attachmentHashes: {
            ...entry.attachmentHashes,
            for (var i = 0; i < sanitizedMessages.length; ++i)
              if (!identical(sanitizedMessages[i], entry.messages[i]))
                i: entry.messageHash(i),
          })
        : entry;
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
    Set<String> expectedRemoteDeviceIds = const {},
    void Function()? onUploaded,
    void Function()? onApplied,
    void Function(int count)? onSourceMissing,
    required bool syncGeneral,
    required bool syncApiKeys,
    required bool syncAppearance,
    PreferenceAccess? access,
    Future<Map<String, dynamic>> Function()? readLocalPrefsBackup,
    Future<void> Function(Map<String, dynamic> entries)? applyLocalPrefsEntries,
  }) async {
    if (!syncGeneral && !syncAppearance && access?.active.isNotEmpty != true) {
      return null;
    }

    if (readLocalPrefsBackup == null) _requireAccount(metaStore);
    var source = await SettingsSource.read(client, metaStore);
    await RetiredDevices.checkSource(metaStore, source.device);
    final active = source.device != null;
    final owner = source.device == localDeviceId;
    final groups =
        sourceGroups(syncGeneral, syncAppearance).difference(source.paused);
    bool private(String k) =>
        managedPreference(k) && source.paused.contains(sourceGroup(k));
    final joiningEpoch = !active &&
        source.generation.isNotEmpty &&
        await metaStore.getKv(SettingsSource.appliedEpoch) != source.generation;
    final readBackup =
        readLocalPrefsBackup ?? () => Prefs().buildPrefsBackupMap();
    final applyEntries = applyLocalPrefsEntries ??
        (Map<String, dynamic> entries) => Prefs().applyPrefsBackupMap(entries);

    // Load previously stored per-key HLC + value map.
    final prevMeta = await _loadSettingsMeta(metaStore);
    // An appearance-only sync must not turn a later first general sync into
    // an edit of every local default (and vice versa).
    final hadAppearance = prevMeta.keys.any(appearanceSettingKeys.contains);
    final hadGeneral = prevMeta.keys.any((key) => isKeySelectedForSync(
          key,
          syncGeneral: true,
          syncApiKeys: false,
          syncAppearance: false,
        ));

    // Fetch remote devices' settings FIRST so a brand-new device joining
    // settings sync for the first time does not clobber existing cloud
    // settings with its local factory defaults.
    final remoteEntriesList = <Map<String, dynamic>>[];
    for (final devId in remoteDeviceIds) {
      if (devId == localDeviceId || (active && !(syncGeneral && syncApiKeys))) {
        continue;
      }
      final decoded = await _readOptionalFile(
        client,
        devId,
        'settings.json',
        requiredFile: expectedRemoteDeviceIds.contains(devId),
      );
      if (decoded == null) continue;
      final entries = decoded['entries'];
      if (entries is! Map<String, dynamic>) {
        throw const FormatException('Invalid settings snapshot');
      }
      // Clients predating this switch can still use their own settings.
      // Their timestamps cannot reintroduce a controlled preference, even
      // after the owner has voluntarily returned the account to two-way sync.
      if (active || (decoded['sourceGeneration'] ?? '') != source.generation) {
        entries.removeWhere((k, _) => managedPreference(k));
      }
      if (access != null)
        entries.removeWhere((k, _) => !access.legacyAllows(k));
      entries.removeWhere((k, _) => private(k));
      remoteEntriesList.add(entries);
    }

    // Prefs backups are flat. Older adapters wrap the typed entries.
    // Read after the network round trip so edits made while waiting are kept.
    if (readLocalPrefsBackup == null) _requireAccount(metaStore);
    final fullBackup = await readBackup();
    final rawEntries = fullBackup['entries'] is Map
        ? fullBackup['entries'] as Map
        : fullBackup;
    final localEntries = <String, dynamic>{};
    final hasLegacy =
        rawEntries.keys.any((key) => _legacyAiKey(key.toString()));
    final removedTranslations = readLocalPrefsBackup == null
        ? Prefs().removedTranslationServices
        : const <String>{};
    final removedProviders = readLocalPrefsBackup == null
        ? Prefs().removedAiProviders
        : const <String>{};
    // Preserve unmigrated legacy settings until the app has read them.
    final providerSync = access?.enabled(PreferenceGroup.credentials) != true &&
            syncGeneral &&
            syncApiKeys &&
            (rawEntries.containsKey('aiProviders') || !hasLegacy)
        ? await ProviderSettingsSync.merge(
            store: metaStore,
            local: rawEntries['aiProviders'],
            previous: prevMeta['aiProviders']?.value,
            snapshots: remoteEntriesList,
            removed: removedProviders,
          )
        : null;
    if (providerSync?.entry != null) {
      localEntries['aiProviders'] = providerSync!.entry;
    }
    if (syncGeneral) {
      final defaults =
          ProviderSettingsSync.defaultModels(rawEntries['aiProviders']);
      for (final model in defaults.entries) {
        if (removedProviders.contains(model.key)) continue;
        localEntries['$aiDefaultModelPrefix${model.key}'] = {
          'type': 'string',
          'value': model.value,
        };
      }
    }
    // A previously received choice (including a model not installed here)
    // overrides the default inferred from the local connection record.
    for (final e in rawEntries.entries) {
      final key = e.key.toString();
      if ((key.startsWith('translateServiceConfig_') &&
              removedTranslations
                  .contains(key.substring('translateServiceConfig_'.length))) ||
          (key.startsWith(aiDefaultModelPrefix) &&
              removedProviders
                  .contains(key.substring(aiDefaultModelPrefix.length)))) {
        continue;
      }
      if (key == 'aiProviders' ||
          (rawEntries.containsKey('aiProviders') && _legacyAiKey(key))) {
        // Migrated configs may still contain credentials since deleted in the UI.
        continue;
      }
      if (isKeySelectedForSync(
            key,
            syncGeneral: syncGeneral,
            syncApiKeys: syncApiKeys,
            syncAppearance: syncAppearance,
          ) &&
          validSetting(key, e.value)) {
        localEntries[key] = e.value;
      }
    }

    if (access != null)
      localEntries.removeWhere((k, _) => !access.legacyAllows(k));
    localEntries.removeWhere((k, _) => private(k));
    if (owner) {
      final prior = source.revision;
      source = await source.publish(client, metaStore, localEntries, groups,
          await metaStore.getOrCreateDeviceName());
      if (source.revision != prior) onUploaded?.call();
    }
    final authoritative = SettingsSource.filter(
        source.values, owner || (!active && !joiningEpoch) ? {} : groups);
    if (access != null)
      authoritative.removeWhere((k, _) => !access.legacyAllows(k));
    if (active && !owner) {
      final missing = localEntries.keys
          .where((key) =>
              managedPreference(key) &&
              !source.paused.contains(sourceGroup(key)) &&
              !authoritative.containsKey(key))
          .length;
      onSourceMissing?.call(missing);
    }
    final merged = <String, _SettingHlcEntry>{};

    for (final entry in localEntries.entries) {
      if (active && managedPreference(entry.key)) continue;
      if (joiningEpoch && managedPreference(entry.key)) continue;
      final prev = prevMeta[entry.key];
      if (prev == null) {
        final firstInGroup = appearanceSettingKeys.contains(entry.key)
            ? !hadAppearance
            : !hadGeneral;
        // A protected connection may be kept locally even with a matching
        // remote key. Joining the group must not advertise it as a new edit
        // and redirect the next device that imports its first credentials.
        // Upgraded clients can have years of general settings history but
        // have never synced a provider's default model independently.
        final bootstrap =
            (firstInGroup || entry.key.startsWith(aiDefaultModelPrefix)) &&
                remoteEntriesList.any((items) => items.containsKey(entry.key));
        merged[entry.key] = _SettingHlcEntry(
          value: entry.value,
          hlc: bootstrap
              ? HlcTimestamp(wallTimeMs: 1, counter: 0, nodeId: localDeviceId)
              : clock.tick(),
        );
      } else if (jsonEncode(prev.value) != jsonEncode(entry.value)) {
        merged[entry.key] = _SettingHlcEntry(
          value: entry.value,
          hlc: clock.tick(),
        );
      } else {
        merged[entry.key] = prev;
      }
    }

    // Merge ONLY keys belonging to the groups THIS device opted into!
    final toApplyLocally = <String, dynamic>{...authoritative};
    if (joiningEpoch) {
      // Bootstrap once at minimum priority. A post-release edit from a
      // device that already crossed this boundary always wins.
      for (final e in authoritative.entries) {
        merged[e.key] =
            _SettingHlcEntry(value: e.value, hlc: HlcTimestamp.zero);
      }
    }
    // A missing config can mean either a new device or a local deletion.
    // Only the connection stays deleted. Still apply its selection so the
    // reader cannot send text to the previously selected service instead.
    // Provider settings were reconciled by ID above. Whole-list last-write-
    // wins would discard unrelated providers on the receiving device.
    final hasLocalAi = rawEntries.containsKey('aiProviders') || hasLegacy;
    final hasModernRemote =
        remoteEntriesList.any((entries) => entries.containsKey('aiProviders'));
    for (final items in remoteEntriesList) {
      for (final e in items.entries) {
        final key = e.key;
        if (key == 'aiProviders' ||
            (_legacyAiKey(key) && (hasLocalAi || hasModernRemote))) {
          continue;
        }
        const translationPrefix = 'translateServiceConfig_';
        if (key.startsWith(translationPrefix) &&
            (rawEntries.containsKey(key) ||
                removedTranslations
                    .contains(key.substring(translationPrefix.length)))) {
          continue;
        }
        if (!isKeySelectedForSync(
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
        final incVal = valMap['entry'];
        if (!validSetting(key, incVal)) continue;
        clock.observe(incHlc);
        final cur = merged[key];
        if (cur == null || incHlc > cur.hlc) {
          merged[key] = _SettingHlcEntry(value: incVal, hlc: incHlc);
          toApplyLocally[key] = incVal;
        }
      }
    }

    toApplyLocally.removeWhere(
        (key, value) => jsonEncode(value) == jsonEncode(localEntries[key]));
    if (providerSync != null && providerSync.counts.added > 0) {
      toApplyLocally['aiProviders'] = providerSync.localEntry!;
    }
    await source.checkCurrent(client);
    if (readLocalPrefsBackup == null) _requireAccount(metaStore);
    if (toApplyLocally.isNotEmpty) {
      await applyEntries(toApplyLocally);
      onApplied?.call();
    }

    await providerSync?.save(metaStore);
    await _saveSettingsMeta(metaStore, merged);
    if (joiningEpoch) {
      await metaStore.setKv(SettingsSource.appliedEpoch, source.generation);
    }

    final sortedKeys = merged.keys.toList()..sort();
    final payload = {
      'schemaVersion': syncV2SchemaVersion,
      'deviceId': localDeviceId,
      'sourceCapable': true,
      if (source.generation.isNotEmpty) 'sourceGeneration': source.generation,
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
      onUploaded?.call();
      await metaStore.setKv(_kvSettingsLastHash, hash);
    }
    return hash;
  }

  static bool _legacyAiKey(String key) =>
      key.startsWith('aiConfig_') || key.startsWith('aiProvidersV1');

  static bool isKeySelectedForSync(
    String key, {
    required bool syncGeneral,
    required bool syncApiKeys,
    required bool syncAppearance,
  }) {
    // Routes are explicitly listed above. Unknown and retired scenes, local
    // tool and automatic-call permissions, and device volume stay local.
    if (const {
      'aiPrompt_notesDigest',
      'aiPrompt_mindmap',
      'aiPrompt_studyCards',
    }.contains(key)) {
      return false;
    }
    final isSecret = key == 'aiProviders' ||
        secretKeyPrefixes.any((prefix) => key.startsWith(prefix));
    if (isSecret) {
      return syncGeneral && syncApiKeys;
    }
    if (syncGeneral &&
        (generalSettingKeys.contains(key) ||
            key.startsWith(aiDefaultModelPrefix) ||
            key.startsWith('aiEffort_') ||
            key.startsWith('aiPrompt_'))) {
      return true;
    }
    if (syncAppearance && appearanceSettingKeys.contains(key)) {
      return true;
    }
    return false;
  }

  static bool validSetting(String key, dynamic entry) {
    if (entry is! Map) return false;
    final value = entry['value'];
    if (!switch ((entry['type'], value)) {
      ('int', int _) ||
      ('string', String _) ||
      ('double', num _) ||
      ('bool', bool _) =>
        true,
      ('stringList', List items) => items.every((item) => item is String),
      _ => false,
    }) {
      return false;
    }
    // A correctly encoded value can still be the wrong type for the
    // receiving preferences getter, even when its envelope is intact.
    if (const {
      'bookshelfListView',
      'trueDarkMode',
      'eInkMode',
      'pageCurlEnabled',
      'useBookStyles',
      'customCSSEnabled',
      'autoAdjustReadingTheme',
      'hideStatusBar',
      'openBookAnimation'
    }.contains(key)) {
      return value is bool;
    }
    if (const {'themeColor', 'pageTurningType', 'awakeTime'}.contains(key)) {
      return value is int;
    }
    if (key == 'ttsRate' || key == 'ttsPitch') {
      return entry['type'] == 'double' && value is num && value.isFinite;
    }
    if (const {
      'locale',
      'aiReadingPersona',
      'aiCustomSystemPrompt',
      'themeMode',
      'pageTurnStyle',
      'translateFrom',
      'translateTo',
      'annotationType',
      'annotationColor',
      'writingMode',
      'textAlignment',
      'bgimgFit',
      'customCSS'
    }.contains(key)) {
      return value is String;
    }
    if (const {'readStyle', 'readTheme', 'readingInfo'}.contains(key)) {
      if (value is! String) return false;
      try {
        return jsonDecode(value) is Map;
      } on FormatException {
        return false;
      }
    }
    if (key.startsWith(aiDefaultModelPrefix)) {
      return key.substring(aiDefaultModelPrefix.length).trim().isNotEmpty &&
          entry['type'] == 'string' &&
          value is String &&
          value.trim().isNotEmpty;
    }
    if (key == 'translateService' || key == 'fullTextTranslateService') {
      if (entry['type'] != 'string' || value is! String) return false;
      if (value == 'microsoft') return true; // Pre-migration API name.
      final service =
          TranslateService.values.where((s) => s.name == value).firstOrNull;
      return service != null &&
          (key == 'translateService' || !service.isWebView);
    }
    if (key == 'ttsService') {
      return entry['type'] == 'string' &&
          TtsService.values.any((s) => s.name == value);
    }
    if (key == 'selectedAiService' ||
        key == 'aiTranslateProviderId' ||
        key == 'aiVisionProviderId') {
      return entry['type'] == 'string' &&
          value is String &&
          value.trim().isNotEmpty;
    }
    if (key.startsWith('translateServiceConfig_')) {
      if (entry['type'] != 'string' || value is! String) return false;
      try {
        return jsonDecode(value) is Map;
      } on FormatException {
        return false;
      }
    }
    if (key.startsWith('aiEffort_')) {
      return entry['type'] == 'string' &&
          // Older clients still use the per-book question effort setting.
          (key == 'aiEffort_book' ||
              AiScenario.values.any((s) => key == 'aiEffort_${s.name}')) &&
          (value == '' || AiReasoningEffort.values.any((e) => e.code == value));
    }
    if (key.startsWith('aiRoute_')) {
      if (entry['type'] != 'string' || value is! String) return false;
      if (value.isEmpty) return true;
      try {
        final route = jsonDecode(value);
        return route is Map &&
            route.length == 2 &&
            route['providerId'] is String &&
            route['model'] is String &&
            (route['providerId'] as String).trim().isNotEmpty &&
            (route['model'] as String).trim().isNotEmpty;
      } on FormatException {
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

class _SettingHlcEntry {
  const _SettingHlcEntry({
    required this.value,
    required this.hlc,
  });

  final dynamic value;
  final HlcTimestamp hlc;
}
