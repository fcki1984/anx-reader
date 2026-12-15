part of 'ai_history.dart';

/// Stored separately from the legacy history list. Only the fingerprints of
/// messages seen on deletion are shared. Review content stays on this device.
class _HistoryReviews {
  _HistoryReviews(this.file);
  final File file;
  final deleted = <String, Set<String>>{};
  final resolved = <String>{};
  final pending = <String, AiChatHistoryEntry>{};

  static Future<_HistoryReviews> read() async {
    final file =
        File(p.join(await getAnxDocumentsPath(), 'ai_history_review.json'));
    final result = _HistoryReviews(file);
    if (!await file.exists()) return result;
    // Never overwrite unreadable recovery data with an empty list.
    final raw = jsonDecode(await file.readAsString()) as Map;
    for (final item in (raw['deleted'] as Map).entries) {
      result.deleted[item.key] = Set<String>.from(item.value);
    }
    result.resolved.addAll(List<String>.from(raw['resolved'] ?? const []));
    for (final item in (raw['pending'] as Map).entries) {
      result.pending[item.key] = AiChatHistoryEntry.fromSyncJson(item.value);
    }
    return result;
  }

  Future<void> save() async {
    await AiHistoryStore._writeJsonAtomically(file, {
      'deleted': {for (final e in deleted.entries) e.key: e.value.toList()},
      'resolved': resolved.toList(),
      'pending': {for (final e in pending.entries) e.key: e.value.toJson()},
    });
  }

  /// A deleted parent is never copied into the new topic. Preserve explicit
  /// branch edges and citation indices among the surviving messages.
  void isolate(AiChatHistoryEntry source) {
    final seen = deleted[source.id]!;
    final ids = source.messageVersions;
    final positions = <int, int>{};
    final messages = <ChatMessage>[];
    final parents = <int, int>{};
    final evidence = <int, BookEvidence>{};
    final usage = <int, AiMessageUsage>{};
    final attachments = <int, String>{};
    for (var i = 0; i < ids.length; ++i) {
      if (seen.contains(ids[i])) continue;
      final parent = positions[source.messageParents[i] ?? i - 1] ?? -1;
      final index = positions[i] = messages.length;
      if (parent != index - 1) parents[index] = parent;
      if (source.evidence[i] case final citation?) evidence[index] = citation;
      if (source.usage[i] case final messageUsage?) usage[index] = messageUsage;
      if (source.attachmentHashes[i] case final hash?) {
        attachments[index] = hash;
      }
      messages.add(source.messages[i]);
    }
    if (messages.isEmpty) return;
    final key = sha256.convert(utf8.encode(jsonEncode([source.id, ...ids])));
    final reviewId = 'recovered_$key';
    if (resolved.contains(reviewId)) return;
    pending[source.id] = AiChatHistoryEntry(
      id: reviewId,
      serviceId: source.serviceId,
      model: source.model,
      createdAt: source.updatedAt,
      updatedAt: source.updatedAt,
      completed: source.completed,
      bookKey: source.bookKey,
      bookId: source.bookId,
      bookTitle: source.bookTitle,
      messages: messages,
      messageParents: parents,
      evidence: evidence,
      usage: usage,
      attachmentHashes: attachments,
    );
  }
}
