import 'package:anx_reader/enums/book_sync_status.dart';
import 'package:anx_reader/utils/anx_ui.dart';
import 'package:flutter/material.dart';

class BookSyncStatusIcon extends StatelessWidget {
  const BookSyncStatusIcon({
    super.key,
    required this.syncStatus,
    this.iconSize = AnxUi.auxiliaryIcon,
  });

  final BookSyncStatusEnum syncStatus;
  final double iconSize;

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
    final icon = switch (syncStatus) {
      BookSyncStatusEnum.localOnly => Icons.cloud_off_outlined,
      BookSyncStatusEnum.remoteOnly => Icons.cloud_outlined,
      BookSyncStatusEnum.both => Icons.cloud_done_outlined,
      BookSyncStatusEnum.nonExistent => Icons.error_outline,
      BookSyncStatusEnum.downloading => Icons.cloud_download_outlined,
      BookSyncStatusEnum.uploading => Icons.cloud_upload_outlined,
      BookSyncStatusEnum.checking => Icons.sync,
    };
    return Icon(icon,
        color: colorFor(syncStatus, Theme.of(context).colorScheme),
        size: iconSize);
  }
}
