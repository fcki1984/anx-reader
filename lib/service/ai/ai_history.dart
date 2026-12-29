import 'package:anx_sync_core/chat_transcript.dart'
    show activePath, chatAnswerForContext, normalizeChatTags;
export 'package:anx_sync_core/chat_transcript.dart' show normalizeChatTags;
import 'ai_failure.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/ai/search/search_settings.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/memory_background.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:image/image.dart' as img;
import 'package:langchain_core/chat_models.dart';
import 'package:path/path.dart' as p;

part 'ai_history_review.dart';

/// Usage reported by the provider for one assistant transcript message.
/// Null means the provider did not report that field.
class AiMessageUsage {
  const AiMessageUsage(
      {this.inputTokens, this.outputTokens, this.cacheReadTokens});

  final int? inputTokens;
  final int? outputTokens;
  final int? cacheReadTokens;

  String? get cacheHitPercent {
    final input = inputTokens;
    final cached = cacheReadTokens;
    if (input == null ||
        input <= 0 ||
        cached == null ||
        cached < 0 ||
        cached > input) return null;
    return (cached * 100 / input).toStringAsFixed(2);
  }

  bool get isEmpty =>
      inputTokens == null && outputTokens == null && cacheReadTokens == null;

  Map<String, int> toJson() => {
        if (inputTokens != null) 'inputTokens': inputTokens!,
        if (outputTokens != null) 'outputTokens': outputTokens!,
        if (cacheReadTokens != null) 'cacheReadTokens': cacheReadTokens!,
      };

  factory AiMessageUsage.fromJson(Map raw) => AiMessageUsage(
        inputTokens:
            raw['inputTokens'] is int ? raw['inputTokens'] as int : null,
        outputTokens:
            raw['outputTokens'] is int ? raw['outputTokens'] as int : null,
        cacheReadTokens: raw['cacheReadTokens'] is int
            ? raw['cacheReadTokens'] as int
            : null,
      );

  AiMessageUsage plus(AiMessageUsage other) => AiMessageUsage(
        inputTokens: inputTokens == null && other.inputTokens == null
            ? null
            : (inputTokens ?? 0) + (other.inputTokens ?? 0),
        outputTokens: outputTokens == null && other.outputTokens == null
            ? null
            : (outputTokens ?? 0) + (other.outputTokens ?? 0),
        cacheReadTokens:
            cacheReadTokens == null && other.cacheReadTokens == null
                ? null
                : (cacheReadTokens ?? 0) + (other.cacheReadTokens ?? 0),
      );

  /// Combine partial provider reports for one request. Some protocols report
  /// input and output usage in separate stream events.
  AiMessageUsage mergeReported(AiMessageUsage other) => AiMessageUsage(
        inputTokens: other.inputTokens ?? inputTokens,
        outputTokens: other.outputTokens ?? outputTokens,
        cacheReadTokens: other.cacheReadTokens ?? cacheReadTokens,
      );
}

typedef ChatMetadataEdit = ({
  AiChatHistoryEntry before,
  AiChatHistoryEntry after
});

/// Kept separate from the last actual model so pinning the current default
/// and following it survive a reopen. No credentials or URLs enter history.
typedef ChatModelChoice = ({bool explicit, String? endpoint});

ChatModelChoice? _readModelChoice(Map<String, dynamic> json) {
  if (json['modelChoice']
      case {'id': String id, 'model': String model, 'mode': String mode}
      when id == json['serviceId'] &&
          model == json['model'] &&
          id.isNotEmpty &&
          model.isNotEmpty) {
    if (mode == 'scene') return (explicit: false, endpoint: null);
    final endpoint = json['modelChoice']['endpoint'];
    if (mode == 'explicit' &&
        endpoint is String &&
        RegExp(r'^[a-f0-9]{64}:(openai|responses|anthropic|gemini)$')
            .hasMatch(endpoint)) {
      return (explicit: true, endpoint: endpoint);
    }
  }
  return null;
}

class AiChatHistoryEntry {
  const AiChatHistoryEntry({
    required this.id,
    required this.serviceId,
    required this.model,
    this.modelChoice,
    required this.createdAt,
    required this.updatedAt,
    required this.messages,
    required this.completed,
    this.interruption,
    this.bookId,
    this.bookTitle,
    this.customTitle,
    this.generatedTitle,
    this.generatedTags = const [],
    this.customTags,
    this.bookKey,
    this.pinned = false,
    this.archived = false,
    this.fieldUpdates = const {},
    this.messageParents = const {},
    this.branchIds = const {},
    this.activeTip,
    this.attachmentHashes = const {},
    this.evidence = const {},
    this.usage = const {},
    this.sentAt = const {},
  });

  final String id;
  final String serviceId;
  final String model;
  final ChatModelChoice? modelChoice;
  final int createdAt;
  final int updatedAt;
  final List<ChatMessage> messages;
  final bool completed;
  final AiFailure? interruption;
  final int? bookId;
  final String? bookTitle;
  final String? customTitle;
  final String? generatedTitle;
  final List<String> generatedTags;
  // An empty manual list is intentional. A late model reply must not refill it.
  final List<String>? customTags;
  List<String> get tags => customTags ?? generatedTags;
  final String? bookKey;
  final bool pinned;
  final bool archived;

  String? get displayTitle => customTitle ?? generatedTitle;

  /// Wall times in microseconds, independent of the last chat activity.
  final Map<String, int> fieldUpdates;

  /// A normal transcript is linear. Only branch points need an explicit
  /// parent index. -1 denotes a second root.
  final Map<int, int> messageParents;

  /// New alternatives have their own identity even if the answer is identical
  /// to an earlier one. Legacy linear transcripts keep their old hashes.
  final Map<int, String> branchIds;
  final int? activeTip;

  List<int> get selectedPath =>
      activePath(messages.length, messageParents, tip: activeTip);

  /// As in the web transcript, keep raw system and tool exchanges on disk.
  /// Only the visible answer belongs to the conversation and its summaries.
  static bool visible(ChatMessage message) =>
      message is HumanChatMessage ||
      message is AIChatMessage &&
          (message.toolCalls.isEmpty || message.content.trim().isNotEmpty);

  static Iterable<ChatMessage> forContext(Iterable<ChatMessage> path) sync* {
    for (final m in path.where(visible)) {
      if (m is AIChatMessage && m.toolCalls.isNotEmpty) {
        yield ChatMessage.ai(chatAnswerForContext(m.content));
      } else {
        yield m;
      }
    }
  }

  Iterable<ChatMessage> get selectedMessages => forContext(
      messageParents.isEmpty ? messages : selectedPath.map((i) => messages[i]));

  /// Use transcript indices throughout so citations, images and usage remain
  /// attached to their original messages when a sibling is hidden.
  List<int> get branchTips {
    if (messages.isEmpty) return const [];
    if (messageParents.isEmpty) return [messages.length - 1];
    final parents = {
      for (var i = 0; i < messages.length; i++) messageParents[i] ?? i - 1,
    };
    return [
      for (var i = 0; i < messages.length; i++)
        if (!parents.contains(i)) i
    ];
  }

  /// Fingerprints for attachments replaced by placeholders during sync.
  final Map<int, String> attachmentHashes;

  String messageHash(int index) =>
      attachmentHashes[index] ??
      sha256
          .convert(utf8.encode(jsonEncode(messages[index].toMap())))
          .toString();

  /// Identify a particular revision in its branch, independent of title,
  /// ordering of sibling branches and either device's wall clock.
  List<String> get messageVersions {
    final ids = <String>[];
    for (var i = 0; i < messages.length; i++) {
      final index = messageParents[i] ?? i - 1;
      final parent = index < 0 ? id : ids[index];
      final body = messageHash(i);
      final branch = branchIds[i];
      ids.add(sha256
          .convert(utf8.encode(
              branch == null ? '$parent/$body' : '$parent/$body/$branch'))
          .toString());
    }
    return ids;
  }

  /// An ordinary cleanup removes only the version the reader confirmed.
  /// Branch order, local book ids and cached image paths differ by device.
  String get cleanupVersion => sha256
      .convert(utf8.encode(jsonEncode([
        id,
        createdAt,
        updatedAt,
        completed,
        customTitle,
        generatedTitle,
        customTags,
        generatedTags,
        pinned,
        archived,
        {
          for (final key in fieldUpdates.keys.toList()..sort())
            key: fieldUpdates[key]
        },
        messageVersions..sort(),
      ])))
      .toString();

  /// Citations attached to assistant messages by their transcript index.
  final Map<int, BookEvidence> evidence;

  /// Provider usage keyed by transcript message index (assistant messages only).
  final Map<int, AiMessageUsage> usage;

  /// User message send times in epoch milliseconds. Leave legacy gaps blank.
  final Map<int, int> sentAt;

  AiMessageUsage? usageForMessage(int index) => usage[index];

  AiChatHistoryEntry copyWith({
    List<ChatMessage>? messages,
    int? updatedAt,
    bool? completed,
    AiFailure? interruption,
    String? model,
    ChatModelChoice? modelChoice,
    int? bookId,
    String? bookTitle,
    String? customTitle,
    bool clearCustomTitle = false,
    bool clearBookId = false,
    String? generatedTitle,
    List<String>? generatedTags,
    List<String>? customTags,
    bool clearCustomTags = false,
    String? bookKey,
    bool? pinned,
    bool? archived,
    Map<String, int>? fieldUpdates,
    Map<int, int>? messageParents,
    Map<int, String>? branchIds,
    int? activeTip,
    bool clearActiveTip = false,
    Map<int, String>? attachmentHashes,
    Map<int, BookEvidence>? evidence,
    Map<int, AiMessageUsage>? usage,
    Map<int, int>? sentAt,
  }) {
    return AiChatHistoryEntry(
      id: id,
      serviceId: serviceId,
      model: model ?? this.model,
      modelChoice: model == null || model == this.model
          ? modelChoice ?? this.modelChoice
          : null,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      messages: messages ?? this.messages,
      completed: completed ?? this.completed,
      interruption: (completed ?? this.completed)
          ? null
          : interruption ?? this.interruption,
      bookId: clearBookId ? null : bookId ?? this.bookId,
      bookKey: bookKey ?? this.bookKey,
      generatedTitle: generatedTitle ?? this.generatedTitle,
      generatedTags: generatedTags ?? this.generatedTags,
      customTags: clearCustomTags ? null : (customTags ?? this.customTags),
      pinned: pinned ?? this.pinned,
      archived: archived ?? this.archived,
      fieldUpdates: fieldUpdates ?? this.fieldUpdates,
      messageParents: messageParents ?? this.messageParents,
      branchIds: branchIds ?? this.branchIds,
      activeTip: clearActiveTip ? null : activeTip ?? this.activeTip,
      attachmentHashes: attachmentHashes ?? this.attachmentHashes,
      evidence: evidence ?? this.evidence,
      usage: usage ?? this.usage,
      sentAt: sentAt ?? this.sentAt,
      bookTitle: bookTitle ?? this.bookTitle,
      customTitle: clearCustomTitle ? null : (customTitle ?? this.customTitle),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'serviceId': serviceId,
      'model': model,
      if (modelChoice case final choice?)
        'modelChoice': {
          'id': serviceId,
          'model': model,
          'mode': choice.explicit ? 'explicit' : 'scene',
          if (choice.explicit && choice.endpoint != null)
            'endpoint': choice.endpoint,
        },
      'createdAt': createdAt,
      'updatedAt': updatedAt,
      'completed': completed,
      if (!completed && interruption != null)
        'interruption': interruption!.name,
      if (bookId != null) 'bookId': bookId,
      if (bookKey != null) 'bookKey': bookKey,
      if (generatedTitle != null) 'generatedTitle': generatedTitle,
      if (generatedTags.isNotEmpty) 'generatedTags': generatedTags,
      if (customTags != null) 'customTags': customTags,
      if (pinned) 'pinned': true,
      if (archived) 'archived': true,
      if (fieldUpdates.isNotEmpty)
        'fieldUpdates': {
          for (final key in fieldUpdates.keys.toList()..sort())
            key: fieldUpdates[key],
        },
      if (attachmentHashes.isNotEmpty)
        'attachmentHashes': {
          for (final pair in attachmentHashes.entries)
            pair.key.toString(): pair.value
        },
      if (messageParents.isNotEmpty)
        'messageParents': {
          for (final pair in messageParents.entries)
            pair.key.toString(): pair.value,
        },
      if (branchIds.isNotEmpty)
        'branchIds': {for (final e in branchIds.entries) '${e.key}': e.value},
      if (activeTip != null) 'activeTip': activeTip,
      if (evidence.isNotEmpty)
        'evidence': {
          for (final pair in evidence.entries)
            pair.key.toString(): pair.value.toJson(),
        },
      if (sentAt.isNotEmpty)
        'sentAt': {for (final e in sentAt.entries) e.key.toString(): e.value},
      if (usage.isNotEmpty)
        'usage': {
          for (final pair in usage.entries)
            if (!pair.value.isEmpty) pair.key.toString(): pair.value.toJson(),
        },
      if (bookTitle != null && bookTitle!.isNotEmpty) 'bookTitle': bookTitle,
      if (customTitle != null && customTitle!.isNotEmpty)
        'customTitle': customTitle,
      'messages': messages.map((m) => m.toMap()).toList(growable: false),
    };
  }

  // The legacy UI parser defaults a missing timestamp to "now". Such a
  // damaged entry must never win a merge against a healthy cloud copy.
  factory AiChatHistoryEntry.fromSyncJson(Map<String, dynamic> json) {
    if (json['updatedAt'] is! int ||
        json['messages'] is! List ||
        (json['id']?.toString() ?? '').isEmpty) {
      throw const FormatException('Invalid AI history entry');
    }
    return AiChatHistoryEntry.fromJson(json);
  }

  factory AiChatHistoryEntry.fromJson(Map<String, dynamic> json) {
    final rawMessages = json['messages'];
    final messages = <ChatMessage>[];
    if (rawMessages is List) {
      for (final item in rawMessages) {
        if (item is Map<String, dynamic>) {
          messages.add(ChatMessage.fromMap(item));
        } else if (item is Map) {
          messages.add(ChatMessage.fromMap(
            item.map((key, value) => MapEntry(key.toString(), value)),
          ));
        }
      }
    }

    final rawBookId = json['bookId'];
    final int? parsedBookId = rawBookId is int
        ? rawBookId
        : (rawBookId is num
            ? rawBookId.toInt()
            : int.tryParse(rawBookId?.toString() ?? ''));

    final rawBookTitle = json['bookTitle']?.toString().trim();
    final rawCustomTitle = json['customTitle']?.toString().trim();
    final generated = json['generatedTitle']?.toString().trim();
    List<String>? tags(String field) {
      final values = json[field];
      return values is List
          ? normalizeChatTags(values.whereType<String>())
          : null;
    }

    final key = json['bookKey']?.toString().trim();
    final parents = <int, int>{};
    final evidence = <int, BookEvidence>{};
    final attachments = <int, String>{};
    final usage = <int, AiMessageUsage>{};
    if (json['attachmentHashes'] is Map) {
      for (final item in (json['attachmentHashes'] as Map).entries) {
        final index = int.tryParse(item.key.toString());
        if (index != null &&
            index >= 0 &&
            index < messages.length &&
            messages[index] is HumanChatMessage &&
            item.value is String &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(item.value)) {
          attachments[index] = item.value;
        }
      }
    }
    if (json['messageParents'] is Map) {
      for (final pair in (json['messageParents'] as Map).entries) {
        final index = int.tryParse(pair.key.toString());
        final parent = pair.value;
        if (index != null &&
            index >= 0 &&
            index < messages.length &&
            parent is int &&
            parent >= -1 &&
            parent < index) {
          parents[index] = parent;
        }
      }
    }
    final branches = <int, String>{};
    if (json['branchIds'] is Map) {
      for (final pair in (json['branchIds'] as Map).entries) {
        final index = int.tryParse(pair.key.toString());
        if (index != null &&
            index >= 0 &&
            index < messages.length &&
            pair.value is String &&
            (pair.value as String).isNotEmpty) {
          branches[index] = pair.value as String;
        }
      }
    }
    final tip = json['activeTip'];
    final validTip = tip is int &&
        tip >= 0 &&
        tip < messages.length &&
        !parents.containsValue(tip) &&
        (tip == messages.length - 1 || parents.containsKey(tip + 1));
    if (json['evidence'] is Map) {
      for (final pair in (json['evidence'] as Map).entries) {
        final index = int.tryParse(pair.key.toString());
        if (index == null ||
            index < 0 ||
            index >= messages.length ||
            messages[index] is! AIChatMessage ||
            pair.value is! Map) {
          continue;
        }
        try {
          final raw = (pair.value as Map).map(
            (key, value) => MapEntry(key.toString(), value),
          );
          evidence[index] = BookEvidence.fromJson(raw);
        } catch (_) {
          // Ignore malformed citation metadata while retaining the transcript.
        }
      }
    }
    final sentAt = <int, int>{};
    if (json['sentAt'] is Map) {
      for (final item in (json['sentAt'] as Map).entries) {
        final index = int.tryParse(item.key.toString());
        final value = item.value;
        if (index != null &&
            index >= 0 &&
            index < messages.length &&
            messages[index] is HumanChatMessage &&
            value is int &&
            value > 0 &&
            value <= 8640000000000000) {
          sentAt[index] = value;
        }
      }
    }
    if (json['usage'] is Map) {
      for (final pair in (json['usage'] as Map).entries) {
        final index = int.tryParse(pair.key.toString());
        if (index == null ||
            index < 0 ||
            index >= messages.length ||
            messages[index] is! AIChatMessage ||
            pair.value is! Map) continue;
        final value = AiMessageUsage.fromJson(pair.value as Map);
        if (!value.isEmpty) usage[index] = value;
      }
    }

    return AiChatHistoryEntry(
      id: json['id']?.toString() ?? '',
      serviceId: json['serviceId']?.toString() ?? '',
      model: json['model']?.toString() ?? '',
      modelChoice: _readModelChoice(json),
      createdAt: json['createdAt'] is int
          ? json['createdAt'] as int
          : DateTime.now().millisecondsSinceEpoch,
      updatedAt: json['updatedAt'] is int
          ? json['updatedAt'] as int
          : DateTime.now().millisecondsSinceEpoch,
      completed: json['completed'] == true,
      interruption: json['completed'] == true
          ? null
          : AiFailure.values
              .where((e) => e.name == json['interruption'])
              .firstOrNull,
      bookId: parsedBookId,
      bookKey: key == null || key.isEmpty ? null : key,
      generatedTitle: generated == null || generated.isEmpty ? null : generated,
      generatedTags: tags('generatedTags') ?? const [],
      customTags: tags('customTags'),
      pinned: json['pinned'] == true,
      archived: json['archived'] == true,
      fieldUpdates: {
        if (json['fieldUpdates'] is Map)
          for (final pair in (json['fieldUpdates'] as Map).entries)
            if (pair.value is int) pair.key.toString(): pair.value as int,
      },
      messageParents: parents,
      branchIds: branches,
      activeTip: validTip ? tip : null,
      attachmentHashes: attachments,
      evidence: evidence,
      usage: usage,
      sentAt: sentAt,
      bookTitle:
          (rawBookTitle == null || rawBookTitle.isEmpty) ? null : rawBookTitle,
      customTitle: (rawCustomTitle == null || rawCustomTitle.isEmpty)
          ? null
          : rawCustomTitle,
      messages: messages,
    );
  }
}

typedef AiHistorySyncSnapshot = ({
  String? accountScope,
  List<AiChatHistoryEntry> entries,
  Map<String, int> deletes,
  Map<String, Set<String>> deletedMessages,
  Map<String, Set<String>> ordinaryClears,
  int revision,
});

class _ChatPermissionChanged implements Exception {}

class AiHistoryStore {
  static const String historyFileName = 'ai_history.json';
  static const String imageCacheDirName = 'ai_history_images';
  static const String imageCacheScheme = 'anx-img-cache://';
  static bool excludesImageFromSync(ChatMessageContentImage image) {
    final raw = image.data.trim();
    return raw.toLowerCase().startsWith('http:') ||
        raw.toLowerCase().startsWith('https:') ||
        (raw.startsWith(imageCacheScheme) &&
            !RegExp(r'^img_[a-f0-9]{16}\.(jpg|png)$')
                .hasMatch(raw.substring(imageCacheScheme.length)));
  }

  static const int maxHistoryImageDimension = 1280;
  static const int historyImageJpegQuality = 80;

  /// Serializes all disk mutations (`upsertEntry`, `removeEntry`, `renameEntry`,
  /// `clear`) and orphan-image pruning so concurrent chat completion and drawer
  /// deletion can never lose conversations or resurrect deleted entries.
  static Future<void> _serialTail = Future<void>.value();
  static int _revision = 0;

  // Replies can start while sync is in flight, before the first checkpoint
  // has changed the on-disk transcript. Each live job owns its own guard.
  // Only for successive writes during a live stream. Always compare the
  // actual file first. Sync, recovery and public reads still parse the file.
  static ({
    String path,
    String json,
    List<AiChatHistoryEntry> history
  })? _lastCheckpoint;
  static final _replies = <Object, String>{};
  static void Function() protectPendingReply(String id) {
    final token = Object();
    _replies[token] = id;
    return () {
      _replies.remove(token);
      if (_replies.isEmpty) _lastCheckpoint = null;
    };
  }

  static Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _serialTail;
    _serialTail = prev.catchError((_) {}).then((_) async {
      try {
        completer.complete(await action());
      } catch (e, s) {
        completer.completeError(e, s);
      }
    });
    return completer.future;
  }

  /// Compresses raw image bytes into a bounded-size JPEG suitable for disk
  /// persistence in AI chat history. Falls back to [rawBytes] if decoding fails.
  static ({Uint8List bytes, String mimeType}) compressImageForHistory(
    Uint8List rawBytes, {
    int maxDimension = maxHistoryImageDimension,
    int jpegQuality = historyImageJpegQuality,
  }) {
    try {
      final decoded = img.decodeImage(rawBytes);
      if (decoded == null) {
        return (bytes: rawBytes, mimeType: 'image/png');
      }
      final alreadyCompactJpeg = rawBytes.length >= 2 &&
          rawBytes[0] == 0xFF &&
          rawBytes[1] == 0xD8 &&
          decoded.width <= maxDimension &&
          decoded.height <= maxDimension &&
          rawBytes.length <= 250 * 1024;
      if (alreadyCompactJpeg) {
        return (bytes: rawBytes, mimeType: 'image/jpeg');
      }
      img.Image target = decoded;
      if (decoded.width > maxDimension || decoded.height > maxDimension) {
        target = decoded.width >= decoded.height
            ? img.copyResize(decoded, width: maxDimension)
            : img.copyResize(decoded, height: maxDimension);
      }
      final jpg =
          Uint8List.fromList(img.encodeJpg(target, quality: jpegQuality));
      if (jpg.isEmpty) {
        return (bytes: rawBytes, mimeType: 'image/png');
      }
      return (bytes: jpg, mimeType: 'image/jpeg');
    } catch (_) {
      return (bytes: rawBytes, mimeType: 'image/png');
    }
  }

  /// Protect a legacy history even if clearing cache is the first action
  /// after upgrading.
  static Future<void> ensureMigrated() => _serialized(() async {
        await _resolveFile();
      });

  static Future<List<AiChatHistoryEntry>> readHistory() {
    return _serialized(() => _readHistoryUnlocked(backupOnCorrupt: false));
  }

  // Only an explicit remove/clear may enqueue a deletion. Keep these events
  // separate from history until Sync v2 persists its tombstones.
  static void _checkScope(String? scope) {
    if (scope != Prefs().syncAccountScope) {
      throw StateError('Anx Cloud account changed during AI history sync');
    }
  }

  static String _deleteKey(String? scope) =>
      Prefs().syncRecordKey(pendingAiHistoryDeletesKey, scope);

  static Set<String> _deleteKeys(String? scope) => {
        _deleteKey(scope),
      };

  static Map<String, int> _pendingDeletes(String? scope) {
    final deleted = <String, int>{};
    for (final key in _deleteKeys(scope)) {
      final raw = Prefs().prefs.getString(key);
      if (raw == null) continue;
      for (final entry
          in Map<String, int>.from(jsonDecode(raw) as Map).entries) {
        if (entry.value > (deleted[entry.key] ?? 0)) {
          deleted[entry.key] = entry.value;
        }
      }
    }
    return deleted;
  }

  static Future<void> _recordDeletes(
      Iterable<AiChatHistoryEntry> items, String? scope) async {
    final deleted = _pendingDeletes(scope);
    final reviews = await _HistoryReviews.read(scope);
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final item in items) {
      if (item.id.isEmpty) continue;
      reviews.deleted[item.id] = item.messageVersions.toSet();
      final timestamp = item.updatedAt > now ? item.updatedAt : now;
      if (timestamp > (deleted[item.id] ?? 0)) deleted[item.id] = timestamp;
    }
    if (deleted.isNotEmpty) await reviews.save();
    if (deleted.isNotEmpty &&
        !await Prefs()
            .prefs
            .setString(_deleteKey(scope), jsonEncode(deleted))) {
      throw StateError('Could not persist AI history deletions');
    }
  }

  static Future<AiHistorySyncSnapshot> readForSync() {
    final scope = Prefs().syncAccountScope;
    return _serialized(() async {
      final entries =
          await _readHistoryUnlocked(backupOnCorrupt: false, forSync: true);
      final reviews = await _HistoryReviews.read(scope);
      _checkScope(scope);
      return (
        accountScope: scope,
        entries: entries,
        deletes: _pendingDeletes(scope),
        deletedMessages: reviews.deleted,
        ordinaryClears: reviews.ordinaryClears,
        revision: _revision,
      );
    });
  }

  static Future<List<AiChatHistoryEntry>> _readHistoryUnlocked({
    required bool backupOnCorrupt,
    bool forSync = false,
    bool checkpoint = false,
  }) async {
    final file = await _resolveFile();
    if (!await file.exists()) {
      return <AiChatHistoryEntry>[];
    }

    final entries = <AiChatHistoryEntry>[];
    var corrupt = false;
    try {
      final read = ChatMeasurement.start();
      final content = await file.readAsString();
      ChatMeasurement.record?.call('read',
          micros: read?.elapsedMicroseconds, bytes: file.lengthSync());
      final previous = _lastCheckpoint;
      if (checkpoint &&
          !forSync &&
          previous != null &&
          previous.path == file.path &&
          previous.json == content) {
        ChatMeasurement.record?.call('reuse');
        return previous.history;
      }
      final parse = ChatMeasurement.start();
      if (content.trim().isEmpty) return entries;
      final decoded = json.decode(content);
      if (decoded is! List) {
        throw const FormatException('AI history root is not a JSON list');
      }
      for (final item in decoded) {
        try {
          entries.add(forSync
              ? AiChatHistoryEntry.fromSyncJson(item)
              : AiChatHistoryEntry.fromJson(item));
        } catch (_) {
          // A single bad record must not hide valid, unsynced conversations.
          corrupt = true;
        }
      }
      ChatMeasurement.record?.call('parse', micros: parse?.elapsedMicroseconds);
    } on FileSystemException {
      if (forSync) rethrow;
      corrupt = true;
    } catch (_) {
      corrupt = true;
    }
    if (corrupt) {
      AnxLog.warning('AiHistoryStore: invalid history data');
      if (backupOnCorrupt) {
        // Do not overwrite the original if its backup fails.
        await file.copy(
            '${file.path}.corrupt.${DateTime.now().millisecondsSinceEpoch}');
      }
    }
    return entries;
  }

  /// Hydrates any external `anx-img-cache://` image references in [entry] back
  /// into inline base64 payloads so chat bubbles, follow-up Vision AI turns,
  /// and Regenerate work transparently.
  static Future<AiChatHistoryEntry> hydrateEntry(
    AiChatHistoryEntry entry,
  ) async {
    final imageDir = await _resolveImageDir(create: false);
    bool changed = false;
    final hydratedMessages = <ChatMessage>[];

    for (final message in entry.messages) {
      if (message is! HumanChatMessage) {
        hydratedMessages.add(message);
        continue;
      }
      final hydrated = await _hydrateHumanMessage(message, imageDir);
      if (!identical(hydrated, message)) changed = true;
      hydratedMessages.add(hydrated);
    }

    if (!changed) return entry;
    return entry.copyWith(messages: hydratedMessages);
  }

  static Future<List<AiChatHistoryEntry>> upsertEntry(
    AiChatHistoryEntry entry,
  ) {
    final scope = Prefs().syncAccountScope;
    return _serialized(() async {
      final file = await _resolveFile();
      final imageDir = await _resolveImageDir(create: true);
      final images = ChatMeasurement.start();
      final compactEntry = await _externalizeEntryImages(entry, imageDir);
      ChatMeasurement.record
          ?.call('externalize', micros: images?.elapsedMicroseconds);
      final history = List<AiChatHistoryEntry>.from(
        await _readHistoryUnlocked(backupOnCorrupt: true, checkpoint: true),
      );
      final reviews = await _HistoryReviews.read(scope);
      // A late stream callback may still target a remotely deleted session.
      if (reviews.deleted.containsKey(entry.id)) {
        reviews.isolate(compactEntry);
        await reviews.save();
        return history;
      }
      final existingIndex =
          history.indexWhere((element) => element.id == compactEntry.id);

      if (existingIndex >= 0) {
        final existing = history[existingIndex];
        // Selecting a branch queues its own disk write. A reply started
        // immediately afterwards may still hold the previous timestamp.
        final lastTip = existing.fieldUpdates['activeTip'] ?? 0;
        final nextTip = compactEntry.fieldUpdates['activeTip'];
        final moved = existing.activeTip != compactEntry.activeTip;
        history[existingIndex] = compactEntry.copyWith(
          bookId: compactEntry.bookId ?? existing.bookId,
          bookTitle: compactEntry.bookTitle ?? existing.bookTitle,
          bookKey: existing.bookKey ?? compactEntry.bookKey,
          customTitle: existing.customTitle,
          clearCustomTitle: existing.customTitle == null,
          generatedTitle: existing.generatedTitle,
          generatedTags: existing.generatedTags,
          customTags: existing.customTags,
          clearCustomTags: existing.customTags == null,
          pinned: existing.pinned,
          archived: existing.archived,
          fieldUpdates: {
            ...existing.fieldUpdates,
            if (nextTip != null)
              'activeTip':
                  nextTip > lastTip ? nextTip : lastTip + (moved ? 1 : 0),
          },
          attachmentHashes: {
            for (final pair in existing.attachmentHashes.entries)
              if (pair.key < compactEntry.messages.length &&
                  existing.messages[pair.key] ==
                      compactEntry.messages[pair.key])
                pair.key: pair.value,
            ...compactEntry.attachmentHashes,
          },
          messageParents: {
            for (final pair in existing.messageParents.entries)
              if (pair.key < compactEntry.messages.length) pair.key: pair.value,
            ...compactEntry.messageParents,
          },
          evidence: {
            for (final pair in existing.evidence.entries)
              if (pair.key < compactEntry.messages.length &&
                  pair.key < existing.messages.length &&
                  existing.messages[pair.key] ==
                      compactEntry.messages[pair.key] &&
                  pair.key > 0 &&
                  existing.messages[pair.key - 1] ==
                      compactEntry.messages[pair.key - 1])
                pair.key: pair.value,
            ...compactEntry.evidence,
          },
        );
      } else {
        history.add(compactEntry);
      }

      history.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      await _writeHistoryAtomically(file, history);
      // Intermediate checkpoints only append tokens. Keep the final scan on
      // completion, failure and cancellation, and on every destructive edit.
      if (entry.completed ||
          entry.interruption != null ||
          !_replies.containsValue(entry.id)) {
        final prune = ChatMeasurement.start();
        await _pruneOrphanImages(history, imageDir);
        ChatMeasurement.record
            ?.call('prune', micros: prune?.elapsedMicroseconds);
      }
      SyncDirtyTracker.instance.markAiHistoryDirty(titles: {
        entry.id: history.firstWhere((e) => e.id == entry.id).displayTitle
      });
      return history;
    });
  }

  static Future<List<AiChatHistoryEntry>> removeEntry(String id) {
    final scope = Prefs().syncAccountScope;
    return _serialized(() async {
      final history = await _readHistoryUnlocked(backupOnCorrupt: true);
      return _deleteUnlocked(history, {id}, scope);
    });
  }

  /// Refuse the entire selection if any of the versions shown in the
  /// confirmation dialog changed. A chat created later is never a target.
  static Future<List<AiChatHistoryEntry>?> deleteConfirmed(
    List<AiChatHistoryEntry> targets, {
    required String? accountScope,
    required bool ordinary,
    required bool Function(String id) isReplying,
  }) {
    return _serialized(() async {
      final history =
          await _readHistoryUnlocked(backupOnCorrupt: true, forSync: true);
      final current = {for (final item in history) item.id: item};
      final ids = <String>{};
      if (targets.isEmpty ||
          (!ordinary && targets.length != 1) ||
          current.length != history.length ||
          accountScope != Prefs().syncAccountScope) {
        return null;
      }
      for (final item in targets) {
        final saved = current[item.id];
        if (saved == null ||
            item.id.isEmpty ||
            !ids.add(item.id) ||
            (ordinary &&
                (saved.pinned || saved.archived || isReplying(item.id))) ||
            jsonEncode(item.toJson()) != jsonEncode(saved.toJson())) {
          return null;
        }
      }
      return _deleteUnlocked(history, ids, accountScope, ordinary: ordinary);
    });
  }

  static Future<List<AiChatHistoryEntry>> _deleteUnlocked(
      List<AiChatHistoryEntry> history, Set<String> ids, String? scope,
      {bool ordinary = false}) async {
    final removed = history.where((item) => ids.contains(item.id)).toList();
    if (removed.isEmpty) return history;
    final retained = history.where((item) => !ids.contains(item.id)).toList();
    _checkScope(scope);
    if (ordinary) {
      final reviews = await _HistoryReviews.read(scope);
      for (final item in removed) {
        (reviews.ordinaryClears[item.id] ??= {}).add(item.cleanupVersion);
      }
      _checkScope(scope);
      await reviews.save();
    } else {
      await _recordDeletes(removed, scope);
    }
    await _writeHistoryAtomically(await _resolveFile(), retained);
    for (final item in removed) {
      SearchAgent.delegates.forget(item.id);
      MemoryBackground.cancelSession(item.id);
    }
    await _pruneOrphanImages(retained, await _resolveImageDir(create: false));
    SyncDirtyTracker.instance.markAiHistoryDirty(
        titles: {for (final item in removed) item.id: item.displayTitle},
        removed: true);
    return retained;
  }

  static Future<List<AiChatHistoryEntry>> renameEntry(
    String id,
    String? customTitle,
  ) async {
    final trimmed = customTitle?.trim();
    return await _editField(
            id,
            'customTitle',
            (entry) => entry.copyWith(
                  customTitle: trimmed,
                  clearCustomTitle: trimmed == null || trimmed.isEmpty,
                )) ??
        await readHistory();
  }

  static Future<List<AiChatHistoryEntry>?> setPinned(String id, bool value) =>
      _editField(id, 'pinned', (entry) => entry.copyWith(pinned: value));

  static Future<List<AiChatHistoryEntry>?> setActiveTip(
          String id, String version) =>
      _editField(id, 'activeTip', (entry) {
        final tip = entry.messageVersions.indexOf(version);
        if (!entry.branchTips.contains(tip)) return null;
        return entry.copyWith(activeTip: tip);
      });

  static Future<List<AiChatHistoryEntry>?> setArchived(String id, bool value) =>
      _editField(id, 'archived', (entry) => entry.copyWith(archived: value));

  static Future<List<AiChatHistoryEntry>?> setTags(
          String id, List<String> tags) =>
      _editField(id, 'customTags',
          (entry) => entry.copyWith(customTags: normalizeChatTags(tags)));

  static Future<List<AiChatHistoryEntry>?> setGeneratedTitle(
          String id, String title,
          {required String? expectedTitle,
          List<String> tags = const [],
          List<String> expectedTags = const []}) =>
      _editField(id, null, (entry) {
        final updateTitle = entry.customTitle == null &&
            entry.generatedTitle == expectedTitle &&
            title.trim().isNotEmpty;
        final updateTags = entry.customTags == null &&
            listEquals(entry.generatedTags, expectedTags) &&
            tags.isNotEmpty;
        if (!updateTitle && !updateTags) return null;
        return entry.copyWith(
          generatedTitle: updateTitle ? title.trim() : null,
          generatedTags: updateTags ? normalizeChatTags(tags) : null,
        );
      });

  /// Check the exact metadata previewed by the reader under the same lock
  /// as sync and chat updates. Always retain the live transcript and images.
  static Future<List<AiChatHistoryEntry>?> editMetadataBatch(
      List<ChatMetadataEdit> edits, bool Function() authorized) {
    return _serialized(() async {
      final file = await _resolveFile();
      final history = await _readHistoryUnlocked(backupOnCorrupt: true);
      if (edits.isEmpty || !authorized()) return null;
      final pending = {for (final edit in edits) edit.before.id: edit};
      if (pending.length != edits.length) return null;
      final now = DateTime.now().microsecondsSinceEpoch;
      for (final (i, current) in history.indexed) {
        final edit = pending.remove(current.id);
        if (edit == null) continue;
        final before = edit.before, after = edit.after;
        if (after.id != current.id ||
            current.createdAt != before.createdAt ||
            current.bookKey != before.bookKey ||
            current.bookId != before.bookId ||
            current.bookTitle != before.bookTitle ||
            current.pinned != before.pinned ||
            current.updatedAt != before.updatedAt ||
            !mapEquals(current.fieldUpdates, before.fieldUpdates) ||
            current.customTitle != before.customTitle ||
            current.generatedTitle != before.generatedTitle ||
            !listEquals(current.generatedTags, before.generatedTags) ||
            !listEquals(current.customTags, before.customTags) ||
            current.archived != before.archived) {
          return null;
        }
        final stamps = {...current.fieldUpdates};
        for (final key in [
          if (current.customTitle != after.customTitle) 'customTitle',
          if (!listEquals(current.customTags, after.customTags)) 'customTags',
          if (current.archived != after.archived) 'archived',
        ]) {
          final last = stamps[key] ?? 0;
          stamps[key] = now > last ? now : last + 1;
        }
        history[i] = current.copyWith(
          customTitle: after.customTitle,
          clearCustomTitle: after.customTitle == null,
          customTags: after.customTags,
          clearCustomTags: after.customTags == null,
          archived: after.archived,
          fieldUpdates: stamps,
        );
      }
      if (pending.isNotEmpty) return null;
      try {
        await _writeHistoryAtomically(file, history, beforeCommit: () {
          if (!authorized()) throw _ChatPermissionChanged();
        });
      } on _ChatPermissionChanged {
        return null;
      }
      SyncDirtyTracker.instance.markAiHistoryDirty(titles: {
        for (final edit in edits) edit.after.id: edit.after.displayTitle
      });
      return history;
    });
  }

  static Future<List<AiChatHistoryEntry>?> _editField(
    String id,
    String? field,
    AiChatHistoryEntry? Function(AiChatHistoryEntry entry) edit,
  ) {
    return _serialized(() async {
      final file = await _resolveFile();
      final history = await _readHistoryUnlocked(backupOnCorrupt: true);
      final idx = history.indexWhere((e) => e.id == id);
      if (idx < 0) return null;
      final changed = edit(history[idx]);
      if (changed == null) return null;
      final updates = {...changed.fieldUpdates};
      final now = DateTime.now().microsecondsSinceEpoch;
      for (final key in [
        if (field != null) field,
        if (history[idx].generatedTitle != changed.generatedTitle)
          'generatedTitle',
        if (!listEquals(history[idx].generatedTags, changed.generatedTags))
          'generatedTags',
      ]) {
        final before = updates[key] ?? 0;
        updates[key] = now > before ? now : before + 1;
      }
      history[idx] = changed.copyWith(fieldUpdates: updates);
      await _writeHistoryAtomically(file, history);
      SyncDirtyTracker.instance
          .markAiHistoryDirty(titles: {id: changed.displayTitle});
      return history;
    });
  }

  static Future<void> replaceAllHistory(List<AiChatHistoryEntry> entries) {
    return _serialized(() => _replaceHistoryUnlocked(
        List<AiChatHistoryEntry>.from(entries)
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt))));
  }

  static Future<void> _replaceHistoryUnlocked(List<AiChatHistoryEntry> entries,
      {void Function()? beforeCommit}) async {
    final file = await _resolveFile();
    final imageDir = await _resolveImageDir(create: false);
    final previous =
        await _readHistoryUnlocked(backupOnCorrupt: true, forSync: true);
    final retained = entries.map((entry) => entry.id).toSet();
    await _writeHistoryAtomically(file, entries, beforeCommit: beforeCommit);
    for (final entry in previous) {
      if (!retained.contains(entry.id)) SearchAgent.delegates.forget(entry.id);
    }
    await _pruneOrphanImages(entries, imageDir);
  }

  static Future<List<AiChatHistoryEntry>> readPendingReviews() {
    final scope = Prefs().syncAccountScope;
    return _serialized(() async {
      final reviews = await _HistoryReviews.read(scope);
      return scope == Prefs().syncAccountScope
          ? reviews.pending.values.toList()
          : <AiChatHistoryEntry>[];
    });
  }

  static Future<AiChatHistoryEntry?> resolvePendingReview(String id,
      {required bool keep}) {
    final scope = Prefs().syncAccountScope;
    return _serialized(() async {
      final reviews = await _HistoryReviews.read(scope);
      final item =
          reviews.pending.entries.where((e) => e.value.id == id).firstOrNull;
      if (item == null) throw StateError('AI history review changed');
      final history = await _readHistoryUnlocked(backupOnCorrupt: true);
      _checkScope(scope);
      if (keep && !history.any((e) => e.id == id)) {
        history.insert(0, item.value);
        await _writeHistoryAtomically(await _resolveFile(), history,
            beforeCommit: () => _checkScope(scope));
        SyncDirtyTracker.instance
            .markAiHistoryDirty(titles: {id: item.value.displayTitle});
      }
      reviews.pending.remove(item.key);
      reviews.resolved.add(id);
      await reviews.save();
      await _pruneOrphanImages(history, await _resolveImageDir(create: false));
      return keep ? item.value : null;
    });
  }

  static Future<void> completeSync({
    required AiHistorySyncSnapshot snapshot,
    required List<AiChatHistoryEntry>? entries,
    required Map<String, Set<String>> deletedMessages,
    Map<String, Set<String>> ordinaryClears = const {},
  }) {
    return _serialized(() async {
      // Neither a late response nor an edit during network I/O may
      // replace the new history or acknowledge another account's deletes.
      final scope = snapshot.accountScope;
      _checkScope(scope);
      if (_revision != snapshot.revision ||
          !mapEquals(snapshot.deletes, _pendingDeletes(scope))) {
        throw StateError('AI history changed during sync');
      }
      if (deletedMessages.isNotEmpty || ordinaryClears.isNotEmpty) {
        for (final session in deletedMessages.keys) {
          SearchAgent.delegates.forget(session);
          MemoryBackground.cancelSession(session);
        }
        final reviews = await _HistoryReviews.read(scope);
        final changed = deletedMessages.entries
                .any((e) => reviews.deleted[e.key]?.length != e.value.length) ||
            ordinaryClears.entries.any(
                (e) => reviews.ordinaryClears[e.key]?.length != e.value.length);
        reviews.ordinaryClears.addAll(ordinaryClears);
        reviews.deleted.addAll(deletedMessages);
        final hasDeleted =
            snapshot.entries.any((e) => deletedMessages.containsKey(e.id));
        for (final entry in snapshot.entries) {
          if (deletedMessages.containsKey(entry.id)) reviews.isolate(entry);
        }
        // Persist recoverable messages before replacing history or pruning images.
        if (changed || hasDeleted) await reviews.save();
      }
      if (entries != null && !listEquals(entries, snapshot.entries)) {
        // Preserve an active reply only on this device. A cancelled request
        // without a new checkpoint must not send the old copy back to peers.
        final cleared = {
          for (final entry in snapshot.entries)
            if (ordinaryClears.containsKey(entry.id) &&
                !deletedMessages.containsKey(entry.id))
              entry.id,
        }..removeAll(entries.map((e) => e.id));
        final active = snapshot.entries
            .where(
                (e) => cleared.contains(e.id) && _replies.containsValue(e.id))
            .toList();
        cleared.removeAll(active.map((e) => e.id));
        final local = active.isEmpty
            ? entries
            : ([...entries, ...active]
              ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)));
        if (!listEquals(local, snapshot.entries)) {
          await _replaceHistoryUnlocked(local, beforeCommit: () {
            _checkScope(scope);
            if (_replies.values.any(cleared.contains)) {
              throw StateError('AI reply started during history sync');
            }
          });
        }
      }
      _checkScope(scope);
      final prefs = Prefs().prefs;
      if (snapshot.deletes.isNotEmpty) {
        if (!mapEquals(snapshot.deletes, _pendingDeletes(scope))) {
          throw StateError('AI history deletions changed during sync');
        }
        for (final key in _deleteKeys(scope)) {
          if (prefs.containsKey(key) && !await prefs.remove(key)) {
            throw StateError('Could not acknowledge AI history deletions');
          }
        }
      }
    });
  }

  static Future<void> clear() {
    final scope = Prefs().syncAccountScope;
    SearchAgent.delegates.dispose();
    MemoryBackground.cancelAll();
    return _serialized(() async {
      final file = await _resolveFile();
      if (await file.exists()) {
        await _recordDeletes(
            await _readHistoryUnlocked(backupOnCorrupt: true), scope);
        // An empty persistent list also prevents re-importing the old cache.
        await _writeHistoryAtomically(file, const []);
      }
      final imageDir = await _resolveImageDir(create: false);
      await _pruneOrphanImages(const [], imageDir);
      SyncDirtyTracker.instance.markAiHistoryDirty(cleared: true);
    });
  }

  static Future<void> _writeHistoryAtomically(
      File targetFile, List<AiChatHistoryEntry> entries,
      {void Function()? beforeCommit}) async {
    final map = ChatMeasurement.start();
    final data = entries.map((e) => e.toJson()).toList(growable: false);
    ChatMeasurement.record?.call('map', micros: map?.elapsedMicroseconds);
    final encoded = await _writeJsonAtomically(targetFile, data,
        beforeCommit: beforeCommit);
    _lastCheckpoint = _replies.isEmpty || beforeCommit != null
        ? null
        : (
            path: targetFile.path,
            json: encoded,
            history: List.unmodifiable(entries)
          );
    // A local summary must not outlive a removed or synced-away chat.
    final retained = {
      for (final entry in entries) '$localChatSummaryPrefix${entry.id}'
    };
    for (final key in Prefs().prefs.getKeys().where(
        (k) => k.startsWith(localChatSummaryPrefix) && !retained.contains(k))) {
      await Prefs().prefs.remove(key);
    }
  }

  static Future<String> _writeJsonAtomically(File targetFile, Object data,
      {void Function()? beforeCommit}) async {
    await targetFile.parent.create(recursive: true);
    final tmpFile =
        File('${targetFile.path}.tmp.${DateTime.now().microsecondsSinceEpoch}');
    try {
      final encode = ChatMeasurement.start();
      final json = jsonEncode(data);
      ChatMeasurement.record
          ?.call('encode', micros: encode?.elapsedMicroseconds);
      final write = ChatMeasurement.start();
      await tmpFile.writeAsString(json, flush: true);
      beforeCommit?.call();
      await tmpFile.rename(targetFile.path);
      ChatMeasurement.record?.call('write',
          micros: write?.elapsedMicroseconds, bytes: targetFile.lengthSync());
      _revision++;
      return json;
    } catch (_) {
      try {
        if (await tmpFile.exists()) {
          await tmpFile.delete();
        }
      } catch (_) {}
      rethrow;
    }
  }

  static Future<File> _resolveFile() async {
    final path = await getAnxDocumentsPath();
    final target = File(p.join(path, historyFileName));
    if (await target.exists()) return target;
    final cache = await getAnxCacheDir();
    final legacy = File(p.join(cache.path, historyFileName));
    if (!await legacy.exists()) return target;

    // Copy before switching, leaving legacy bytes untouched. Checking the
    // entire payload preserves IDs, titles, message counts and unknown fields,
    // including partially corrupt records that may still be recoverable.
    final images = Directory(p.join(cache.path, imageCacheDirName));
    if (await images.exists()) {
      final destination = await _resolveImageDir(create: true);
      await for (final image in images.list(followLinks: false)) {
        if (image is File) {
          await image.copy(p.join(destination.path, p.basename(image.path)));
        }
      }
    }
    await target.parent.create(recursive: true);
    final staging = File('${target.path}.import');
    try {
      final bytes = await legacy.readAsBytes();
      await staging.writeAsBytes(bytes, flush: true);
      if (!listEquals(bytes, await staging.readAsBytes())) {
        throw StateError('AI history import verification failed');
      }
      await staging.rename(target.path);
    } finally {
      if (await staging.exists()) await staging.delete();
    }
    return target;
  }

  static Future<Directory> _resolveImageDir({required bool create}) async {
    final dir =
        Directory(p.join(await getAnxDocumentsPath(), imageCacheDirName));
    if (create && !await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<AiChatHistoryEntry> _externalizeEntryImages(
    AiChatHistoryEntry entry,
    Directory imageDir,
  ) async {
    bool changed = false;
    final outMessages = <ChatMessage>[];
    for (final message in entry.messages) {
      if (message is! HumanChatMessage) {
        outMessages.add(message);
        continue;
      }
      final rewritten = await _externalizeHumanMessage(message, imageDir);
      if (!identical(rewritten, message)) changed = true;
      outMessages.add(rewritten);
    }
    return changed ? entry.copyWith(messages: outMessages) : entry;
  }

  static Future<HumanChatMessage> _externalizeHumanMessage(
    HumanChatMessage message,
    Directory imageDir,
  ) async {
    final content = message.content;
    if (content is ChatMessageContentImage) {
      final mapped = await _externalizeImagePart(content, imageDir);
      if (identical(mapped, content)) return message;
      return HumanChatMessage(content: mapped);
    }
    if (content is ChatMessageContentMultiModal) {
      bool changed = false;
      final newParts = <ChatMessageContent>[];
      for (final part in content.parts) {
        if (part is ChatMessageContentImage) {
          final mapped = await _externalizeImagePart(part, imageDir);
          if (!identical(mapped, part)) changed = true;
          newParts.add(mapped);
        } else {
          newParts.add(part);
        }
      }
      if (!changed) return message;
      return HumanChatMessage(
        content: ChatMessageContentMultiModal(parts: newParts),
      );
    }
    return message;
  }

  // The key is the immutable in-memory image, not its potentially huge
  // base64 value. Dropping the message also releases this reference.
  static final _storedImages = Expando<ChatMessageContentImage>();
  static Future<ChatMessageContentImage> _externalizeImagePart(
    ChatMessageContentImage imagePart,
    Directory imageDir,
  ) async {
    final raw = imagePart.data.trim();
    if (raw.isEmpty ||
        raw.startsWith('http') ||
        raw.startsWith(imageCacheScheme)) {
      return imagePart;
    }
    try {
      final cached = _storedImages[imagePart];
      if (cached != null) {
        final name = p.basename(cached.data.substring(imageCacheScheme.length));
        final file = File(p.join(imageDir.path, name));
        if (await file.exists()) {
          final digest = sha256
              .convert(await file.readAsBytes())
              .toString()
              .substring(0, 16);
          if (name.startsWith('img_$digest.')) {
            ChatMeasurement.record?.call('diskHit');
            return cached;
          }
        }
      }
      final normalized = raw.contains(',') && raw.startsWith('data:')
          ? raw.split(',').last
          : raw;
      final decode = ChatMeasurement.start();
      final decodedBytes = base64Decode(normalized);
      ChatMeasurement.record?.call('storeBase64',
          micros: decode?.elapsedMicroseconds, bytes: decodedBytes.length);
      final compress = ChatMeasurement.start();
      final compressed = compressImageForHistory(decodedBytes);
      ChatMeasurement.record
          ?.call('compress', micros: compress?.elapsedMicroseconds);
      final ext = compressed.mimeType == 'image/jpeg' ? 'jpg' : 'png';
      final digest =
          sha256.convert(compressed.bytes).toString().substring(0, 16);
      final fileName = 'img_$digest.$ext';
      final targetFile = File(p.join(imageDir.path, fileName));
      if (!await targetFile.exists() ||
          !sha256
              .convert(await targetFile.readAsBytes())
              .toString()
              .startsWith(digest)) {
        await targetFile.writeAsBytes(compressed.bytes, flush: true);
        ChatMeasurement.record
            ?.call('imageWrite', bytes: compressed.bytes.length);
      } else {
        ChatMeasurement.record?.call('diskHit');
      }
      final stored = ChatMessageContentImage(
        data: '$imageCacheScheme$fileName',
        mimeType: compressed.mimeType,
        detail: imagePart.detail,
      );
      _storedImages[imagePart] = stored;
      return stored;
    } catch (_) {
      return imagePart;
    }
  }

  static Future<HumanChatMessage> _hydrateHumanMessage(
    HumanChatMessage message,
    Directory imageDir,
  ) async {
    final content = message.content;
    if (content is ChatMessageContentImage) {
      final hydrated = await _hydrateImagePart(content, imageDir);
      // A missing file must stay identifiable, including after another
      // checkpoint. The composer cannot resend a cache reference as bytes.
      if (hydrated == null || identical(hydrated, content)) return message;
      return HumanChatMessage(content: hydrated);
    }
    if (content is ChatMessageContentMultiModal) {
      bool changed = false;
      final newParts = <ChatMessageContent>[];
      for (final part in content.parts) {
        if (part is ChatMessageContentImage) {
          final hydrated = await _hydrateImagePart(part, imageDir) ?? part;
          if (!identical(hydrated, part)) changed = true;
          newParts.add(hydrated);
        } else {
          newParts.add(part);
        }
      }
      if (!changed) return message;
      return HumanChatMessage(
        content: ChatMessageContentMultiModal(parts: newParts),
      );
    }
    return message;
  }

  static Future<ChatMessageContentImage?> _hydrateImagePart(
    ChatMessageContentImage imagePart,
    Directory imageDir,
  ) async {
    final raw = imagePart.data.trim();
    if (!raw.startsWith(imageCacheScheme)) {
      return imagePart;
    }
    final fileName = raw.substring(imageCacheScheme.length);
    // Never hydrate arbitrary paths supplied by another library or device.
    if (!RegExp(r'^img_[a-f0-9]{16}\.(jpg|png)$').hasMatch(fileName)) {
      return null;
    }
    final file = File(p.join(imageDir.path, fileName));
    if (!await file.exists()) return null;
    try {
      final read = ChatMeasurement.start();
      final bytes = await file.readAsBytes();
      ChatMeasurement.record?.call('imageRead',
          micros: read?.elapsedMicroseconds, bytes: bytes.length);
      if (bytes.isEmpty) return null;
      final digest = RegExp(r'^img_([a-f0-9]{16})\.(jpg|png)$')
          .firstMatch(fileName)
          ?.group(1);
      if (digest != null &&
          !sha256.convert(bytes).toString().startsWith(digest)) {
        return null;
      }
      final fallbackMime =
          fileName.endsWith('.jpg') ? 'image/jpeg' : 'image/png';
      final loaded = ChatMessageContentImage(
        data: base64Encode(bytes),
        mimeType: imagePart.mimeType ?? fallbackMime,
        detail: imagePart.detail,
      );
      if (digest != null) _storedImages[loaded] = imagePart;
      return loaded;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _pruneOrphanImages(
    List<AiChatHistoryEntry> retainedEntries,
    Directory imageDir,
  ) async {
    if (!await imageDir.exists()) return;
    final referenced = <String>{};
    if (await imageDir.list().isEmpty) return;
    final List<AiChatHistoryEntry> pending;
    try {
      pending = await _HistoryReviews.allPending(imageDir.parent);
    } catch (_) {
      // Keep every image if any recovery file cannot be inspected.
      return;
    }
    for (final entry in retainedEntries.followedBy(pending)) {
      for (final message in entry.messages) {
        if (message is! HumanChatMessage) continue;
        void collect(ChatMessageContent part) {
          if (part is ChatMessageContentImage) {
            final raw = part.data.trim();
            if (raw.startsWith(imageCacheScheme)) {
              referenced
                  .add(p.basename(raw.substring(imageCacheScheme.length)));
            }
          } else if (part is ChatMessageContentMultiModal) {
            for (final child in part.parts) {
              collect(child);
            }
          }
        }

        collect(message.content);
      }
    }

    try {
      await for (final entity in imageDir.list()) {
        if (entity is File && !referenced.contains(p.basename(entity.path))) {
          await entity.delete();
        }
      }
    } catch (_) {}
  }
}
