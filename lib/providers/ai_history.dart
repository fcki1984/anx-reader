import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final aiHistoryProvider = StateNotifierProvider<AiHistoryNotifier,
    AsyncValue<List<AiChatHistoryEntry>>>((ref) {
  return AiHistoryNotifier();
});

class AiHistoryNotifier
    extends StateNotifier<AsyncValue<List<AiChatHistoryEntry>>> {
  AiHistoryNotifier() : super(const AsyncValue.loading()) {
    _load();
  }

  Future<void> _load() async {
    try {
      final history = await AiHistoryStore.readHistory();
      if (mounted) state = AsyncValue.data(history);
    } catch (error, stack) {
      if (mounted) state = AsyncValue.error(error, stack);
    }
  }

  // Keep the previous transcript and its per-message metadata together
  // until the refreshed snapshot can replace both.
  Future<void> refresh() => _load();

  Future<void> upsert(AiChatHistoryEntry entry) async {
    final updated = await AiHistoryStore.upsertEntry(entry);
    state = AsyncValue.data(updated);
  }

  Future<void> remove(String id) async {
    final updated = await AiHistoryStore.removeEntry(id);
    state = AsyncValue.data(updated);
  }

  Future<bool> deleteConfirmed(
    List<AiChatHistoryEntry> targets, {
    required String? accountScope,
    required bool ordinary,
    required bool Function(String id) isReplying,
  }) async {
    final updated = await AiHistoryStore.deleteConfirmed(targets,
        accountScope: accountScope, ordinary: ordinary, isReplying: isReplying);
    if (updated == null) {
      await refresh();
      return false;
    }
    if (mounted) state = AsyncValue.data(updated);
    return true;
  }

  Future<void> rename(String id, String? customTitle) async {
    final updated = await AiHistoryStore.renameEntry(id, customTitle);
    state = AsyncValue.data(updated);
  }

  /// Derive undo from this exact commit, even if a refresh arrives next.
  Future<List<ChatMetadataEdit>?> editMetadataBatch(
      List<ChatMetadataEdit> edits, bool Function() authorized) async {
    final updated = await AiHistoryStore.editMetadataBatch(edits, authorized);
    if (updated == null) return null;
    if (mounted) state = AsyncValue.data(updated);
    final byId = {for (final entry in updated) entry.id: entry};
    return [
      for (final edit in edits)
        (before: byId[edit.before.id]!, after: edit.before),
    ];
  }

  Future<bool> setPinned(String id, bool value) =>
      _applyEdit(AiHistoryStore.setPinned(id, value));

  Future<bool> setActiveTip(String id, String version) =>
      _applyEdit(AiHistoryStore.setActiveTip(id, version));

  Future<bool> setArchived(String id, bool value) =>
      _applyEdit(AiHistoryStore.setArchived(id, value));

  Future<bool> setTags(String id, List<String> tags) =>
      _applyEdit(AiHistoryStore.setTags(id, tags));

  Future<bool> setGeneratedTitle(String id, String title,
          {required String? expectedTitle,
          List<String> tags = const [],
          List<String> expectedTags = const []}) =>
      _applyEdit(AiHistoryStore.setGeneratedTitle(
        id,
        title,
        expectedTitle: expectedTitle,
        tags: tags,
        expectedTags: expectedTags,
      ));

  Future<bool> _applyEdit(Future<List<AiChatHistoryEntry>?> operation) async {
    final updated = await operation;
    if (updated == null) return false;
    if (mounted) state = AsyncValue.data(updated);
    return true;
  }

  AiChatHistoryEntry? findById(String id) {
    return state.maybeWhen(
      data: (entries) {
        for (final entry in entries) {
          if (entry.id == id) {
            return entry;
          }
        }
        return null;
      },
      orElse: () => null,
    );
  }
}
