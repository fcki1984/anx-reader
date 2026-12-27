import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'sync_status.g.dart';

// Visible comics and the resume card need a local answer independently of
// the account and its transfer switch, including while offline.
final localBookFileProvider = Provider.autoDispose
    .family<bool, String>((_, path) => File(path).existsSync());

@Riverpod(keepAlive: true)
class SyncStatus extends _$SyncStatus {
  List<Book> allBooksInBookShelf = [];

  @override
  Future<SyncStatusModel> build() async {
    if (Prefs().cloudSyncEnabled && SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    final selection = SyncClientFactory.currentClient;
    var stale = false;
    void checkAccount() {
      if (!identical(selection, SyncClientFactory.currentClient)) {
        if (state.hasValue) {
          state = const AsyncData(SyncStatusModel(
            directoryKnown: false,
            localOnly: [],
            remoteOnly: [],
            both: [],
            nonExistent: [],
            downloading: [],
            uploading: [],
          ));
        }
        ref.invalidateSelf();
      }
    }

    Prefs().addListener(checkAccount);
    ref.onDispose(() {
      stale = true;
      Prefs().removeListener(checkAccount);
    });
    final sync = ref.read(syncProvider.notifier);
    final books = await bookDao.selectNotDeleteBooks();
    final remoteBlobs = selection == null || !Prefs().cloudSyncEnabled
        ? null
        : await _fetchRemoteBookBlobs(sync, () => stale);

    Set<String>? localFiles;
    if (remoteBlobs != null && !stale) {
      try {
        localFiles = await getFileDir()
            .list()
            .where((entry) => entry is File)
            .map((file) => syncFileName(file.path))
            .toSet();
      } on FileSystemException catch (e) {
        AnxLog.info('Could not list local files (${e.runtimeType})');
      }
    }
    if (stale) {
      throw StateError('Cloud sync account changed');
    }
    allBooksInBookShelf = books;

    final remoteDetails = <int, SyncBookFile>{};
    final localOnly = <int>[];
    final remoteOnly = <int>[];
    final both = <int>[];
    final nonExistent = <int>[];

    for (final book in books) {
      if (remoteBlobs == null || localFiles == null) break;
      final name = syncFileName(book.filePath);
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: book.md5,
        filePath: book.filePath,
        title: book.title,
      );
      final blob = remoteBlobs[bookKey];
      final hasLocal = localFiles.contains(name);
      final hasRemote = blob != null && blob.hasFile;
      final destination = switch ((hasLocal, hasRemote)) {
        (true, true) => both,
        (true, false) => localOnly,
        (false, true) => remoteOnly,
        (false, false) => nonExistent,
      };
      destination.add(book.id);
      if (!hasLocal) {
        remoteDetails[book.id] = SyncBookFile(
          title: book.title,
          bytes: blob?.fileSizeBytes,
          comic: CloudSyncClient.isComicTransfer(book.filePath),
        );
      }
    }

    return SyncStatusModel(
      directoryKnown: remoteBlobs != null && localFiles != null,
      remoteDetails: remoteDetails,
      localOnly: localOnly,
      remoteOnly: remoteOnly,
      both: both,
      nonExistent: nonExistent,
      downloading: _activeBooks(sync, SyncDirection.download),
      uploading: _activeBooks(sync, SyncDirection.upload),
    );
  }

  // A verified local import leaves the known remote side unchanged. Avoid
  // reloading the entire remote directory for every volume in a batch.
  void recordLocalBook(Book book) {
    final current = state.asData?.value;
    if (state.isLoading) {
      ref.invalidateSelf();
      return;
    }
    if (current == null || !current.directoryKnown) return;
    final id = book.id;
    final remote = current.remoteOnly.contains(id);
    if (!remote && !current.nonExistent.contains(id)) return;
    state = AsyncData(current.copyWith(
      localOnly: remote ? current.localOnly : [...current.localOnly, id],
      both: remote ? [...current.both, id] : current.both,
      nonExistent: [...current.nonExistent]..remove(id),
      remoteOnly: [...current.remoteOnly]..remove(id),
      remoteDetails: {...current.remoteDetails}..remove(id),
    ));
  }

  Future<void> refresh() async {
    ref.invalidateSelf();
    await future;
  }

  Future<Map<String, CloudBookBlobInfo>?> _fetchRemoteBookBlobs(
    Sync sync,
    bool Function() stale,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (stale()) break;
      try {
        return await sync.listRemoteBookBlobs();
      } catch (e) {
        AnxLog.info('Could not fetch remote book blobs (${e.runtimeType})');
        if (SyncFailure.classify(e) == SyncFailure.access) break;
      }
    }
    return null;
  }

  List<int> _activeBooks(Sync sync, SyncDirection direction) => [
        for (final book in allBooksInBookShelf)
          if (sync.isFileActive(book.filePath, direction)) book.id,
      ];

  void refreshTransfers() {
    final current = state.asData?.value;
    if (state.isLoading || current == null) return;
    final sync = ref.read(syncProvider.notifier);
    state = AsyncData(current.copyWith(
      downloading: _activeBooks(sync, SyncDirection.download),
      uploading: _activeBooks(sync, SyncDirection.upload),
    ));
  }

  void addDownloading(int id) {
    final current = state.asData?.value;
    if (state.isLoading || current == null) return;
    if (current.downloading.contains(id)) return;
    state = AsyncData(current.copyWith(
      downloading: [...current.downloading, id],
    ));
  }

  void removeDownloading(int id) {
    final current = state.asData?.value;
    if (state.isLoading || current == null) return;
    state = AsyncData(current.copyWith(
      downloading: current.downloading.where((item) => item != id).toList(),
    ));
  }
}
