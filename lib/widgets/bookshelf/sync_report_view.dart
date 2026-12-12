import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

class SyncReportView extends StatelessWidget {
  const SyncReportView(
      {super.key, required this.report, required this.onRetry});
  final SyncV2Report report;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final time =
        DateFormat('yyyy-MM-dd HH:mm').format(report.completedAt.toLocal());
    final failed = report.failedModules;
    final libraryChecked =
        report.modules[SyncV2Module.library] == SyncV2Status.completed;
    final changed = report.booksMerged +
            report.notesMerged +
            report.readingTimeCellsUpdated >
        0;
    final heading = report.success
        ? t.webdavSyncComplete
        : report.partial
            ? t.syncV2Partial
            : t.syncV2Failed;
    final bg = report.success ? colors.primaryContainer : colors.errorContainer;
    final fg =
        report.success ? colors.onPrimaryContainer : colors.onErrorContainer;
    final rows = <SyncV2Module, String>{
      SyncV2Module.library: t.syncV2ReportLibrary,
      SyncV2Module.files: t.syncV2ReportFiles,
      SyncV2Module.aiHistory: t.syncV2ReportAi,
      SyncV2Module.bookMemory: t.syncV2ReportMem,
      SyncV2Module.settings: t.syncV2ReportSettings,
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
            t.syncV2NeedsRetry,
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
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(children: [
          Icon(icon, size: 19, color: color),
          const SizedBox(width: 8),
          Expanded(flex: 2, child: Text(rows[module]!)),
          const SizedBox(width: 8),
          Flexible(
              child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Text(label,
                      textAlign: TextAlign.end,
                      style: TextStyle(color: color)))),
        ]),
      );
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const SizedBox(height: 8),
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
                      Text('${t.syncV2Scope} · $time',
                          style: const TextStyle(fontSize: 12)),
                      const SizedBox(height: 6),
                      Text(heading,
                          style: const TextStyle(
                              fontWeight: FontWeight.w600, fontSize: 17)),
                      if (libraryChecked || changed)
                        Text(changed
                            ? t.syncV2LocalChanges(
                                report.booksMerged,
                                report.notesMerged,
                                report.readingTimeCellsUpdated)
                            : t.syncV2LibraryNoChanges),
                      if (report.remoteStateUploaded)
                        Text(report.published
                            ? t.syncV2Published
                            : t.syncV2Unpublished),
                      if (!report.success && !report.partial)
                        Text(t.syncV2ReportNetwork),
                      if (!report.success) ...[
                        const SizedBox(height: 8),
                        FilledButton.icon(
                            onPressed: onRetry,
                            icon: const Icon(Icons.sync),
                            label: Text(t.syncV2Retry)),
                      ],
                    ])),
          )),
      const SizedBox(height: 10),
      for (final m in [
        ...failed,
        ...rows.keys.where((m) => !failed.contains(m))
      ])
        row(m),
      const SizedBox(height: 6),
      Text(t.syncV2LocalOnly,
          style: theme.textTheme.bodySmall
              ?.copyWith(color: colors.onSurfaceVariant)),
      const Divider(height: 28),
    ]);
  }
}
