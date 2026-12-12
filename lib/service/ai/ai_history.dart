import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:image/image.dart' as img;
import 'package:langchain_core/chat_models.dart';
import 'package:path/path.dart' as p;

class AiChatHistoryEntry {
  const AiChatHistoryEntry({
    required this.id,
    required this.serviceId,
    required this.model,
    required this.createdAt,
    required this.updatedAt,
    required this.messages,
    required this.completed,
    this.bookId,
    this.bookTitle,
    this.customTitle,
  });

  final String id;
  final String serviceId;
  final String model;
  final int createdAt;
  final int updatedAt;
  final List<ChatMessage> messages;
  final bool completed;
  final int? bookId;
  final String? bookTitle;
  final String? customTitle;

  AiChatHistoryEntry copyWith({
    List<ChatMessage>? messages,
    int? updatedAt,
    bool? completed,
    String? model,
    int? bookId,
    String? bookTitle,
    String? customTitle,
    bool clearCustomTitle = false,
  }) {
    return AiChatHistoryEntry(
      id: id,
      serviceId: serviceId,
      model: model ?? this.model,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      messages: messages ?? this.messages,
      completed: completed ?? this.completed,
      bookId: bookId ?? this.bookId,
      bookTitle: bookTitle ?? this.bookTitle,
      customTitle: clearCustomTitle ? null : (customTitle ?? this.customTitle),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'serviceId': serviceId,
      'model': model,
      'createdAt': createdAt,
      'updatedAt': updatedAt,
      'completed': completed,
      if (bookId != null) 'bookId': bookId,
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

    return AiChatHistoryEntry(
      id: json['id']?.toString() ?? '',
      serviceId: json['serviceId']?.toString() ?? '',
      model: json['model']?.toString() ?? '',
      createdAt: json['createdAt'] is int
          ? json['createdAt'] as int
          : DateTime.now().millisecondsSinceEpoch,
      updatedAt: json['updatedAt'] is int
          ? json['updatedAt'] as int
          : DateTime.now().millisecondsSinceEpoch,
      completed: json['completed'] == true,
      bookId: parsedBookId,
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
  List<AiChatHistoryEntry> entries,
  Map<String, int> deletes,
  int revision,
});

class AiHistoryStore {
  static const String historyFileName = 'ai_history.json';
  static const String imageCacheDirName = 'ai_history_images';
  static const String imageCacheScheme = 'anx-img-cache://';
  static const int maxHistoryImageDimension = 1280;
  static const int historyImageJpegQuality = 80;

  /// Serializes all disk mutations (`upsertEntry`, `removeEntry`, `renameEntry`,
  /// `clear`) and orphan-image pruning so concurrent chat completion and drawer
  /// deletion can never lose conversations or resurrect deleted entries.
  static Future<void> _serialTail = Future<void>.value();
  static int _revision = 0;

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

  static Future<List<AiChatHistoryEntry>> readHistory() {
    return _serialized(() => _readHistoryUnlocked(backupOnCorrupt: false));
  }

  // Only an explicit remove/clear may enqueue a deletion. Keep these events
  // outside the evictable history cache until Sync v2 persists its tombstones.
  static Map<String, int> _pendingDeletes() {
    final raw = Prefs().prefs.getString(pendingAiHistoryDeletesKey);
    if (raw == null) return {};
    return Map<String, int>.from(jsonDecode(raw) as Map);
  }

  static Future<void> _recordDeletes(Iterable<AiChatHistoryEntry> items) async {
    final deleted = _pendingDeletes();
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final item in items) {
      if (item.id.isEmpty) continue;
      final timestamp = item.updatedAt > now ? item.updatedAt : now;
      if (timestamp > (deleted[item.id] ?? 0)) deleted[item.id] = timestamp;
    }
    if (deleted.isNotEmpty &&
        !await Prefs()
            .prefs
            .setString(pendingAiHistoryDeletesKey, jsonEncode(deleted))) {
      throw StateError('Could not persist AI history deletions');
    }
  }

  static Future<AiHistorySyncSnapshot> readForSync() {
    return _serialized(() async => (
          entries:
              await _readHistoryUnlocked(backupOnCorrupt: false, forSync: true),
          deletes: _pendingDeletes(),
          revision: _revision,
        ));
  }

  static Future<List<AiChatHistoryEntry>> _readHistoryUnlocked({
    required bool backupOnCorrupt,
    bool forSync = false,
  }) async {
    final file = await _resolveFile();
    if (!await file.exists()) {
      return <AiChatHistoryEntry>[];
    }

    final entries = <AiChatHistoryEntry>[];
    var corrupt = false;
    try {
      final content = await file.readAsString();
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
    return _serialized(() async {
      final file = await _resolveFile();
      final imageDir = await _resolveImageDir(create: true);
      final compactEntry = await _externalizeEntryImages(entry, imageDir);
      final history = List<AiChatHistoryEntry>.from(
        await _readHistoryUnlocked(backupOnCorrupt: true),
      );
      final existingIndex =
          history.indexWhere((element) => element.id == compactEntry.id);

      if (existingIndex >= 0) {
        final existing = history[existingIndex];
        history[existingIndex] = compactEntry.copyWith(
          bookId: compactEntry.bookId ?? existing.bookId,
          bookTitle: compactEntry.bookTitle ?? existing.bookTitle,
          customTitle: compactEntry.customTitle ?? existing.customTitle,
        );
      } else {
        history.add(compactEntry);
      }

      history.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
      final maxCount = Prefs().maxAiCacheCount;
      final limit = maxCount <= 0 ? history.length : maxCount;
      final limited = history.take(limit).toList(growable: false);

      await _writeHistoryAtomically(file, limited);
      await _pruneOrphanImages(limited, imageDir);
      SyncDirtyTracker.instance.markAiHistoryDirty();
      return limited;
    });
  }

  static Future<List<AiChatHistoryEntry>> removeEntry(String id) {
    return _serialized(() async {
      final file = await _resolveFile();
      final imageDir = await _resolveImageDir(create: false);
      final history = List<AiChatHistoryEntry>.from(
        await _readHistoryUnlocked(backupOnCorrupt: true),
      );
      final filtered =
          history.where((element) => element.id != id).toList(growable: false);
      if (filtered.length == history.length) return history;
      await _recordDeletes(history.where((element) => element.id == id));
      await _writeHistoryAtomically(file, filtered);
      await _pruneOrphanImages(filtered, imageDir);
      SyncDirtyTracker.instance.markAiHistoryDirty();
      return filtered;
    });
  }

  static Future<List<AiChatHistoryEntry>> renameEntry(
    String id,
    String? customTitle,
  ) {
    return _serialized(() async {
      final file = await _resolveFile();
      final history = List<AiChatHistoryEntry>.from(
        await _readHistoryUnlocked(backupOnCorrupt: true),
      );
      final idx = history.indexWhere((e) => e.id == id);
      if (idx < 0) return history;
      final trimmed = customTitle?.trim();
      history[idx] = history[idx].copyWith(
        customTitle: trimmed,
        clearCustomTitle: trimmed == null || trimmed.isEmpty,
      );
      await _writeHistoryAtomically(file, history);
      SyncDirtyTracker.instance.markAiHistoryDirty();
      return history;
    });
  }

  static Future<void> replaceAllHistory(List<AiChatHistoryEntry> entries) {
    return _serialized(() => _replaceHistoryUnlocked(
        List<AiChatHistoryEntry>.from(entries)
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt))));
  }

  static Future<void> _replaceHistoryUnlocked(
      List<AiChatHistoryEntry> entries) async {
    final file = await _resolveFile();
    final imageDir = await _resolveImageDir(create: false);
    await _readHistoryUnlocked(backupOnCorrupt: true, forSync: true);
    await _writeHistoryAtomically(file, entries);
    await _pruneOrphanImages(entries, imageDir);
  }

  static Future<void> completeSync({
    required AiHistorySyncSnapshot snapshot,
    required List<AiChatHistoryEntry>? entries,
  }) {
    return _serialized(() async {
      // An edit during network I/O must survive both replacement and ack.
      if (_revision != snapshot.revision) {
        throw StateError('AI history changed during sync');
      }
      if (entries != null) {
        final limit = Prefs().maxAiCacheCount;
        final local = limit > 0 ? entries.take(limit).toList() : entries;
        if (!listEquals(local, snapshot.entries)) {
          await _replaceHistoryUnlocked(local);
        }
      }
      final prefs = Prefs().prefs;
      if (snapshot.deletes.isNotEmpty &&
          !await prefs.remove(pendingAiHistoryDeletesKey)) {
        throw StateError('Could not acknowledge AI history deletions');
      }
    });
  }

  static Future<void> clear() {
    return _serialized(() async {
      final file = await _resolveFile();
      if (await file.exists()) {
        await _recordDeletes(await _readHistoryUnlocked(backupOnCorrupt: true));
        await file.delete();
        _revision++;
      }
      final imageDir = await _resolveImageDir(create: false);
      if (await imageDir.exists()) {
        await imageDir.delete(recursive: true);
      }
      SyncDirtyTracker.instance.markAiHistoryDirty();
    });
  }

  static Future<void> _writeHistoryAtomically(
    File targetFile,
    List<AiChatHistoryEntry> entries,
  ) async {
    if (!await targetFile.parent.exists()) {
      await targetFile.parent.create(recursive: true);
    }
    final payload = json.encode(
      entries.map((e) => e.toJson()).toList(growable: false),
    );
    final tmpFile = File(
      '${targetFile.path}.tmp.${DateTime.now().microsecondsSinceEpoch}',
    );
    try {
      await tmpFile.writeAsString(payload, flush: true);
      await tmpFile.rename(targetFile.path);
      _revision++;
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
    final cacheDir = await getAnxCacheDir();
    return File(p.join(cacheDir.path, historyFileName));
  }

  static Future<Directory> _resolveImageDir({required bool create}) async {
    final cacheDir = await getAnxCacheDir();
    final dir = Directory(p.join(cacheDir.path, imageCacheDirName));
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
      final normalized = raw.contains(',') && raw.startsWith('data:')
          ? raw.split(',').last
          : raw;
      final decodedBytes = base64Decode(normalized);
      final compressed = compressImageForHistory(decodedBytes);
      final ext = compressed.mimeType == 'image/jpeg' ? 'jpg' : 'png';
      final digest =
          sha256.convert(compressed.bytes).toString().substring(0, 16);
      final fileName = 'img_$digest.$ext';
      final targetFile = File(p.join(imageDir.path, fileName));
      if (!await targetFile.exists()) {
        await targetFile.writeAsBytes(compressed.bytes, flush: true);
      }
      return ChatMessageContentImage(
        data: '$imageCacheScheme$fileName',
        mimeType: compressed.mimeType,
        detail: imagePart.detail,
      );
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
      if (hydrated == null) {
        return HumanChatMessage(content: ChatMessageContent.text(''));
      }
      if (identical(hydrated, content)) return message;
      return HumanChatMessage(content: hydrated);
    }
    if (content is ChatMessageContentMultiModal) {
      bool changed = false;
      final newParts = <ChatMessageContent>[];
      for (final part in content.parts) {
        if (part is ChatMessageContentImage) {
          final hydrated = await _hydrateImagePart(part, imageDir);
          if (hydrated == null) {
            changed = true;
            continue;
          }
          if (!identical(hydrated, part)) changed = true;
          newParts.add(hydrated);
        } else {
          newParts.add(part);
        }
      }
      if (!changed) return message;
      if (newParts.isEmpty) {
        return HumanChatMessage(content: ChatMessageContent.text(''));
      }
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
    final fileName = p.basename(raw.substring(imageCacheScheme.length));
    if (fileName.isEmpty) return null;
    final file = File(p.join(imageDir.path, fileName));
    if (!await file.exists()) return null;
    try {
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty) return null;
      final fallbackMime =
          fileName.endsWith('.jpg') ? 'image/jpeg' : 'image/png';
      return ChatMessageContentImage(
        data: base64Encode(bytes),
        mimeType: imagePart.mimeType ?? fallbackMime,
        detail: imagePart.detail,
      );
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
    for (final entry in retainedEntries) {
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
