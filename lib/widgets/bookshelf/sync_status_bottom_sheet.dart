import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'dart:io';

import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/page/settings_page/sync.dart'
    show showAnxCloudLoginDialog;
import 'package:anx_reader/page/settings_page/preference_sync.dart';
import 'package:anx_reader/providers/preferences_sync.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/book_sync_status_icon.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/bookshelf/sync_download_preview.dart';
import 'package:anx_reader/widgets/bookshelf/sync_local_changes.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/widgets/linear_proportion_bar.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:anx_reader/widgets/bookshelf/reading_review.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'package:path/path.dart' show join;

Future<void> showSyncStatusBottomSheet(BuildContext context) async {
  SyncChangeMonitor.instance.refreshPendingChanges();
  final String dbPath;
  try {
    dbPath = await getAnxDataBasesPath();
  } catch (_) {
    if (context.mounted && taskPageVisible(context)) {
      AnxToast.show(L10n.of(context).syncV2ReadError);
    }
    return;
  }
  if (!context.mounted || !taskPageVisible(context)) return;
  await showModalBottomSheet<void>(
    useSafeArea: true,
    useRootNavigator: true,
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    sheetAnimationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    builder: (context) => SyncStatusBottomSheet(dbPath: dbPath),
  );
}

class SyncStatusBottomSheet extends ConsumerStatefulWidget {
  const SyncStatusBottomSheet({super.key, required this.dbPath});

  final String dbPath;

  @override
  ConsumerState<SyncStatusBottomSheet> createState() =>
      _SyncStatusBottomSheetState();
}

class _SyncStatusBottomSheetState extends ConsumerState<SyncStatusBottomSheet> {
  int tab = 0;

  @override
  Widget build(BuildContext context) {
    final syncState = ref.watch(syncProvider);
    final localChanges = ref.watch(syncLocalChangesProvider);
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    final v2 = Prefs().cloudSyncEnabled;
    final revoked = v2 && ref.watch(cloudAuthRevokedProvider);
    final status = revoked ? null : ref.watch(syncStatusProvider);
    final files = status?.isLoading == true ? null : status?.asData?.value;
    final preview = files != null && files.directoryKnown
        ? BookDownloadPreview(files, Prefs().syncComicFiles)
        : null;
    final localDb = File(join(widget.dbPath, 'app_database.db'));

    final DateTime? lastUploadTime = Prefs().lastUploadBookDate;
    final latest = v2 ? ref.watch(syncV2ReportProvider) : null;
    final report = latest?.isLoading == true ? null : latest?.asData?.value;
    final removal = v2 ? ref.watch(deletionReviewProvider) : null;
    final pending = v2 ? ref.watch(pendingThoughtsProvider) : null;
    final preferences = v2 ? ref.watch(preferenceIssuesProvider) : null;
    final currentIssues =
        preferences?.isLoading == false ? preferences?.asData?.value : null;
    final issues = tab == 1
        ? currentIssues?.where((issue) => !issue.waiting).toList()
        : currentIssues;
    final List<ThoughtConflict> reviews =
        (pending?.isLoading == true ? null : pending?.asData?.value) ??
            const [];
    final reading = v2 ? ref.watch(readingConflictsProvider) : null;
    final index = v2 ? tab : 0;
    final settingsInReport = !revoked &&
        !syncState.isSyncing &&
        report != null &&
        (index == 0
            ? report.modules.containsKey(SyncV2Module.settings)
            : report.failedModules.contains(SyncV2Module.settings));
    final summary = v2 && index != 2 && issues != null && issues.isNotEmpty
        ? PreferenceSummary(
            issues: issues,
            expanded: index == 1,
            busy: syncState.isSyncing || revoked)
        : null;
    final labels = [
      l10n.syncV2Recent,
      l10n.syncV2PendingTab,
      l10n.syncV2History
    ];
    void retry() => requestManualSync(ref);
    final lastSyncError = ref.read(syncProvider.notifier).lastSyncError;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(children: [
              Expanded(
                  child: v2
                      ? Text(l10n.syncV2Center,
                          style: theme.textTheme.titleLarge)
                      : _buildSyncingIndicator(syncState, theme, l10n)),
              IconButton(
                tooltip: l10n.syncV2DiagnosticsTitle,
                icon: const Icon(Icons.monitor_heart_outlined),
                onPressed: () => showSyncDiagnosticsSheet(context, ref),
              ),
            ]),
            if (v2)
              Wrap(spacing: 6, children: [
                for (var i = 0; i < labels.length; i++)
                  ChoiceChip(
                    selected: i == index,
                    showCheckmark: false,
                    label: Text(labels[i]),
                    onSelected: (_) => setState(() => tab = i),
                  ),
              ]),
            Flexible(
                child: SingleChildScrollView(
              key: ValueKey(index),
              padding: const EdgeInsets.only(top: 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (revoked) ...[
                    Text(l10n.cloudAccessLost,
                        style: TextStyle(color: theme.colorScheme.error)),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton.icon(
                        icon: const Icon(Icons.login),
                        label: Text(l10n.cloudChange),
                        onPressed: syncState.isSyncing
                            ? null
                            : () => showAnxCloudLoginDialog(context, ref),
                      ),
                    ),
                  ],
                  if (v2 && !revoked && syncState.isSyncing && index != 2)
                    _buildSyncingIndicator(syncState, theme, l10n),
                  if (v2 && index != 2 && localChanges.isNotEmpty)
                    SyncLocalChanges(
                        changes: localChanges,
                        onSync: !revoked &&
                                index == 1 &&
                                !syncState.isSyncing &&
                                report?.success != false
                            ? retry
                            : null),
                  if (summary != null && !settingsInReport) summary,
                  if (index != 2 &&
                      removal?.isLoading == false &&
                      removal?.asData?.value != null)
                    _DeletionCard(
                        review: removal!.requireValue!,
                        busy: syncState.isSyncing,
                        retry: retry),
                  if (v2 && index != 2 && reading?.isLoading == false)
                    for (final conflict in reading?.asData?.value ?? const [])
                      ReadingReview(conflict: conflict),
                  if (v2 && index != 2 && reviews.isNotEmpty)
                    ThoughtReviewList(reviews: reviews),
                  if (v2 &&
                      index != 2 &&
                      (removal?.hasError == true ||
                          pending?.hasError == true ||
                          preferences?.hasError == true ||
                          reading?.hasError == true))
                    Text(l10n.syncV2ReadError),
                  if (v2 && index == 0 && !revoked)
                    const IndexTaskCard(inSyncCenter: true),
                  if (index == 2)
                    const SyncHistoryView()
                  // Until the current run finishes, this report belongs to
                  // the preceding run. Keep it available under History only.
                  else if (revoked || (v2 && syncState.isSyncing))
                    const SizedBox.shrink()
                  else if (latest?.hasError == true)
                    Text(l10n.syncV2ReadError)
                  else if (latest?.isLoading == true && report == null)
                    const RefreshProgress()
                  else if (index == 1 &&
                      (report == null || report.success)) ...[
                    if (localChanges.isEmpty &&
                        reviews.isEmpty &&
                        issues?.isEmpty == true &&
                        removal?.isLoading == false &&
                        removal?.asData != null &&
                        removal?.asData?.value == null &&
                        pending?.isLoading == false &&
                        pending?.asData != null &&
                        reading?.isLoading == false &&
                        reading?.asData?.value.isEmpty == true)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Text(l10n.syncV2NoPending),
                      )
                  ] else if (report != null)
                    SyncReportView(
                      report: report,
                      preferenceSummary: settingsInReport ? summary : null,
                      awaitingReview: {
                        if (reviews.isNotEmpty) SyncV2Module.library,
                        if (reading?.isLoading == false)
                          for (final conflict
                              in reading?.asData?.value ?? const [])
                            conflict.kind.module,
                      },
                      pendingOnly: index == 1,
                      onRetry: syncState.isSyncing ? null : retry,
                    )
                  else if (v2)
                    Text(l10n.syncV2NoHistory),
                  if (index == 0 &&
                      !revoked &&
                      !(v2 && syncState.isSyncing)) ...[
                    if (!v2 &&
                        report == null &&
                        lastSyncError != null &&
                        lastSyncError.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.errorContainer,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.warning_amber_rounded,
                              size: 18,
                              color: theme.colorScheme.onErrorContainer,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                l10n.syncV2LastErrorBanner(lastSyncError),
                                maxLines: 3,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onErrorContainer,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    if (report == null && localDb.existsSync())
                      _buildUpdateTimeInfo(localDb.lastModifiedSync(),
                          lastUploadTime, theme, l10n),
                    if (v2)
                      Text(l10n.syncV2FileLocations,
                          style: theme.textTheme.titleMedium),
                    const SizedBox(height: 16),
                    if (status?.isLoading == true) ...[
                      Text(l10n.syncDirectoryLoading),
                      const RefreshProgress(),
                    ] else if (preview == null || files == null) ...[
                      Text(l10n.syncDirectoryUnknown),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TextButton.icon(
                          icon: const Icon(Icons.refresh),
                          onPressed: () => ref.invalidate(syncStatusProvider),
                          label: Text(l10n.commonRetry),
                        ),
                      ),
                    ] else ...[
                      if (files.localOnly.isNotEmpty ||
                          files.remoteOnly.isNotEmpty ||
                          files.both.isNotEmpty ||
                          files.nonExistent.isNotEmpty)
                        _buildBookDistributionChart(
                            files.localOnly.length,
                            files.remoteOnly.length,
                            files.both.length,
                            files.nonExistent.length,
                            theme),
                      _buildBookStats(
                          files.localOnly.length,
                          files.remoteOnly.length,
                          files.both.length,
                          files.nonExistent.length,
                          theme,
                          l10n),
                      const SizedBox(height: 10),
                      if (files.nonExistent.isNotEmpty)
                        _buildNonExistentTip(theme, l10n),
                      if (preview.skippedComics.isNotEmpty)
                        Text(l10n.syncComicFilesDisabled),
                      if (preview.ready.isEmpty)
                        Text(files.remoteOnly.isEmpty &&
                                files.nonExistent.isEmpty &&
                                (files.localOnly.isNotEmpty ||
                                    files.both.isNotEmpty)
                            ? l10n.syncAllLocal
                            : l10n.syncNothingAvailable),
                    ],
                    const SizedBox(height: 30),
                    _buildActionButtons(
                        context, ref, l10n, report?.success != false, preview),
                  ],
                ],
              ),
            )),
          ],
        ),
      ),
    );
  }

  Widget _buildNonExistentTip(ThemeData theme, L10n l10n) {
    return Row(
      children: [
        Icon(Icons.info_outline,
            size: 18, color: theme.colorScheme.onSurfaceVariant),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            l10n.bookSyncStatusNonExistentTip,
            style: theme.textTheme.bodySmall,
          ),
        ),
      ],
    );
  }

  Widget _buildSyncingIndicator(
    SyncStateModel syncState,
    ThemeData theme,
    L10n l10n,
  ) {
    String byteToHuman(int byte) {
      if (byte < 1024) {
        return '$byte B';
      } else if (byte < 1024 * 1024) {
        return '${(byte / 1024).toStringAsFixed(2)} KB';
      } else if (byte < 1024 * 1024 * 1024) {
        return '${(byte / 1024 / 1024).toStringAsFixed(2)} MB';
      } else {
        return '${(byte / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
      }
    }

    if (!syncState.isSyncing) {
      return Text(
        l10n.bookSyncStatusNotSyncing,
        style: theme.textTheme.titleMedium?.copyWith(
          fontWeight: FontWeight.bold,
        ),
      );
    }

    if (syncState.direction == SyncDirection.both) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(l10n.webdavSyncing, style: theme.textTheme.titleMedium),
        const RefreshProgress(),
      ]);
    }
    final syncDirection = syncState.direction == SyncDirection.upload
        ? l10n.bookSyncStatusUploadingTitle
        : l10n.bookSyncStatusDownloadingTitle;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(syncDirection, style: theme.textTheme.titleMedium),
        Text(syncState.fileName, style: theme.textTheme.bodyMedium),
        const SizedBox(height: 10),
        LinearProgressIndicator(
          value: syncState.total > 0 ? syncState.count / syncState.total : 0,
        ),
        const SizedBox(height: 5),
        Text(
            '${byteToHuman(syncState.count)} / ${byteToHuman(syncState.total)}'),
        const SizedBox(height: 20),
        const Divider(),
      ],
    );
  }

  Widget _buildUpdateTimeInfo(
    DateTime localTime,
    DateTime? lastUploadTime,
    ThemeData theme,
    L10n l10n,
  ) {
    Widget buildTimeRow(
      String label,
      String time,
      ThemeData theme,
    ) {
      return Row(
        children: [
          Expanded(
            flex: 2,
            child: Text(label, style: theme.textTheme.bodyMedium),
          ),
          Text(time, style: theme.textTheme.bodyMedium),
        ],
      );
    }

    final dateFormatter = DateFormat('yyyy-MM-dd HH:mm:ss');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        buildTimeRow(l10n.bookSyncStatusLocalUpdateTime,
            dateFormatter.format(localTime), theme),
        const SizedBox(height: 5),
        buildTimeRow(
            l10n.bookSyncStatusLastSyncTime,
            lastUploadTime != null
                ? dateFormatter.format(lastUploadTime)
                : l10n.bookSyncStatusNoSyncYet,
            theme),
      ],
    );
  }

  Widget _buildBookDistributionChart(
    int localOnly,
    int remoteOnly,
    int both,
    int nonExistent,
    ThemeData theme,
  ) {
    final total = localOnly + remoteOnly + both + nonExistent;

    return LinearProportionBar(segments: [
      SegmentData(
        proportion: total > 0 ? localOnly / total : 0,
        color: BookSyncStatusIcon.colorFor(
            BookSyncStatusEnum.localOnly, theme.colorScheme),
        showLabel: true,
      ),
      SegmentData(
        proportion: total > 0 ? remoteOnly / total : 0,
        color: BookSyncStatusIcon.colorFor(
            BookSyncStatusEnum.remoteOnly, theme.colorScheme),
        showLabel: true,
      ),
      SegmentData(
        proportion: total > 0 ? both / total : 0,
        color: BookSyncStatusIcon.colorFor(
            BookSyncStatusEnum.both, theme.colorScheme),
        showLabel: true,
      ),
      SegmentData(
        proportion: total > 0 ? nonExistent / total : 0,
        color: BookSyncStatusIcon.colorFor(
            BookSyncStatusEnum.nonExistent, theme.colorScheme),
        showLabel: true,
      ),
    ]);
  }

  Widget _buildBookStats(
    int localOnly,
    int remoteOnly,
    int both,
    int nonExistent,
    ThemeData theme,
    L10n l10n,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 10),
        _buildStatRow(
            l10n.bookSyncStatusLocalOnlyBooks,
            l10n.bookSyncStatusBooksCount(localOnly),
            BookSyncStatusEnum.localOnly,
            theme),
        const SizedBox(height: 5),
        _buildStatRow(
            l10n.bookSyncStatusRemoteOnlyBooks,
            l10n.bookSyncStatusBooksCount(remoteOnly),
            BookSyncStatusEnum.remoteOnly,
            theme),
        const SizedBox(height: 5),
        _buildStatRow(
            l10n.bookSyncStatusBothBooks,
            l10n.bookSyncStatusBooksCount(both),
            BookSyncStatusEnum.both,
            theme),
        const SizedBox(height: 5),
        _buildStatRow(
            l10n.bookSyncStatusNonExistentBooks,
            l10n.bookSyncStatusBooksCount(nonExistent),
            BookSyncStatusEnum.nonExistent,
            theme),
      ],
    );
  }

  Widget _buildStatRow(
    String label,
    String value,
    BookSyncStatusEnum syncStatus,
    ThemeData theme,
  ) {
    return Row(
      children: [
        BookSyncStatusIcon(syncStatus: syncStatus),
        const SizedBox(width: 8),
        Expanded(
          flex: 2,
          child: Text(label, style: theme.textTheme.bodyMedium),
        ),
        Text(value,
            style: theme.textTheme.bodyMedium
                ?.copyWith(fontWeight: FontWeight.bold)),
      ],
    );
  }

  Widget _buildActionButtons(
    BuildContext context,
    WidgetRef ref,
    L10n l10n,
    bool showSync,
    BookDownloadPreview? preview,
  ) {
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      children: [
        if (preview != null && preview.ready.isNotEmpty)
          OutlinedButton.icon(
            icon: const Icon(Icons.download_for_offline),
            label: Text(l10n.downloadAllBooks),
            onPressed: ref.watch(syncProvider).isSyncing
                ? null
                : () => previewBookDownloads(context, ref, preview),
          ),
        if (showSync)
          FilledButton.icon(
            icon: const Icon(Icons.sync),
            label: Text(L10n.of(context).syncNow),
            onPressed: () {
              final isSyncing = ref.read(syncProvider).isSyncing;
              if (isSyncing) {
                AnxToast.show(l10n.webdavSyncing);
              } else {
                requestManualSync(ref);
              }
            },
          ),
      ],
    );
  }
}

class _DeletionCard extends ConsumerWidget {
  const _DeletionCard(
      {required this.review, required this.busy, required this.retry});
  final DeletionReview review;
  final bool busy;
  final VoidCallback retry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final scope = Prefs().syncAccountScope;
    final body = [
      t.reviewDeletionBody(review.books, review.notes),
      if (review.sources.isNotEmpty)
        '${t.syncDeletionSources} · ${review.sources.join(' · ')}',
    ].join('\n\n');
    Future<void> choose(bool keep) async {
      if (!keep) {
        final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => ListenableBuilder(
                listenable: Prefs(),
                builder: (context, _) {
                  final current = Prefs().syncAccountScope == scope;
                  return AlertDialog(
                      title: Text(t.reviewDelete),
                      scrollable: true,
                      content: Text(current ? body : t.syncLegacyChanged),
                      actions: [
                        TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: Text(t.commonCancel)),
                        if (current)
                          TextButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: Text(t.reviewDelete)),
                      ]);
                }));
        if (ok != true || !context.mounted) return;
      }
      if (Prefs().syncAccountScope != scope) {
        ref.invalidate(deletionReviewProvider);
        return;
      }
      try {
        await ref
            .read(syncProvider.notifier)
            .chooseDeletion(review, keep: keep);
        if (context.mounted && Prefs().syncAccountScope == scope) retry();
      } catch (_) {
        if (context.mounted) {
          ref.invalidate(deletionReviewProvider);
          AnxToast.show(t.syncV2ReadError);
        }
      }
    }

    return Card(
        child: Padding(
            padding: const EdgeInsets.all(14),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(t.reviewDeletionTitle, style: theme.textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(body),
              const SizedBox(height: 8),
              Text(review.titles.join(' · '),
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: theme.colorScheme.primary)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, children: [
                FilledButton.tonal(
                    onPressed: busy ? null : () => choose(true),
                    child: Text(t.reviewKeep)),
                TextButton(
                    onPressed: busy ? null : () => choose(false),
                    child: Text(t.reviewDelete,
                        style: TextStyle(color: theme.colorScheme.error)))
              ])
            ])));
  }
}
