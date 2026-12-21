import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

Future<void> chooseDirection(WidgetRef ref) async {
  final context = ref.context;
  if (!context.mounted || !Prefs().webdavStatus) return;
  if (SyncClientFactory.currentClient == null) {
    SyncClientFactory.initializeCurrentClient();
  }
  final client = SyncClientFactory.currentClient;
  if (client == null) return;
  bool current() =>
      Prefs().webdavStatus &&
      identical(client, SyncClientFactory.currentClient);
  final t = L10n.of(context);
  final direction = await showDialog<SyncDirection>(
    context: context,
    builder: (context) => SimpleDialog(
      title: Text(t.syncV2LegacyManualTitle),
      children: [
        for (final (direction, label) in [
          (SyncDirection.upload, t.webdavUpload),
          (SyncDirection.download, t.webdavDownload),
        ])
          SimpleDialogOption(
            onPressed: () => Navigator.pop(context, direction),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text(label),
            ),
          ),
      ],
    ),
  );
  if (!context.mounted || !current() || direction == null) return;
  final upload = direction == SyncDirection.upload;
  final label = upload ? t.webdavUpload : t.webdavDownload;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(label),
      scrollable: true,
      content: Text(upload ? t.legacyUploadWarning : t.legacyDownloadWarning),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: Text(t.commonCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(label),
        ),
      ],
    ),
  );
  if (!context.mounted || confirmed != true || !current()) return;
  await ref
      .read(syncProvider.notifier)
      .syncData(direction, ref, trigger: SyncTrigger.manual);
}
