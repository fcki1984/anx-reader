import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

final syncLocalChangesProvider =
    Provider.autoDispose<Map<SyncV2Module, DateTime>>((ref) {
  final prefs = Prefs();
  final tracker = SyncDirtyTracker.instance;
  final monitor = SyncChangeMonitor.instance;
  final changes = Listenable.merge([prefs, tracker, monitor.pendingChanges]);
  changes.addListener(ref.invalidateSelf);
  ref.onDispose(() => changes.removeListener(ref.invalidateSelf));
  if (!prefs.cloudSyncEnabled) return const {};
  final settings = prefs.syncGeneralSettings ||
      prefs.syncAppearanceSettings ||
      PreferenceAccess.current().active.isNotEmpty;
  final enabled = {
    if (settings) SyncV2Module.settings,
    for (final kind in ReadingData.enabled) kind.module,
  };
  return {
    if (tracker.coreChanged case final time?) SyncV2Module.library: time,
    if (prefs.syncAiHistory && tracker.aiHistoryChanged != null)
      SyncV2Module.aiHistory: tracker.aiHistoryChanged!,
    if (settings && tracker.settingsChanged != null)
      SyncV2Module.settings: tracker.settingsChanged!,
    for (final entry in monitor.pendingChanges.value.entries)
      if (enabled.contains(entry.key)) entry.key: entry.value,
  };
});

// Read names only while this panel is visible. Deleted books remain in
// the library for recovery. Never include a title or note in a network log.
final localPendingBooksProvider =
    FutureProvider.autoDispose<Map<String, DateTime>>((ref) async {
  ref.watch(syncLocalChangesProvider);
  final books = SyncDirtyTracker.instance.changedBooks;
  if (books.isEmpty) return {};
  final ids = books.keys.toList()
    ..sort((a, b) => books[b]!.compareTo(books[a]!));
  final mostRecent = ids.take(20).toList();
  final titles = await bookDao.rawQueryList(
    "SELECT id, title FROM tb_books WHERE id IN (${List.filled(mostRecent.length, '?').join(',')})",
    arguments: mostRecent,
    mapper: (row) => (row['id'] as int, row['title'] as String? ?? ''),
  );
  final names = Map.fromEntries(titles.map((e) => MapEntry(e.$1, e.$2)));
  return {
    for (final id in mostRecent)
      if (names[id]?.isNotEmpty == true)
        (names.values.where((n) => n == names[id]).length > 1
            ? '${names[id]} · #$id'
            : names[id]!): books[id]!
  };
});

final _pendingItems = FutureProvider.autoDispose
    .family<List<PendingReadingItem>, ReadingData>((ref, kind) async {
  ref.watch(syncLocalChangesProvider);
  return ref.read(syncProvider.notifier).pendingReadingEdits(kind);
});

class SyncLocalChanges extends ConsumerWidget {
  const SyncLocalChanges({super.key, required this.changes, this.onSync});

  final Map<SyncV2Module, DateTime> changes;
  final VoidCallback? onSync;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = L10n.of(context);
    final labels = {
      SyncV2Module.library: t.syncV2ReportLibrary,
      SyncV2Module.aiHistory: t.syncV2ReportAi,
      SyncV2Module.settings: t.syncV2ReportSettings,
      for (final kind in ReadingData.values) kind.module: kind.label(t),
    };
    final tracker = SyncDirtyTracker.instance;
    final date = DateFormat('yyyy-MM-dd HH:mm:ss');
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t.syncLocalChanges,
                style: Theme.of(context).textTheme.titleMedium),
            for (final entry in changes.entries) ...[
              Text(
                  '${labels[entry.key]} · ${date.format(entry.value.toLocal())}'),
              for (final kind in ReadingData.enabled)
                if (kind.module == entry.key)
                  for (final item in ref
                          .watch(_pendingItems(kind))
                          .asData
                          ?.value
                          .take(20) ??
                      const <PendingReadingItem>[])
                    Text(
                        [
                          item.name,
                          if (item.page != null)
                            '${t.pdfOcrPages} ${item.page}',
                          if (item.removed) t.syncReadingDeleted,
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall),
              if (entry.key == SyncV2Module.aiHistory)
                for (final chat in tracker.changedChats.take(20))
                  Text(
                      "${chat.title ?? t.aiHistoryUntitled}${chat.removed ? ' · ${t.syncReadingDeleted}' : ''} · ${date.format(chat.time.toLocal())}",
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall),
              if (entry.key == SyncV2Module.library)
                for (final book in ref
                        .watch(localPendingBooksProvider)
                        .asData
                        ?.value
                        .entries ??
                    const <MapEntry<String, DateTime>>[])
                  Text('${book.key} · ${date.format(book.value.toLocal())}',
                      style: Theme.of(context).textTheme.bodySmall),
              if (entry.key == SyncV2Module.library &&
                  SyncDirtyTracker.instance.changedBooks.length > 20)
                Text(t.syncMoreChangedBooks(
                    SyncDirtyTracker.instance.changedBooks.length - 20)),
            ],
            if (onSync != null)
              TextButton.icon(
                  onPressed: onSync,
                  icon: const Icon(Icons.sync),
                  label: Text(t.syncNow)),
          ],
        ),
      ),
    );
  }
}
