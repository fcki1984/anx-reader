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
    final legacy = File(p.join(root, 'ai_history_review.json'));
    final owner = Prefs().legacySyncAccountScope;
    if (scope == null && owner == null) return _readFile(legacy);
    if (owner == null &&
        !Prefs().hasLegacySyncRecords &&
        await legacy.exists()) {
      await Prefs().flagLegacySyncRecords();
    }
    final file =
        File(p.join(root, 'ai_history_review.${scope ?? 'offline'}.json'));
    if (scope != null && scope == owner && await legacy.exists()) {
      // A user may already have edited this account while deciding which
      // account should resume the older queue. Keep both sets of messages.
      if (!await file.exists()) {
        await legacy.rename(file.path);
      } else {
        final older = await _readFile(legacy);
        final current = await _readFile(file);
        for (final entry in older.deleted.entries) {
          (current.deleted[entry.key] ??= {}).addAll(entry.value);
        }
        for (final entry in older.ordinaryClears.entries) {
          (current.ordinaryClears[entry.key] ??= {}).addAll(entry.value);
        }
        current.resolved.addAll(older.resolved);
        for (final entry in older.pending.entries) {
          final id = entry.value.id;
          final scopedId = current._reviewId(id);
          final existing = current.pending[entry.key];
          if (current.resolved.contains(id) ||
              current.resolved.contains(scopedId) ||
              existing?.id == scopedId ||
              existing?.id == id) {
            continue;
          }
          // Both files can contain a different reply to the same deleted
          // conversation. Preserve the earlier one for a separate decision.
          current.pending[existing == null ? entry.key : id] = entry.value;
        }
        await current.save();
        await legacy.delete();
        return current;
      }
    }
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
