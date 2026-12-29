part of 'ai_history.dart';

/// Stored separately from the legacy history list. Only the fingerprints of
/// messages seen on deletion are shared. Review content stays on this device.
class _HistoryReviews {
  _HistoryReviews(this.file);
  final File file;
  final deleted = <String, Set<String>>{};
  final ordinaryClears = <String, Set<String>>{};
  final resolved = <String>{};
  final pending = <String, AiChatHistoryEntry>{};

  static Future<_HistoryReviews> read(String? scope) async {
    final root = await getAnxDocumentsPath();
    if (scope == null) {
      return _readFile(File(p.join(root, 'ai_history_review.json')));
    }
    final file = File(p.join(root, 'ai_history_review.$scope.json'));
    return _readFile(file);
  }

  /// All accounts share the image directory. A cleanup on B must preserve
  /// photos referenced only by a pending recovery on A or an unclaimed file.
  static Future<List<AiChatHistoryEntry>> allPending(Directory root) async {
    final pending = <AiChatHistoryEntry>[];
    await for (final entry in root.list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (entry is File &&
          name.startsWith('ai_history_review.') &&
          name.endsWith('.json')) {
        pending.addAll((await _readFile(entry)).pending.values);
      }
    }
    return pending;
  }

  static Future<_HistoryReviews> _readFile(File file) async {
    final result = _HistoryReviews(file);
    if (!await file.exists()) return result;
    // Never overwrite unreadable recovery data with an empty list.
    final raw = jsonDecode(await file.readAsString()) as Map;
    for (final item in (raw['deleted'] as Map).entries) {
      result.deleted[item.key] = Set<String>.from(item.value);
    }
    for (final item in ((raw['ordinaryClears'] ?? const {}) as Map).entries) {
      result.ordinaryClears[item.key] = Set<String>.from(item.value);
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
      if (ordinaryClears.isNotEmpty)
        'ordinaryClears': {
          for (final e in ordinaryClears.entries) e.key: e.value.toList()
        },
      'resolved': resolved.toList(),
      'pending': {for (final e in pending.entries) e.key: e.value.toJson()},
    });
  }

  String _reviewId(String legacyId) {
    final name = p.basename(file.path);
    if (name == 'ai_history_review.json') return legacyId;
    final key = legacyId.replaceFirst('recovered_', '');
    return 'recovered_${sha256.convert(utf8.encode('$name/$key'))}';
  }

  /// A deleted parent is never copied into the new topic. Preserve explicit
  /// branch edges and citation indices among the surviving messages.
  void isolate(AiChatHistoryEntry source) {
    final seen = deleted[source.id]!;
    final ids = source.messageVersions;
    final positions = <int, int>{};
    final messages = <ChatMessage>[];
    final parents = <int, int>{};
    final branches = <int, String>{};
    final evidence = <int, BookEvidence>{};
    final usage = <int, AiMessageUsage>{};
    final attachments = <int, String>{};
    for (var i = 0; i < ids.length; ++i) {
      if (seen.contains(ids[i])) continue;
      final parent = positions[source.messageParents[i] ?? i - 1] ?? -1;
      final index = positions[i] = messages.length;
      if (parent != index - 1) parents[index] = parent;
      if (source.branchIds[i] case final branch?) branches[index] = branch;
      if (source.evidence[i] case final citation?) evidence[index] = citation;
      if (source.usage[i] case final messageUsage?) usage[index] = messageUsage;
      if (source.attachmentHashes[i] case final hash?) {
        attachments[index] = hash;
      }
      messages.add(source.messages[i]);
    }
    if (messages.isEmpty) return;
    final key = sha256.convert(utf8.encode(jsonEncode([source.id, ...ids])));
    // Identical transcripts can be waiting on two accounts. A stale dialog
    // must not resolve the other account's copy. Honor old resolved IDs, too.
    final legacyId = 'recovered_$key';
    if (resolved.contains(legacyId) ||
        pending.containsKey(legacyId) ||
        pending[source.id]?.id == legacyId) {
      return;
    }
    final reviewId = _reviewId(legacyId);
    if (resolved.contains(reviewId)) return;
    pending[source.id] = AiChatHistoryEntry(
      id: reviewId,
      serviceId: source.serviceId,
      model: source.model,
      modelChoice: source.modelChoice,
      createdAt: source.updatedAt,
      updatedAt: source.updatedAt,
      completed: source.completed,
      bookKey: source.bookKey,
      bookId: source.bookId,
      bookTitle: source.bookTitle,
      messages: messages,
      messageParents: parents,
      branchIds: branches,
      activeTip: positions[source.activeTip],
      evidence: evidence,
      usage: usage,
      attachmentHashes: attachments,
    );
  }
}
