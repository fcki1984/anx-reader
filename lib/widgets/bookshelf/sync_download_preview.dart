import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/book_storage.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

final availableBookBytesProvider =
    FutureProvider.autoDispose<int?>((ref) => availableBookBytes());

class BookDownloadPreview {
  BookDownloadPreview(this.files, this.allowComics) {
    for (final id in files.remoteOnly) {
      final file = files.remoteDetails[id];
      if (!allowComics && file?.comic == true) {
        skippedComics.add(id);
        continue;
      }
      ready.add(id);
      final size = file?.bytes;
      if (size == null || size <= 0) {
        unknown++;
      } else {
        bytes += size;
      }
    }
  }

  final SyncStatusModel files;
  final bool allowComics;
  final ready = <int>[];
  final skippedComics = <int>[];
  int bytes = 0;
  int unknown = 0;
}

Future<void> previewBookDownloads(
    BuildContext context, WidgetRef ref, BookDownloadPreview preview) async {
  final scope = Prefs().syncAccountScope;
  final client = SyncClientFactory.currentClient;
  bool current(AsyncValue<SyncStatusModel> state, bool revoked) =>
      !revoked &&
      client != null &&
      !state.isLoading &&
      identical(preview.files, state.asData?.value) &&
      Prefs().cloudSyncEnabled &&
      Prefs().syncAccountScope == scope &&
      identical(client, SyncClientFactory.currentClient) &&
      Prefs().syncComicFiles == preview.allowComics;
  if (!current(
      ref.read(syncStatusProvider), ref.read(cloudAuthRevokedProvider))) {
    return;
  }
  ref.invalidate(availableBookBytesProvider);
  final ok = await showDialog<bool>(
      context: context,
      builder: (context) => Consumer(builder: (context, ref, _) {
            final t = L10n.of(context);
            final status = ref.watch(syncStatusProvider);
            final capacity = ref.watch(availableBookBytesProvider);
            final revoked = ref.watch(cloudAuthRevokedProvider);
            final free = capacity.asData?.value;
            final full = free != null && (free <= 0 || free < preview.bytes);
            final busy = ref.watch(syncProvider.select((s) => s.isSyncing));
            return ListenableBuilder(
                listenable: Listenable.merge(
                    [Prefs(), LibraryWorkspace.restartRequired]),
                builder: (context, _) {
                  final valid = current(status, revoked);
                  return AlertDialog(
                    title: Text(t.downloadAllBooks),
                    scrollable: true,
                    content: !valid
                        ? Text(t.syncBatchChanged)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text([
                                t.syncBatchSize,
                                if (preview.unknown < preview.ready.length)
                                  indexSize(preview.bytes),
                                if (preview.unknown > 0)
                                  '${t.syncBatchUnknownSize} · ${t.bookSyncStatusBooksCount(preview.unknown)}',
                              ].join(' · ')),
                              if (capacity.isLoading)
                                const LinearProgressIndicator()
                              else
                                Text(free == null
                                    ? t.syncBatchUnknownSpace
                                    : '${t.syncBatchFree} · ${indexSize(free)}'),
                              if (full)
                                Text(t.syncBatchFull,
                                    style: TextStyle(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .error))
                              else if (!capacity.isLoading &&
                                  (free == null || preview.unknown > 0))
                                Text(t.syncBatchCaution),
                              _BookList(
                                  preview, t.syncBatchReady, preview.ready),
                              if (preview.skippedComics.isNotEmpty)
                                _BookList(preview, t.syncBatchSkippedComics,
                                    preview.skippedComics),
                              if (preview.files.nonExistent.isNotEmpty)
                                _BookList(preview, t.syncBatchSkippedMissing,
                                    preview.files.nonExistent),
                              if (preview.files.localOnly.isNotEmpty ||
                                  preview.files.both.isNotEmpty)
                                Text(
                                    '${t.syncBatchSkippedLocal} · ${t.bookSyncStatusBooksCount(preview.files.localOnly.length + preview.files.both.length)}'),
                            ],
                          ),
                    actions: [
                      TextButton(
                          onPressed: () => Navigator.pop(context, false),
                          child: Text(t.commonCancel)),
                      if (valid)
                        FilledButton(
                            onPressed: busy || capacity.isLoading || full
                                ? null
                                : () => Navigator.pop(context, true),
                            child: Text(t.commonDownload)),
                    ],
                  );
                });
          }));
  if (ok == true &&
      context.mounted &&
      current(
          ref.read(syncStatusProvider), ref.read(cloudAuthRevokedProvider)) &&
      !ref.read(syncProvider).isSyncing) {
    await ref.read(syncProvider.notifier).downloadMultipleBooks(preview.ready);
  }
}

class _BookList extends StatelessWidget {
  const _BookList(this.preview, this.title, this.ids);
  final BookDownloadPreview preview;
  final String title;
  final List<int> ids;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      title: Text('$title · ${t.bookSyncStatusBooksCount(ids.length)}'),
      children: [
        SizedBox(
          width: double.maxFinite,
          height: ids.length.clamp(1, 4) * 56.0,
          child: ListView.builder(
              primary: false,
              itemCount: ids.length,
              itemBuilder: (_, i) {
                final id = ids[i];
                final file = preview.files.remoteDetails[id];
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(file?.title ?? '#$id'),
                );
              }),
        )
      ],
    );
  }
}
