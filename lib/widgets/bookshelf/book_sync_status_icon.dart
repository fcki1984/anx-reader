import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:flutter/material.dart';

/// The same short line fits both the grid caption and a list row. Tapping the
/// icon shows the longer explanation without navigating away from the shelf.
({String label, String explanation}) bookDownloadMessage(
    L10n t, BookDownloadState download) {
  final issue = download.issue;
  if (issue != null) {
    final (label, detail) = switch (issue) {
      BookDownloadIssue.missing => (t.bookCardMissing, t.bookCardAbsent),
      BookDownloadIssue.mismatch => (
          t.bookCardMismatch,
          t.bookSyncStatusFileMismatch
        ),
      BookDownloadIssue.conversion => (
          t.bookCardMismatch,
          t.bookSyncStatusUnverifiedText
        ),
      BookDownloadIssue.changed => (t.bookCardChanged, t.syncFileConflict),
      BookDownloadIssue.network => (t.bookCardNetwork, t.syncV2ErrorNetwork),
      BookDownloadIssue.access => (t.bookCardAccess, t.syncV2ErrorAccess),
      BookDownloadIssue.storage => (t.bookCardStorage, t.syncV2ErrorStorage),
      BookDownloadIssue.server => (t.bookCardServer, t.syncV2ErrorServer),
      BookDownloadIssue.configuration => (
          t.bookCardConnection,
          t.webdavSetInfoFirst
        ),
      BookDownloadIssue.unknown => (
          t.bookSyncStatusDownloadFailed,
          t.syncV2ErrorUnknown
        ),
    };
    return (label: label, explanation: '$detail\n${t.bookCardRetry}');
  }
  final label = download.waiting
      ? t.bookCardWaiting
      : switch (download.remaining) {
          0 => t.bookCardVerifying,
          final int left => t.bookCardRemaining(indexSize(left)),
          null => t.syncBatchUnknownSize,
        };
  return (
    label: label,
    explanation: !download.waiting && download.remaining != 0
        ? '${t.commonDownloading} · $label'
        : label,
  );
}

class BookSyncStatusIcon extends StatelessWidget {
  const BookSyncStatusIcon({
    super.key,
    required this.syncStatus,
    this.iconSize = AnxUi.auxiliaryIcon,
    this.explanation,
    this.onCover = false,
    this.failed = false,
  });

  final BookSyncStatusEnum syncStatus;
  final double iconSize;
  final String? explanation;
  final bool onCover;
  final bool failed;

  static Color colorFor(BookSyncStatusEnum status, ColorScheme colors) =>
      switch (status) {
        BookSyncStatusEnum.localOnly => colors.tertiary,
        BookSyncStatusEnum.remoteOnly ||
        BookSyncStatusEnum.checking =>
          colors.onSurfaceVariant,
        BookSyncStatusEnum.nonExistent => colors.error,
        _ => colors.primary,
      };

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final glyph = switch (syncStatus) {
      BookSyncStatusEnum.localOnly => Icons.offline_pin_outlined,
      BookSyncStatusEnum.remoteOnly => Icons.cloud_outlined,
      BookSyncStatusEnum.both => Icons.cloud_done_outlined,
      BookSyncStatusEnum.nonExistent => Icons.error_outline,
      BookSyncStatusEnum.downloading => Icons.cloud_download_outlined,
      BookSyncStatusEnum.uploading => Icons.cloud_upload_outlined,
      BookSyncStatusEnum.checking => Icons.sync,
    };
    final icon = Icon(failed ? Icons.error_outline : glyph,
        color: failed ? colors.error : colorFor(syncStatus, colors),
        size: iconSize);
    // The sync center's legend already explains the non-interactive icons.
    if (explanation == null) return icon;
    return Tooltip(
      message: explanation!,
      triggerMode: TooltipTriggerMode.manual,
      preferBelow: false,
      decoration: BoxDecoration(
        color: colors.inverseSurface,
        borderRadius: BorderRadius.circular(10),
      ),
      textStyle: Theme.of(context)
          .textTheme
          .bodyMedium
          ?.copyWith(color: colors.onInverseSurface),
      constraints: const BoxConstraints(maxWidth: 288),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Builder(
        builder: (context) => IconButton(
          onPressed: () => context
              .findAncestorStateOfType<TooltipState>()
              ?.ensureTooltipVisible(),
          style: IconButton.styleFrom(
            minimumSize: const Size.square(40),
            padding: EdgeInsets.zero,
          ),
          icon: onCover
              ? DecoratedBox(
                  decoration: BoxDecoration(
                      shape: BoxShape.circle, color: colors.surface),
                  child: Padding(padding: const EdgeInsets.all(4), child: icon))
              : icon,
        ),
      ),
    );
  }
}
