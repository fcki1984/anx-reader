import 'dart:convert';
import 'package:anx_reader/service/ai/companion_catalog.dart' show SessionRole;

import 'package:anx_reader/service/sync/v2/preference_groups.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/translate/index.dart' show TranslateService;
import 'package:anx_reader/service/tts/tts_service.dart' show TtsService;
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';

/// Cloud history and non-secret settings. Service credentials are local.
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

  /// Never include credentials in a cloud preference document.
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
    required CloudSyncClient client,
    required SyncMetaStore metaStore,
    required String localDeviceId,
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
    final lastHash = await metaStore.getKv(_kvAiLastHash);

    for (final event
        in snapshot?.deletes.entries ?? const <MapEntry<String, int>>[]) {
      if (event.value > (tombstones[event.key] ?? 0)) {
        tombstones[event.key] = event.value;
      }
    }
    final deletedMessages =
        snapshot?.deletedMessages ?? <String, Set<String>>{};
    final ordinaryClears = snapshot?.ordinaryClears ?? <String, Set<String>>{};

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

    final beforeMerge = Map.of(merged);
    final decoded = await client.getAiHistory();
    final remoteItems = decoded['conversations'];
    final remoteTombstones = decoded['tombstones'];
    if (remoteItems is List) {
      if (remoteTombstones is Map) {
        for (final t in remoteTombstones.entries) {
          final ts = (t.value as num?)?.toInt() ?? 0;
          if (ts > (tombstones[t.key.toString()] ?? 0)) {
            tombstones[t.key.toString()] = ts;
          }
        }
      }

      final clears = decoded['ordinaryClears'];
      if (clears is Map) {
        for (final e in clears.entries) {
          (ordinaryClears[e.key.toString()] ??= <String>{})
              .addAll(List<String>.from(e.value as List));
        }
      }
      final seen = decoded['deletedMessages'];
      if (seen is Map) {
        for (final entry in seen.entries) {
          (deletedMessages[entry.key.toString()] ??= <String>{})
              .addAll(List<String>.from(entry.value as List));
        }
      }

      for (final item in remoteItems) {
        final incoming = mapBook(
            _sanitizeAiEntryForSync(AiChatHistoryEntry.fromSyncJson(item)),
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
    for (final id in tombstones.keys) {
      deletedMessages.putIfAbsent(id, () => <String>{});
      merged.remove(id);
    }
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

    // SessionRole is local metadata, not part of the chat message hash.
    // Upload only intentional changes. A passive reader must not clear the
    // role chosen on the web when it serializes an older transcript.
    final previousRoles =
        jsonDecode(await metaStore.getKv('chat_role_baseline') ?? '{}') as Map;
    final remoteRoles = <String, String>{
      if (remoteItems is List)
        for (final item in remoteItems)
          if (item['roleId'] is String) item['id']: item['roleId']
    };
    final roleBaseline = <String, String>{};
    final applyRoles = <(String, String, String)>[];
    if (snapshot != null) _requireAccount(metaStore);
    final sanitizedConversations = <Map<String, dynamic>>[];
    for (final entry in sortedMerged) {
      final hydrated = entry.messages.any((m) => chatImageParts(m).any(
              (image) => image.data
                  .trim()
                  .startsWith(AiHistoryStore.imageCacheScheme)))
          ? await AiHistoryStore.hydrateEntry(entry)
          : entry;
      if (snapshot != null) _requireAccount(metaStore);
      // The reference, not the encoding in transit, identifies this branch.
      final wire = identical(entry, hydrated)
          ? entry
          : hydrated.copyWith(
              attachmentHashes: {
                ...entry.attachmentHashes,
                for (int i = 0; i < entry.messages.length; ++i)
                  if (!identical(entry.messages[i], hydrated.messages[i]))
                    i: entry.messageHash(i),
              },
            );
      final doc = _sanitizeAiEntryForSync(wire).toJson()..remove('bookId');
      if (snapshot != null) {
        final id = entry.id;
        final local = SessionRole(id).selection ?? '';
        final remote = remoteRoles[id] ?? '';
        final last = previousRoles[id] ?? '';
        final chosen = local != last && remote == last ? local : remote;
        if (chosen.isNotEmpty || remoteRoles.containsKey(id)) {
          doc['roleId'] = chosen;
        }
        if (chosen.isNotEmpty) roleBaseline[id] = chosen;
        if (chosen != local) applyRoles.add((id, local, chosen));
      }
      sanitizedConversations.add(doc);
    }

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
    final emptyStart = sanitizedConversations.isEmpty &&
        tombstones.isEmpty &&
        ordinaryClears.isEmpty &&
        lastHash == null;
    if (!emptyStart && hash != lastHash) {
      await client
          .putAiHistory({...payload, 'baseRevision': decoded['revision']});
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
      for (final (id, before, role) in applyRoles) {
        _requireAccount(metaStore);
        final current = SessionRole(id);
        if ((current.selection ?? '') == before) {
          await current.select(role.isEmpty ? null : role, fromCloud: true);
        }
      }
      await metaStore.setKv('chat_role_baseline', jsonEncode(roleBaseline));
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
    String? selection(AiChatHistoryEntry entry) => entry.activeTip == null
        ? null
        : entry.messageVersions[entry.activeTip!];
    final selected = choose('activeTip', selection(local), selection(remote));
    final tip = selected == null ? -1 : transcript.ids.indexOf(selected);
    final validTip = tip >= 0 &&
        !transcript.parents.containsValue(tip) &&
        (tip == transcript.ids.length - 1 ||
            transcript.parents.containsKey(tip + 1));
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
    // A pre-upgrade cache may contain the same answer without its model
    // selection. Only restore the choice for that exact branch and target.
    final other = identical(latest, local) ? remote : local;
    final restoreChoice = latest.modelChoice == null &&
        other.modelChoice != null &&
        latest.serviceId == other.serviceId &&
        latest.model == other.model &&
        latest.messages.isNotEmpty &&
        latest.messageVersions.last == other.messageVersions.lastOrNull;
    final merged = latest.copyWith(
      modelChoice: restoreChoice ? other.modelChoice : latest.modelChoice,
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
      branchIds: transcript.branches,
      activeTip: validTip ? tip : null,
      clearActiveTip: !validTip,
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
    Map<int, String> branches,
    Map<int, String> attachments,
    List<String> ids
  }) _mergeMessages(AiChatHistoryEntry local, AiChatHistoryEntry remote) {
    final messages = <String, ChatMessage>{};
    final children = <String, Set<String>>{};
    final drafts = <String, int>{};
    final finished = <String>{};
    final attachmentById = <String, String>{};
    final branchById = <String, String>{};
    // The last branch is the one continued by the native composer. A newer
    // question on an older branch must beat the arbitrary message hash order.
    final activity = <String, int>{};
    for (final entry in [local, remote]) {
      final ids = entry.messageVersions;
      for (var i = ids.length - 1; i >= 0; i--) {
        final time = entry.sentAt[i] ?? 0;
        final id = ids[i];
        if (time > (activity[id] ?? 0)) activity[id] = time;
        final parent = entry.messageParents[i] ?? i - 1;
        if (parent >= 0 && (activity[id] ?? 0) > (activity[ids[parent]] ?? 0)) {
          activity[ids[parent]] = activity[id]!;
        }
      }
      for (var i = 0; i < ids.length; i++) {
        final index = entry.messageParents[i] ?? i - 1;
        final parent = index < 0 ? '' : ids[index];
        final id = ids[i];
        final previous = messages[id];
        if (entry.branchIds[i] case final branch?) branchById[id] = branch;
        if (previous == null ||
            (!hasChatMessageImages(previous) &&
                hasChatMessageImages(entry.messages[i]))) {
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
      // Another regeneration is independent, even when its text happens
      // to start with (or exactly match) an interrupted reply.
      if (branchById[next] != branchById[previous]) return false;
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
      final ordered = next.toList();
      if (ordered.length > 1) {
        ordered.sort((a, b) {
          final order = (activity[a] ?? 0).compareTo(activity[b] ?? 0);
          return order != 0 ? order : a.compareTo(b);
        });
      }
      for (final child in ordered.reversed) {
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
      branches: {
        for (var i = 0; i < resultIds.length; ++i)
          if (branchById[resultIds[i]] case final branch?) i: branch,
      },
      ids: resultIds,
      attachments: {
        for (var i = 0; i < resultIds.length; ++i)
          if (attachmentById[resultIds[i]] case final hash?) i: hash,
      }
    );
  }

  static AiChatHistoryEntry _sanitizeAiEntryForSync(AiChatHistoryEntry entry) {
    // A missing file or remote URL must never become an automatic request on
    // another device. Cloud conversations already own the embedded image.
    bool omit(ChatMessageContentImage image) {
      final data = image.data.trim();
      return data.startsWith(AiHistoryStore.imageCacheScheme) ||
          data.toLowerCase().startsWith('http:') ||
          data.toLowerCase().startsWith('https:');
    }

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

  // =========================================================================
  // 2. Opt-in Grouped App Settings Sync
  // =========================================================================

  static Future<String?> syncSettings({
    required CloudSyncClient client,
    required SyncMetaStore metaStore,
    required HlcClock clock,
    required String localDeviceId,
    void Function()? onUploaded,
    void Function()? onApplied,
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
    final readBackup =
        readLocalPrefsBackup ?? () => Prefs().buildPrefsBackupMap();
    final applyEntries = applyLocalPrefsEntries ??
        (Map<String, dynamic> entries) => Prefs().applyPrefsBackupMap(entries);

    final prevMeta = await _loadSettingsMeta(metaStore);
    final hadAppearance = prevMeta.keys.any(appearanceSettingKeys.contains);
    final hadGeneral = prevMeta.keys.any((key) => isKeySelectedForSync(
          key,
          syncGeneral: true,
          syncApiKeys: false,
          syncAppearance: false,
        ));

    final remoteEntriesList = <Map<String, dynamic>>[];
    final remoteDoc = await client.getPreferenceGroup('legacy_settings');
    final remotePayload = remoteDoc['payload'];
    if (remotePayload is Map && remotePayload['entries'] is Map) {
      final entries = (remotePayload['entries'] as Map)
          .map((k, v) => MapEntry(k.toString(), v));
      if (access != null) {
        entries.removeWhere((k, _) => !access.legacyAllows(k));
      }
      if (entries.isNotEmpty) remoteEntriesList.add(entries);
    }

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

    if (access != null) {
      localEntries.removeWhere((k, _) => !access.legacyAllows(k));
    }

    final merged = <String, _SettingHlcEntry>{};
    for (final entry in localEntries.entries) {
      final prev = prevMeta[entry.key];
      if (prev == null) {
        final firstInGroup = appearanceSettingKeys.contains(entry.key)
            ? !hadAppearance
            : !hadGeneral;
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

    final toApplyLocally = <String, dynamic>{};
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
    if (readLocalPrefsBackup == null) _requireAccount(metaStore);
    if (toApplyLocally.isNotEmpty) {
      await applyEntries(toApplyLocally);
      onApplied?.call();
    }

    await providerSync?.save(metaStore);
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
      await client.putPreferenceGroup(
        'legacy_settings',
        payload,
        clock.current.encode(),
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
      return false;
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
