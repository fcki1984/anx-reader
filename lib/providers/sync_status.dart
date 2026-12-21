import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_status.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'sync_status.g.dart';

@Riverpod(keepAlive: true)
class SyncStatus extends _$SyncStatus {
  List<Book> allBooksInBookShelf = [];

  @override
  Future<SyncStatusModel> build() async {
    if (Prefs().webdavStatus && SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    final selection = SyncClientFactory.currentClient;
    var stale = false;
    void checkAccount() {
      if (!identical(selection, SyncClientFactory.currentClient)) {
        // Riverpod normally shows the previous value while refreshing. A
        // new account must not inherit the previous list of downloadable IDs.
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
    final remoteFiles = selection == null || !Prefs().webdavStatus
        ? null
        : await _listRemoteFiles(sync, () => stale);
    Set<String>? localFiles;
    if (remoteFiles != null && !stale) {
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
      // Riverpod discards the obsolete build. Do not mutate the notifier's
      // cached book list with a response for a previous account.
      throw StateError('File sync account changed');
    }
    allBooksInBookShelf = books;

    final remoteDetails = <int, SyncBookFile>{};
    final localOnly = <int>[];
    final remoteOnly = <int>[];
    final both = <int>[];
    final nonExistent = <int>[];
    for (final book in books) {
      // A failed directory request cannot prove that a cloud copy is absent.
      if (remoteFiles == null || localFiles == null) break;
      final name = syncFileName(book.filePath);
      final destination =
          switch ((localFiles.contains(name), remoteFiles.containsKey(name))) {
        (true, true) => both,
        (true, false) => localOnly,
        (false, true) => remoteOnly,
        (false, false) => nonExistent,
      };
      destination.add(book.id);
      if (!localFiles.contains(name)) {
        remoteDetails[book.id] = SyncBookFile(
          title: book.title,
          bytes: remoteFiles[name],
          comic: SyncClientBase.isComicTransfer(book.filePath),
        );
      }
    }
    return SyncStatusModel(
      directoryKnown: remoteFiles != null && localFiles != null,
      remoteDetails: remoteDetails,
      localOnly: localOnly,
      remoteOnly: remoteOnly,
      both: both,
      nonExistent: nonExistent,
      downloading: _activeBooks(sync, SyncDirection.download),
      uploading: _activeBooks(sync, SyncDirection.upload),
    );
  }

  Future<void> refresh() async {
    ref.invalidateSelf();
    await future;
  }

  Future<Map<String, int?>?> _listRemoteFiles(
    Sync sync,
    bool Function() stale,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (stale()) break;
      try {
        return {
          for (final entry in await sync.listRemoteBookFiles())
            entry.name!: entry.size,
        };
      } catch (e) {
        AnxLog.info('Could not list remote files (${e.runtimeType})');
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

  Future<int?> pathToBookId(String filePath) async {
    final path = filePath.replaceAll('\\', '/');
    if (path.endsWith('.db')) return null;
    int? find() {
      for (final book in allBooksInBookShelf) {
        final relative = book.filePath.replaceAll('\\', '/');
        if (path == relative || path.endsWith('/$relative')) return book.id;
      }
      return null;
    }

    final cached = find();
    if (cached != null) return cached;
    allBooksInBookShelf = await bookDao.selectNotDeleteBooks();
    return find();
  }
}
