import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'dart:io';

import 'package:anx_reader/widgets/book_notes/thought_review.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/bookshelf/book_sync_status_icon.dart';
import 'package:anx_reader/widgets/bookshelf/sync_diagnostics_sheet.dart';
import 'package:anx_reader/widgets/linear_proportion_bar.dart';
import 'package:anx_reader/widgets/bookshelf/sync_report_view.dart';
import 'package:anx_reader/widgets/bookshelf/reading_review.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import 'package:path/path.dart' show join;

Future<void> showSyncStatusBottomSheet(BuildContext context) async {
  final dbPath = await getAnxDataBasesPath();
  showModalBottomSheet(
    useSafeArea: true,
    context: navigatorKey.currentContext!,
    showDragHandle: true,
    isScrollControlled: true,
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
    final theme = Theme.of(context);
    final l10n = L10n.of(context);

    final int localOnlyBooks = ref.watch(syncStatusProvider).whenOrNull(
              data: (data) => data.localOnly.length,
            ) ??
        0;
    final int remoteOnlyBooks = ref.watch(syncStatusProvider).whenOrNull(
              data: (data) => data.remoteOnly.length,
            ) ??
        0;
    final int bothBooks = ref.watch(syncStatusProvider).whenOrNull(
              data: (data) => data.both.length,
            ) ??
        0;
    final int nonExistentBooks = ref.watch(syncStatusProvider).whenOrNull(
              data: (data) => data.nonExistent.length,
            ) ??
        0;
    final localDb = File(join(widget.dbPath, 'app_database.db'));

    final DateTime? lastUploadTime = Prefs().lastUploadBookDate;
    final v2 = Prefs().syncV2Enabled && Prefs().webdavStatus;
    final latest = v2 ? ref.watch(syncV2ReportProvider) : null;
    final report = latest?.valueOrNull;
    final removal = v2 ? ref.watch(deletionReviewProvider) : null;
    final pending = v2 ? ref.watch(pendingThoughtsProvider) : null;
    final reviews = pending?.valueOrNull ?? const [];
    final reading = v2 ? ref.watch(readingConflictsProvider) : null;
    final index = v2 ? tab : 0;
    final labels = [
      l10n.syncV2Recent,
      l10n.syncV2PendingTab,
      l10n.syncV2History
    ];
    void retry() => ref
        .read(syncProvider.notifier)
        .syncData(SyncDirection.both, ref, trigger: SyncTrigger.manual);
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
                  if (v2 && syncState.isSyncing)
                    _buildSyncingIndicator(syncState, theme, l10n),
                  if (index != 2 && removal?.valueOrNull != null)
                    _DeletionCard(
                        review: removal!.requireValue!,
                        busy: syncState.isSyncing,
                        retry: retry),
                  if (v2 && index != 2)
                    for (final conflict in reading?.valueOrNull ?? const [])
                      ReadingReview(conflict: conflict),
                  if (v2 && index != 2 && reviews.isNotEmpty)
                    ThoughtReviewList(reviews: reviews),
                  if (v2 &&
                      index != 2 &&
                      (removal?.hasError == true ||
                          pending?.hasError == true ||
                          reading?.hasError == true))
                    Text(l10n.syncV2ReadError),
                  if (v2 && index == 0) const IndexTaskCard(inSyncCenter: true),
                  if (index == 2)
                    const SyncHistoryView()
                  else if (latest?.hasError == true)
                    Text(l10n.syncV2ReadError)
                  else if (latest?.isLoading == true && report == null)
                    const LinearProgressIndicator()
                  else if (index == 1 &&
                      (report == null || report.success)) ...[
                    if (reviews.isEmpty &&
                        pending?.hasValue == true &&
                        reading?.valueOrNull?.isEmpty == true)
                      Padding(
                          padding: const EdgeInsets.symmetric(vertical: 24),
                          child: Text(l10n.syncV2NoPending))
                  ] else if (report != null)
                    SyncReportView(
                      report: report,
                      pendingOnly: index == 1,
                      onRetry: syncState.isSyncing ? null : retry,
                    )
                  else if (v2)
                    Text(l10n.syncV2NoHistory),
                  if (index == 0) ...[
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
                    _buildBookDistributionChart(localOnlyBooks, remoteOnlyBooks,
                        bothBooks, nonExistentBooks, theme),
                    _buildBookStats(localOnlyBooks, remoteOnlyBooks, bothBooks,
                        nonExistentBooks, theme, l10n),
                    const SizedBox(height: 10),
                    _buildNonExistentTip(theme, l10n),
                    const SizedBox(height: 30),
                    _buildActionButtons(
                        context, ref, l10n, report?.success != false),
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
        const LinearProgressIndicator(),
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
  ) {
    return Wrap(
      spacing: 12,
      runSpacing: 8,
      children: [
        OutlinedButton.icon(
          icon: const Icon(Icons.download_for_offline),
          label: Text(l10n.downloadAllBooks),
          onPressed: () {
            final remoteOnlyIds = ref
                    .read(syncStatusProvider)
                    .whenData((data) => data.remoteOnly)
                    .valueOrNull ??
                [];
            if (remoteOnlyIds.isNotEmpty) {
              ref
                  .read(syncProvider.notifier)
                  .downloadMultipleBooks(remoteOnlyIds);
            } else {
              AnxToast.show(l10n.allBooksAreDownloaded);
            }
          },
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
                ref.read(syncProvider.notifier).syncData(
                    SyncDirection.both, ref,
                    trigger: SyncTrigger.manual);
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
    final body = t.reviewDeletionBody(review.books, review.notes);
    Future<void> choose(bool keep) async {
      if (!keep) {
        final ok = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
                    title: Text(t.reviewDelete),
                    scrollable: true,
                    content: Text(body),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: Text(t.commonCancel)),
                      TextButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: Text(t.reviewDelete)),
                    ]));
        if (ok != true || !context.mounted) return;
      }
      try {
        await ref
            .read(syncProvider.notifier)
            .chooseDeletion(review, keep: keep);
        if (context.mounted) retry();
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
