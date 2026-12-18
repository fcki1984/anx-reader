import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

final syncBookTitlesProvider = FutureProvider.autoDispose<Map<String, String>>(
  (ref) async {
    ref.watch(syncV2ReportProvider);
    final books = await bookDao.selectBooks();
    return {
      for (final book in books.reversed)
        SyncBookChange.digestOf(SyncKeyBuilder.bookKey(
          fileMd5: book.md5,
          filePath: book.filePath,
          title: book.title,
        )): book.title,
    };
  },
);

String _time(SyncV2Report report, L10n t) {
  final trigger = switch (report.trigger) {
    SyncTrigger.auto => t.syncV2Auto,
    SyncTrigger.manual => t.syncV2Manual,
    null => null,
  };
  final time =
      DateFormat('yyyy-MM-dd HH:mm:ss').format(report.completedAt.toLocal());
  return [if (trigger != null) trigger, time].join(' · ');
}

String _heading(SyncV2Report report, L10n t) => report.success
    ? t.webdavSyncComplete
    : report.partial
        ? t.syncV2Partial
        : t.syncV2Failed;

String _failure(SyncFailure? reason, L10n t) => switch (reason) {
      SyncFailure.access => t.syncV2ErrorAccess,
      SyncFailure.network => t.syncV2ErrorNetwork,
      SyncFailure.data => t.syncV2ErrorData,
      SyncFailure.storage => t.syncV2ErrorStorage,
      SyncFailure.server => t.syncV2ErrorServer,
      SyncFailure.conflict => t.syncV2ErrorConflict,
      SyncFailure.unknown || null => t.syncV2ErrorUnknown,
    };

class SyncReportView extends StatelessWidget {
  const SyncReportView({
    super.key,
    required this.report,
    required this.onRetry,
    this.pendingOnly = false,
    this.historical = false,
  });
  final SyncV2Report report;
  final VoidCallback? onRetry;
  final bool pendingOnly;
  final bool historical;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final failed = report.failedModules;
    final libraryChecked =
        report.modules[SyncV2Module.library] == SyncV2Status.completed;
    final changed = report.booksMerged +
            report.notesMerged +
            report.readingTimeCellsUpdated >
        0;
    final bg = report.success ? colors.primaryContainer : colors.errorContainer;
    final fg =
        report.success ? colors.onPrimaryContainer : colors.onErrorContainer;
    final rows = <SyncV2Module, String>{
      SyncV2Module.library: t.syncV2ReportLibrary,
      SyncV2Module.files: t.syncV2ReportFiles,
      SyncV2Module.aiHistory: t.syncV2ReportAi,
      SyncV2Module.vectors: t.vectorCloud,
      SyncV2Module.settings: t.syncV2ReportSettings,
      for (final kind in ReadingData.values)
        if (report.modules[kind.module] != null &&
            report.modules[kind.module] != SyncV2Status.disabled &&
            report.modules[kind.module] != SyncV2Status.skipped)
          kind.module: kind.label(t),
      SyncV2Module.calibre: 'Calibre',
      SyncV2Module.manifest: t.syncV2ReportManifest,
    };

    Widget row(SyncV2Module module) {
      final status = report.modules[module] ?? SyncV2Status.skipped;
      final (icon, label, color) = switch (status) {
        SyncV2Status.completed => (
            Icons.check_circle_outline,
            t.syncV2Checked,
            colors.primary
          ),
        SyncV2Status.failed => (
            Icons.error_outline,
            historical ? t.syncV2Failed : t.syncV2NeedsRetry,
            colors.error
          ),
        SyncV2Status.disabled => (
            Icons.toggle_off_outlined,
            t.syncV2Off,
            colors.onSurfaceVariant
          ),
        SyncV2Status.skipped => (
            Icons.remove_circle_outline,
            t.syncV2Skipped,
            colors.onSurfaceVariant
          ),
      };
      final direction = switch ((
        report.uploaded.contains(module),
        report.applied.contains(module)
      )) {
        (true, true) => t.syncV2Both,
        (true, false) => t.syncV2Uploaded,
        (false, true) => t.syncV2Applied,
        _ => null,
      };
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(icon, size: 18, color: color),
            const SizedBox(width: 8),
            Expanded(
                flex: 2,
                child: Text(rows[module]!, style: theme.textTheme.bodyLarge)),
            const SizedBox(width: 8),
            Flexible(
                child: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Text(label,
                        textAlign: TextAlign.end,
                        style: TextStyle(color: color)))),
          ]),
          if (direction != null)
            Padding(
                padding: const EdgeInsetsDirectional.only(start: 26, top: 3),
                child: Text(direction,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.primary))),
          if (module == SyncV2Module.vectors && report.vectors != null)
            Padding(
                padding: const EdgeInsetsDirectional.only(start: 26, top: 4),
                child: Text(vectorSummary(t, report.vectors!),
                    style: theme.textTheme.bodySmall)),
          if (status == SyncV2Status.failed)
            Padding(
                padding: const EdgeInsetsDirectional.only(start: 26, top: 4),
                child: Text(_failure(report.errors[module], t),
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.error))),
        ]),
      );
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 8),
      if (!historical)
        Semantics(
          liveRegion: true,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
                color: bg, borderRadius: BorderRadius.circular(16)),
            child: DefaultTextStyle(
              style: theme.textTheme.bodyMedium!.copyWith(color: fg),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_time(report, t),
                        style: theme.textTheme.labelSmall?.copyWith(color: fg)),
                    const SizedBox(height: 6),
                    Text(
                        pendingOnly
                            ? t.syncV2Pending(failed.length)
                            : _heading(report, t),
                        style:
                            theme.textTheme.titleMedium?.copyWith(color: fg)),
                    if (report.remoteStateUploaded && !pendingOnly)
                      Text(report.published
                          ? t.syncV2Published
                          : t.syncV2Unpublished),
                    if (!report.success) ...[
                      const SizedBox(height: 8),
                      FilledButton.icon(
                          onPressed: onRetry,
                          icon: const Icon(Icons.sync),
                          label: Text(t.syncV2Retry)),
                    ],
                  ]),
            ),
          ),
        ),
      const SizedBox(height: 10),
      for (final module in failed) row(module),
      if (!pendingOnly) ...[
        if (libraryChecked || changed)
          Text(
              changed
                  ? t.syncV2LocalChanges(report.booksMerged, report.notesMerged,
                      report.readingTimeCellsUpdated)
                  : t.syncV2LibraryNoChanges,
              style: theme.textTheme.bodyMedium),
        if (report.changes.isNotEmpty)
          _BookChanges(
              key: ValueKey(report.completedAt), changes: report.changes),
        for (final module in rows.keys.where((m) => !failed.contains(m)))
          row(module),
        if (!historical) ...[
          const SizedBox(height: 6),
          Text(t.syncV2LocalOnly,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.onSurfaceVariant)),
          const Divider(height: 28),
        ],
      ],
    ]);
  }
}

class _BookChanges extends ConsumerStatefulWidget {
  const _BookChanges({super.key, required this.changes});
  final List<SyncBookChange> changes;

  @override
  ConsumerState<_BookChanges> createState() => _BookChangesState();
}

class _BookChangesState extends ConsumerState<_BookChanges> {
  int shown = 5;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final titles = ref.watch(syncBookTitlesProvider);
    String detail(SyncBookChange change) {
      final from =
          change.from == null ? null : '${(100 * change.from!).round()}%';
      final to = change.to == null ? null : '${(100 * change.to!).round()}%';
      return [
        if (change.update != null)
          switch (change.update!) {
            SyncBookUpdate.added => t.syncV2Added,
            SyncBookUpdate.removed => t.syncV2Removed,
            SyncBookUpdate.metadata => t.syncV2BookUpdated,
          },
        if (to != null)
          from == to
              ? t.syncV2Moved
              : '${t.syncV2Progress} ${from == null ? to : "$from → $to"}',
        if (change.otherNotes > 0) '${t.syncV2Notes} ${change.otherNotes}',
        if (change.thoughtsAdded > 0)
          '${t.thoughtAdded} ${change.thoughtsAdded}',
        if (change.thoughtsUpdated > 0)
          '${t.thoughtEdited} ${change.thoughtsUpdated}',
        if (change.thoughtsDeleted > 0)
          '${t.thoughtRemoved} ${change.thoughtsDeleted}',
        if (change.thoughtsPending > 0)
          '${t.thoughtPending} ${change.thoughtsPending}',
      ].join(' · ');
    }

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainer,
          borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(t.syncV2Changes, style: theme.textTheme.titleSmall),
        if (titles.isLoading) const LinearProgressIndicator(),
        for (final change in widget.changes.take(shown)) ...[
          const SizedBox(height: 8),
          Text(titles.valueOrNull?[change.digest] ?? t.syncV2Unavailable,
              maxLines: 2, overflow: TextOverflow.ellipsis),
          Text(detail(change),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.primary)),
        ],
        if (widget.changes.length > shown)
          TextButton(
              onPressed: () => setState(() => shown += 20),
              child: Text(t.more)),
      ]),
    );
  }
}

class SyncHistoryView extends ConsumerWidget {
  const SyncHistoryView({super.key});

  Future<void> _confirmClear(BuildContext context, WidgetRef ref) async {
    final t = L10n.of(context);
    final clear = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(t.syncV2Clear),
        content: Text(t.syncV2ClearHint),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(t.commonCancel)),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(t.commonConfirm)),
        ],
      ),
    );
    if (clear == true && context.mounted) {
      await ref.read(syncProvider.notifier).clearSyncV2History();
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    return ref.watch(syncV2HistoryProvider).when(
          loading: () => const LinearProgressIndicator(),
          error: (_, __) => Text(t.syncV2ReadError),
          data: (items) =>
              Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(t.syncV2HistoryHint, style: theme.textTheme.bodySmall),
            if (items.isEmpty)
              Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(t.syncV2NoHistory))
            else ...[
              Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton.icon(
                      icon: const Icon(Icons.delete_sweep_outlined),
                      onPressed: () => _confirmClear(context, ref),
                      label: Text(t.syncV2Clear))),
              for (final item in items)
                ExpansionTile(
                  key: ValueKey(item.completedAt),
                  tilePadding: EdgeInsets.zero,
                  title: Text(_heading(item, t),
                      style: theme.textTheme.titleSmall?.copyWith(
                          color: item.success
                              ? theme.colorScheme.primary
                              : theme.colorScheme.error)),
                  subtitle:
                      Text(_time(item, t), style: theme.textTheme.bodySmall),
                  children: [
                    SyncReportView(
                        report: item, onRetry: null, historical: true)
                  ],
                ),
            ]
          ]),
        );
  }
}
