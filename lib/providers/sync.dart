import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'dart:async';
import 'dart:io' as io;
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_engine.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:path/path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/notes/notes_json.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'sync.g.dart';

final syncV2ReportProvider = FutureProvider<SyncV2Report?>((ref) {
  return SyncV2Report.load(Sync()._metaStore);
});

final deletionReviewProvider =
    FutureProvider.autoDispose<DeletionReview?>((ref) {
  ref.watch(syncV2ReportProvider);
  return DeletionReview.load(Sync()._metaStore);
});

final readingConflictsProvider =
    FutureProvider.autoDispose<List<ReadingConflict>>((ref) {
  ref.watch(syncV2ReportProvider);
  return ReadingDataSync(Sync()._metaStore).pending();
});

final providerSyncCountsProvider =
    FutureProvider.autoDispose<ProviderSyncCounts?>((ref) {
  ref.watch(syncV2ReportProvider);
  return ProviderSettingsSync.lastCounts(Sync()._metaStore);
});

final syncV2HistoryProvider = FutureProvider.autoDispose<List<SyncV2Report>>(
  (ref) => SyncV2Report.history(Sync()._metaStore),
);

@Riverpod(keepAlive: true)
class Sync extends _$Sync {
  static final Sync _instance = Sync._internal();

  factory Sync() {
    return _instance;
  }

  Sync._internal();

  // Flag to prevent multiple sync direction dialogs
  bool _isShowingDirectionDialog = false;

  // Sync v2 metadata store & runtime diagnostics
  SyncMetaStore _metaStore = SyncMetaStore();
  DateTime? _lastAutoV2SyncAt;
  String? _lastFileSyncScope;
  String? _lastSyncError;
  SyncV2RunResult? _lastSyncV2Result;

  String? get lastSyncError => _lastSyncError;
  SyncV2RunResult? get lastSyncV2Result => _lastSyncV2Result;

  // Direction-preserving queue for sync requests arriving while a sync or
  // standalone file transfer is active (never rewrites manual direction).
  final SyncRequestQueue _syncQueue = SyncRequestQueue();
  WidgetRef? _pendingFollowUpRef;
  bool _syncInFlight = false;
  int _activeStandaloneFileTransfers = 0;
  Completer<void>? _idleCompleter;
  DbWritePrecondition? _lastDeterminedDbPrecondition;

  @visibleForTesting
  Future<SyncDirection?> Function(io.File localDb, RemoteFile remoteDb)?
      testDirectionConflictHandler;

  @visibleForTesting
  Future<void> Function()? testSyncAbortedHandler;

  @visibleForTesting
  Future<void> closeSyncV2StoreForTesting() async {
    await _metaStore.close();
    _metaStore = SyncMetaStore();
  }

  @visibleForTesting
  void resetSyncCoordinationForTesting() {
    _syncQueue.clear();
    _pendingFollowUpRef = null;
    _syncInFlight = false;
    _activeStandaloneFileTransfers = 0;
    _lastDeterminedDbPrecondition = null;
    _lastAutoV2SyncAt = null;
    _lastFileSyncScope = null;
    _lastSyncError = null;
    _lastSyncV2Result = null;
    testDirectionConflictHandler = null;
    testSyncAbortedHandler = null;
    if (_idleCompleter != null && !_idleCompleter!.isCompleted) {
      _idleCompleter!.complete();
    }
    _idleCompleter = null;
  }

  static String? _normalizeEtag(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  static bool _etagsEqual(String? a, String? b) {
    final normA = SyncClientBase.normalizeEtag(a);
    final normB = SyncClientBase.normalizeEtag(b);
    return normA != null && normB != null && normA == normB;
  }

  Future<List<SyncKnownDeviceInfo>> listKnownDevices() async {
    return _metaStore.listKnownDevices();
  }

  Future<List<SyncDiagnosticEntry>> listSyncLogs({int limit = 50}) async {
    return _metaStore.listLogs(limit: limit);
  }

  Future<String> getLocalDeviceId() async {
    return _metaStore.getOrCreateDeviceId();
  }

  Future<String> getLocalDeviceName() async {
    return _metaStore.getOrCreateDeviceName();
  }

  Future<void> setLocalDeviceName(String name) async {
    await _metaStore.setDeviceName(name);
  }

  Future<void> chooseDeletion(DeletionReview review,
      {required bool keep}) async {
    await review.choose(_metaStore, keep: keep);
    ref.invalidate(deletionReviewProvider);
  }

  Future<void> restoreLibrary(Future<void> Function() restore) async {
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      throw StateError(L10n.of(navigatorKey.currentContext!).restoreBusy);
    }
    _syncInFlight = true;
    try {
      // Mark before swapping so even a process restart can't turn absent
      // rows into deletions. The database directory retains this device's store.
      await DatabaseSyncManager.retainBeforeRestore();
      final previous = await _metaStore.getKv('library_restored');
      await _metaStore.setKv('library_restored', '1');
      try {
        await _metaStore.close();
        await restore();
      } catch (_) {
        await _metaStore.setKv('library_restored', previous);
        rethrow;
      }
      SyncDirtyTracker.instance.markCoreDirty();
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> chooseReadingVersion(
      ReadingConflict conflict, String? chosen) async {
    await ReadingDataSync(_metaStore).resolve(conflict, chosen);
    ref.invalidate(readingConflictsProvider);
    SyncDirtyTracker.instance.markCoreDirty(scheduleDebouncedSync: true);
  }

  Future<void> clearSyncV2History() async {
    await _metaStore.clearReportHistory();
    ref.invalidate(syncV2HistoryProvider);
  }

  Future<void> resetSyncV2Metadata() async {
    await _metaStore.resetSyncState();
    ref.invalidate(syncV2ReportProvider);
    ref.invalidate(syncV2HistoryProvider);
    _lastAutoV2SyncAt = null;
    _lastFileSyncScope = null;
    _lastSyncError = null;
    _lastSyncV2Result = null;
    SyncDirtyTracker.instance.markCoreDirty();
  }

  Future<ProgressJumpNotice?> takeProgressNoticeForBook(Book book) async {
    final key = SyncKeyBuilder.bookKey(
      fileMd5: book.md5,
      filePath: book.filePath,
      title: book.title,
    );
    return _metaStore.takeProgressNotice(key);
  }

  Future<void> forceCalibreBridgeRescan(WidgetRef? ref) async {
    await _syncWithV2(
      ref,
      trigger: SyncTrigger.manual,
      forceCalibreRead: true,
      forceFileSync: true,
    );
  }

  /// Returns `true` ONLY when [remoteDb] is affirmatively verified via WebDAV
  /// ETag (and consistent timestamp) to be the exact remote snapshot we last
  /// synced. If ETag differs or is missing/unverifiable, returns `false` so we
  /// preserve conflict confirmation rather than blindly overwriting remote.
  bool _isConfirmedSameRemoteVersion(RemoteFile remoteDb) {
    final savedEtag = _normalizeEtag(Prefs().lastUploadBookEtag);
    final remoteEtag = _normalizeEtag(remoteDb.eTag);
    if (savedEtag == null || remoteEtag == null) {
      return false;
    }
    if (!_etagsEqual(savedEtag, remoteEtag)) {
      return false;
    }
    final savedDate = Prefs().lastUploadBookDate;
    final remoteDate = remoteDb.mTime;
    if (savedDate != null &&
        remoteDate != null &&
        savedDate.difference(remoteDate).inSeconds.abs() > 5) {
      return false;
    }
    return true;
  }

  /// Returns `true` when [remoteDb] has a confirmed different ETag or falls
  /// outside the 5-second window from our last synced remote timestamp.
  bool _isRemoteChangedOrUnknown(RemoteFile remoteDb) {
    final savedEtag = _normalizeEtag(Prefs().lastUploadBookEtag);
    final remoteEtag = _normalizeEtag(remoteDb.eTag);
    if (savedEtag != null && remoteEtag != null) {
      return !_etagsEqual(savedEtag, remoteEtag);
    }
    final savedDate = Prefs().lastUploadBookDate;
    final remoteDate = remoteDb.mTime;
    if (savedDate == null || remoteDate == null) {
      return true;
    }
    return savedDate.difference(remoteDate).inSeconds.abs() > 5;
  }

  @visibleForTesting
  Future<void> waitUntilSyncQueueIdleForTesting() async {
    while (_syncInFlight ||
        _activeStandaloneFileTransfers > 0 ||
        _syncQueue.isNotEmpty) {
      _idleCompleter ??= Completer<void>();
      await _idleCompleter!.future;
    }
  }

  void _notifyIdleIfDone() {
    if (!_syncInFlight &&
        _activeStandaloneFileTransfers == 0 &&
        _syncQueue.isEmpty &&
        _idleCompleter != null &&
        !_idleCompleter!.isCompleted) {
      final c = _idleCompleter!;
      _idleCompleter = null;
      c.complete();
    }
  }

  void _drainNextQueuedSyncIfIdle() {
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      return;
    }
    final next = _syncQueue.takeNext();
    if (next == null) {
      _notifyIdleIfDone();
      return;
    }
    final followUpRef = _pendingFollowUpRef;
    if (_syncQueue.isEmpty) {
      _pendingFollowUpRef = null;
    }
    AnxLog.info(
      'Sync: running queued sync (${next.direction}, ${next.trigger})',
    );
    unawaited(
      syncData(
        next.direction,
        followUpRef,
        trigger: next.trigger,
      ),
    );
  }

  @override
  SyncStateModel build() {
    return const SyncStateModel(
      direction: SyncDirection.both,
      isSyncing: false,
      total: 0,
      count: 0,
      fileName: '',
    );
  }

  void changeState(SyncStateModel s) {
    state = s;
  }

  SyncClientBase? get _syncClient {
    if (SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    return SyncClientFactory.currentClient;
  }

  Future<void> init() async {
    final client = _syncClient;
    if (client == null) {
      AnxLog.severe('No sync client configured');
      return;
    }

    AnxLog.info('${client.protocolName}: init');
  }

  Future<void> _createAnxDir() async {
    final client = _syncClient;
    if (client == null) return;

    if (!await client.isExist('/anx/data/file')) {
      await client.mkdirAll('anx/data/file');
      await client.mkdirAll('anx/data/cover');
    }
  }

  Future<bool> shouldSync() async {
    if (!Prefs().webdavStatus) {
      return false;
    }

    if (Prefs().onlySyncWhenWifi &&
        !(await Connectivity().checkConnectivity())
            .contains(ConnectivityResult.wifi)) {
      if (Prefs().syncCompletedToast) {
        AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavOnlyWifi);
      }
      return false;
    }

    return true;
  }

  Future<int> _nonDeletedBookCount() async {
    final books = await bookDao.selectNotDeleteBooks();
    return books.length;
  }

  Future<bool> _rejectEmptyLibraryUploadIfNeeded() async {
    final count = await _nonDeletedBookCount();
    if (!shouldRejectEmptyLibraryUpload(
      nonDeletedBookCount: count,
      isUploadDirection: true,
    )) {
      return false;
    }
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      AnxToast.show(L10n.of(context).syncEmptyLibraryUploadRejected);
    } else {
      AnxLog.info('Rejected upload: local library has no non-deleted books');
    }
    return true;
  }

  Future<SyncDirection?> determineSyncDirection(
    SyncDirection requestedDirection, {
    bool hasKnownLocalChanges = false,
    SyncTrigger trigger = SyncTrigger.auto,
  }) async {
    final client = _syncClient;
    if (client == null) return null;

    String remoteDbFileName = 'database$currentDbVersion.db';

    // Check for version mismatch
    List<RemoteFile> remoteFiles = [];
    try {
      remoteFiles = await client.safeReadDir('/anx');
    } catch (e) {
      await _createAnxDir();
      remoteFiles = await client.safeReadDir('/anx');
    }

    for (var file in remoteFiles) {
      if (file.name != null &&
          file.name!.startsWith('database') &&
          file.name!.endsWith('.db')) {
        String versionStr =
            file.name!.replaceAll('database', '').replaceAll('.db', '');
        int version = int.tryParse(versionStr) ?? 0;
        if (version > currentDbVersion) {
          await _showDatabaseVersionMismatchDialog(version);
          return null;
        }
      }
    }

    _lastDeterminedDbPrecondition = null;
    final RemoteFile? remoteDb;
    try {
      remoteDb = await client.readProps('anx/$remoteDbFileName');
    } catch (e, s) {
      AnxLog.severe(
        'Sync aborted: failed to read remote DB props (not 404); preserving local pending progress: $e\n$s',
      );
      return null;
    }
    final databasePath = await getAnxDataBasesPath();
    final localDbPath = join(databasePath, 'app_database.db');
    io.File localDb = io.File(localDbPath);

    // Use getLatestModTime to include WAL file modification time
    final localDbTime = DBHelper.getLatestModTime(localDbPath);
    AnxLog.info(
      'localDbTime: $localDbTime, remoteDbTime: ${remoteDb?.mTime}, remoteEtag: ${remoteDb?.eTag}',
    );

    if (remoteDb == null) {
      // Preserve explicit download requests instead of silently flipping to upload.
      if (requestedDirection == SyncDirection.download) {
        _lastDeterminedDbPrecondition =
            const DbWritePrecondition(expectAbsent: true);
        return SyncDirection.download;
      }
      if (await _rejectEmptyLibraryUploadIfNeeded()) {
        return null;
      }
      _lastDeterminedDbPrecondition =
          const DbWritePrecondition(expectAbsent: true);
      return SyncDirection.upload;
    }

    _lastDeterminedDbPrecondition = DbWritePrecondition(
      expectedEtag: _normalizeEtag(remoteDb.eTag),
      expectAbsent: false,
      remoteFile: remoteDb,
    );

    final remoteChangedOrUnknown = _isRemoteChangedOrUnknown(remoteDb);
    final confirmedSameRemote = _isConfirmedSameRemoteVersion(remoteDb);

    // Less than 5s difference: skip ONLY when there are no known unuploaded
    // local PDF commits, remote ETag/version has not changed, and the user did
    // not explicitly request download.
    if (remoteDb.mTime != null &&
        localDbTime.difference(remoteDb.mTime!).inSeconds.abs() < 5 &&
        !hasKnownLocalChanges &&
        !remoteChangedOrUnknown &&
        requestedDirection != SyncDirection.download) {
      return null;
    }

    if (requestedDirection == SyncDirection.both) {
      // When local PDF progress is pending, require confirmed identical remote
      // ETag before auto-proceeding; if remote changed (even within 5s) or is
      // unverifiable, fall back to the conflict confirmation dialog.
      if (hasKnownLocalChanges
          ? !confirmedSameRemote
          : remoteChangedOrUnknown) {
        return await _showSyncDirectionDialog(localDb, remoteDb);
      }
    }

    if (requestedDirection == SyncDirection.upload) {
      // For automatic uploads with pending local PDF progress, never overwrite
      // a remote snapshot whose ETag changed (e.g. another device uploaded
      // within 5s) or cannot be confirmed; prompt conflict resolution instead.
      if (trigger == SyncTrigger.auto &&
          hasKnownLocalChanges &&
          !confirmedSameRemote) {
        return await _showSyncDirectionDialog(localDb, remoteDb);
      }
      if (await _rejectEmptyLibraryUploadIfNeeded()) {
        return null;
      }
    }
    return requestedDirection;
  }

  Future<SyncDirection?> _showSyncDirectionDialog(
      io.File localDb, RemoteFile remoteDb) async {
    if (testDirectionConflictHandler != null) {
      return await testDirectionConflictHandler!(localDb, remoteDb);
    }
    // Prevent multiple dialogs from showing simultaneously
    if (_isShowingDirectionDialog) {
      AnxLog.info('Sync direction dialog already showing, skipping');
      return null;
    }

    _isShowingDirectionDialog = true;
    try {
      return await showDialog<SyncDirection>(
        context: navigatorKey.currentContext!,
        barrierDismissible: false, // Prevent dismissing by tapping outside
        builder: (context) => AlertDialog(
          title: Text(L10n.of(context).commonAttention),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(L10n.of(context).webdavSyncDirection),
              SizedBox(height: 10),
              Text(
                  '${L10n.of(context).bookSyncStatusLocalUpdateTime} ${localDb.lastModifiedSync()}'),
              Text(
                  '${L10n.of(context).syncRemoteDataUpdateTime} ${remoteDb.mTime}'),
            ],
          ),
          actionsOverflowDirection: VerticalDirection.up,
          actionsOverflowAlignment: OverflowBarAlignment.center,
          actionsOverflowButtonSpacing: 10,
          actions: [
            TextButton(
              onPressed: () {
                Navigator.of(context).pop(SyncDirection.upload);
              },
              child: Text(L10n.of(context).webdavUpload),
            ),
            FilledButton(
              onPressed: () {
                Navigator.of(context).pop(SyncDirection.download);
              },
              child: Text(L10n.of(context).webdavDownload),
            ),
          ],
        ),
      );
    } finally {
      _isShowingDirectionDialog = false;
    }
  }

  Future<void> _showDatabaseVersionMismatchDialog(int remoteVersion) async {
    await SmartDialog.show(
      clickMaskDismiss: false,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).webdavSyncAborted),
        content: Text(
            L10n.of(context).syncMismatchTip(currentDbVersion, remoteVersion)),
        actions: [
          TextButton(
            onPressed: () {
              SmartDialog.dismiss();
            },
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }

  Future<void> syncData(
    SyncDirection direction,
    WidgetRef? ref, {
    SyncTrigger trigger = SyncTrigger.auto,
  }) async {
    final client = _syncClient;
    if (client == null) {
      AnxLog.info('No sync client configured');
      return;
    }

    if (trigger == SyncTrigger.auto && !Prefs().autoSync) {
      return;
    }

    // If a database sync OR standalone single-file transfer is running, queue
    // this request without mutating manual sync directions. The active sync or
    // standalone transfer will drain the queue on completion.
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      _syncQueue.enqueue(
        direction,
        trigger,
        enqueuedAtRevision:
            PdfPersistenceCoordinator.instance.committedLocalRevision,
      );
      if (ref != null) {
        _pendingFollowUpRef = ref;
      }
      AnxLog.info(
        'Sync busy (sync=$_syncInFlight, fileTransfers=$_activeStandaloneFileTransfers), queued ($direction, $trigger)',
      );
      return;
    }

    _syncInFlight = true;
    try {
      // Route through zero-dialog Per-Device Sync v2 (Option A+) when enabled,
      // except for explicit manual force-upload/force-download recovery actions.
      final useV2 = Prefs().syncV2Enabled &&
          (trigger == SyncTrigger.auto || direction == SyncDirection.both);
      if (useV2) {
        await _runSyncV2Locked(
          client: client,
          trigger: trigger,
          forceCalibreRead: false,
          forceFileSync: trigger == SyncTrigger.manual,
        );
        return;
      }

      // Flush active/pending PDF local SQLite commits BEFORE reading DB state
      // (skip blocking explicit manual downloads so user can always pull remote).
      if (direction != SyncDirection.download) {
        final pdfFlushed =
            await PdfPersistenceCoordinator.instance.flushBeforeSync();
        if (!pdfFlushed) {
          AnxLog.warning(
            'Sync paused: pending PDF local DB write failed; retained for retry',
          );
          return;
        }
      }

      if (!(await shouldSync())) {
        return;
      }

      // Test ping and initialize
      try {
        await client.ping();
        await _createAnxDir();
      } catch (e) {
        AnxLog.severe('Sync connection failed, ping failed2\n${e.toString()}');
        return;
      }

      AnxLog.info('Sync ping success');

      // Determine sync direction (preserving known unuploaded local PDF commits
      // across the 5-second timestamp dedup while enforcing ETag conflict checks).
      SyncDirection? finalDirection = await determineSyncDirection(
        direction,
        hasKnownLocalChanges:
            PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit,
        trigger: trigger,
      );
      if (finalDirection == null) {
        return; // User cancelled, error reading props, or no sync needed
      }
      final verifiedPrecondition = _lastDeterminedDbPrecondition;
      _lastDeterminedDbPrecondition = null;

      // Re-flush right before snapshotting SQLite in case active PDF advanced
      // during network ping / direction check.
      if (finalDirection != SyncDirection.download) {
        final flushedBeforeDb =
            await PdfPersistenceCoordinator.instance.flushBeforeSync();
        if (!flushedBeforeDb) {
          AnxLog.warning(
            'Sync paused before DB snapshot: pending PDF write failed; retained for retry',
          );
          return;
        }
      }

      changeState(state.copyWith(isSyncing: true));

      if (Prefs().syncCompletedToast) {
        AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavSyncing);
      }

      try {
        final dbSynced = await syncDatabase(
          finalDirection,
          verifiedPrecondition: verifiedPrecondition,
        );
        if (!dbSynced) {
          return;
        }

        if (await isCurrentEmpty()) {
          await _showSyncAbortedDialog();
          return;
        }

        if (Prefs().syncCompletedToast) {
          AnxToast.show(
              L10n.of(navigatorKey.currentContext!).webdavSyncingFiles);
        }

        await syncFiles();

        imageCache.clear();
        imageCache.clearLiveImages();

        try {
          ref?.read(bookListProvider.notifier).refresh();
          ref?.read(groupDaoProvider.notifier).refresh();
        } catch (e) {
          AnxLog.info('Failed to refresh book list: $e');
        }

        // Backup cleanup is now handled by DatabaseSyncManager

        if (Prefs().syncCompletedToast) {
          AnxToast.show(
              L10n.of(navigatorKey.currentContext!).webdavSyncComplete);
        }
      } catch (e, s) {
        if (e is DioException && e.type == DioExceptionType.connectionError) {
          AnxToast.show('Sync connection failed, check your network');
          AnxLog.severe('Sync connection failed, connection error\n$e, $s');
        } else {
          AnxToast.show('Sync failed\n$e');
          AnxLog.severe('Sync failed\n$e, $s');
        }
      } finally {
        changeState(state.copyWith(isSyncing: false));
      }
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> _syncWithV2(
    WidgetRef? ref, {
    required SyncTrigger trigger,
    bool forceCalibreRead = false,
    bool forceFileSync = false,
  }) async {
    final client = _syncClient;
    if (client == null) return;
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      _syncQueue.enqueue(
        SyncDirection.both,
        trigger,
        enqueuedAtRevision:
            PdfPersistenceCoordinator.instance.committedLocalRevision,
      );
      if (ref != null) {
        _pendingFollowUpRef = ref;
      }
      return;
    }
    _syncInFlight = true;
    try {
      await _runSyncV2Locked(
        client: client,
        trigger: trigger,
        forceCalibreRead: forceCalibreRead,
        forceFileSync: forceFileSync,
      );
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  /// Fast-channel + conditional slow-channel Sync v2 execution.
  /// NEVER opens blocking modal dialogs during automatic sync.
  Future<void> _runSyncV2Locked({
    required SyncClientBase client,
    required SyncTrigger trigger,
    required bool forceCalibreRead,
    required bool forceFileSync,
  }) async {
    final pdfFlushed =
        await PdfPersistenceCoordinator.instance.flushBeforeSync();
    if (!pdfFlushed) {
      AnxLog.warning(
        'SyncV2: paused because pending PDF local write failed; retained for retry',
      );
      return;
    }

    if (!(await shouldSync())) {
      return;
    }

    // Auto-sync cooldown: skip redundant remote polling within 20s when nothing
    // changed locally.
    // A cached metadata-only run must not suppress the first opted-in upload.
    final fileScope = Prefs().comicFileSyncScope ?? '';
    final hasLocalWork =
        (_lastFileSyncScope != null && _lastFileSyncScope != fileScope) ||
            SyncDirtyTracker.instance.hasUnsyncedChanges ||
            PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit;
    if (trigger == SyncTrigger.auto &&
        !forceCalibreRead &&
        !hasLocalWork &&
        _lastAutoV2SyncAt != null &&
        DateTime.now().difference(_lastAutoV2SyncAt!) <
            const Duration(seconds: 20)) {
      return;
    }

    final snapshotPdfRev =
        PdfPersistenceCoordinator.instance.committedLocalRevision;
    final snapshotDirtyRev = SyncDirtyTracker.instance.localRevision;

    changeState(state.copyWith(
      direction: SyncDirection.both,
      isSyncing: true,
      fileName: 'Sync v2',
      count: 0,
      total: 0,
    ));

    final shouldToast =
        trigger == SyncTrigger.manual && Prefs().syncCompletedToast;
    if (shouldToast && navigatorKey.currentContext != null) {
      AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavSyncing);
    }

    final options = SyncV2Options(
      enableCalibreBridge: Prefs().syncCalibreBridgeEnabled,
      syncAiHistory: Prefs().syncAiHistory,
      readingData: ReadingData.enabled,
      readingAccount: ReadingData.account,
      syncGeneralSettings: Prefs().syncGeneralSettings,
      syncAiApiKeys: Prefs().syncAiApiKeys,
      syncAppearanceSettings: Prefs().syncAppearanceSettings,
      forceCalibreRead: forceCalibreRead,
    );

    final modules = options.initialStatuses();
    final errors = <SyncV2Module, SyncFailure>{};
    final uploaded = <SyncV2Module>{};
    final applied = <SyncV2Module>{};
    _lastSyncV2Result = null;
    _lastSyncError = null;
    SyncV2Report? previous;
    VectorSummary? vectors;
    const vectorModule = SyncV2Module.vectors;
    modules[vectorModule] =
        VectorSettings.enabled ? SyncV2Status.skipped : SyncV2Status.disabled;
    try {
      previous = await SyncV2Report.load(_metaStore);
      await client.ping();
      await _createAnxDir();

      final localDb = await DBHelper().database;
      final engine = SyncV2Engine(
        metaStore: _metaStore,
        applyLocalPrefsEntries: (entries) async {
          await Prefs().applyPrefsBackupMap(entries);
          if (entries.keys.any((key) =>
              key == 'aiProviders' ||
              key == 'selectedAiService' ||
              key.startsWith(aiDefaultModelPrefix) ||
              key.startsWith('aiRoute_') ||
              key.startsWith('aiConfig_') ||
              key == 'aiTranslateProviderId' ||
              key == 'aiVisionProviderId')) {
            ref.invalidate(aiProvidersProvider);
          }
        },
      );
      final result = await engine.runMetadataSync(
        client: client,
        localDb: localDb,
        options: options,
      );
      _lastSyncV2Result = result;
      _lastSyncError = result.errorMessage;
      modules.addAll(result.report.modules);
      errors.addAll(result.report.errors);
      uploaded.addAll(result.report.uploaded);
      applied.addAll(result.report.applied);

      // Peers can discover the new snapshot only after manifest publication.
      if (result.report.published) {
        _lastAutoV2SyncAt = DateTime.now();
        Prefs().lastUploadBookDate = _lastAutoV2SyncAt;
        PdfPersistenceCoordinator.instance
            .markLocalCommitUploaded(snapshotPdfRev);
        SyncDirtyTracker.instance.markSyncedUpTo(
          snapshotDirtyRev,
          clearAiHistory:
              modules[SyncV2Module.aiHistory] == SyncV2Status.completed,
          clearSettings:
              modules[SyncV2Module.settings] == SyncV2Status.completed,
        );
      }

      // Local changes remain valid if a later upload failed.
      if (result.localDbUpdated) {
        bookNoteDao.notifySynced();
        imageCache.clear();
        imageCache.clearLiveImages();
        try {
          if (ref.exists(bookListProvider)) {
            await ref.read(bookListProvider.notifier).refresh();
          }
          if (ref.exists(groupDaoProvider)) {
            await ref.read(groupDaoProvider.notifier).refresh();
          }
        } catch (e) {
          AnxLog.info('SyncV2: failed to refresh bookshelf providers: $e');
        }
      }
      if (options.syncAiHistory && ref.exists(aiHistoryProvider)) {
        try {
          await ref.read(aiHistoryProvider.notifier).refresh();
        } catch (_) {}
      }

      final shouldSyncBinaries = forceFileSync ||
          _lastFileSyncScope != fileScope ||
          previous?.modules[SyncV2Module.files] == SyncV2Status.failed ||
          result.localDbUpdated ||
          result.calibreBridgeImported > 0 ||
          result.remoteStateUploaded;
      if (result.report.published &&
          shouldSyncBinaries &&
          !(await isCurrentEmpty())) {
        await syncFiles(
          onUpload: () => uploaded.add(SyncV2Module.files),
          onDownload: () => applied.add(SyncV2Module.files),
        );
        _lastFileSyncScope = fileScope;
        modules[SyncV2Module.files] = SyncV2Status.completed;
      }
      // Optional, independently recoverable cache. Never mark the library
      // or file sync as failed if the local encoder or its transfer fails.
      if (result.report.published && VectorSettings.enabled) {
        try {
          final jobs = VectorJobs.instance;
          vectors =
              await jobs.sync(VectorCloud(client), await selectedLocalModel());
          if (vectors != null) {
            if (vectors.sent > 0) uploaded.add(vectorModule);
            if (vectors.received > 0) applied.add(vectorModule);
            if (vectors.failed > 0) {
              modules[vectorModule] = SyncV2Status.failed;
              errors[vectorModule] = jobs.error ?? SyncFailure.unknown;
            } else if (!vectors.blocked && !vectors.paused) {
              modules[vectorModule] = SyncV2Status.completed;
            }
          }
        } catch (e) {
          modules[vectorModule] = SyncV2Status.failed;
          errors[vectorModule] = SyncFailure.classify(e);
        }
      }
    } catch (e) {
      final failedModule =
          _lastSyncV2Result == null ? SyncV2Module.library : SyncV2Module.files;
      modules[failedModule] = SyncV2Status.failed;
      errors[failedModule] = SyncFailure.classify(e);
      _lastSyncError = e.toString();
      final summary = 'Sync v2 ${failedModule.name} failed (${e.runtimeType})';
      AnxLog.warning(summary);
      await _metaStore.appendLog(level: 'error', summary: summary);
    } finally {
      try {
        // A failed connection must not drop unfinished work from the last run.
        for (final module
            in previous?.failedModules ?? const <SyncV2Module>{}) {
          if (modules[module] == SyncV2Status.skipped &&
              modules[SyncV2Module.manifest] != SyncV2Status.completed) {
            modules[module] = SyncV2Status.failed;
            errors[module] = previous?.errors[module] ?? SyncFailure.unknown;
          }
        }
        final result = _lastSyncV2Result;
        final report = SyncV2Report(
          completedAt: DateTime.now(),
          modules: modules,
          trigger: trigger,
          uploaded: uploaded,
          applied: applied,
          errors: errors,
          vectors: vectors,
          changes: result?.report.changes ?? const [],
          booksMerged: result?.booksMerged ?? 0,
          notesMerged: result?.notesMerged ?? 0,
          readingTimeCellsUpdated: result?.readingTimeCellsUpdated ?? 0,
          remoteStateUploaded: result?.remoteStateUploaded ?? false,
        );
        _lastSyncV2Result = result?.withFinalReport(report, _lastSyncError);
        await report.save(_metaStore);
        ref.invalidate(syncV2ReportProvider);
        ref.invalidate(syncV2HistoryProvider);
        if (shouldToast && navigatorKey.currentContext != null) {
          final l10n = L10n.of(navigatorKey.currentContext!);
          AnxToast.show(report.success
              ? l10n.webdavSyncComplete
              : report.partial
                  ? l10n.syncV2Partial
                  : l10n.syncV2Failed);
        }
      } finally {
        changeState(state.copyWith(isSyncing: false));
      }
    }
  }

  Future<void> syncFiles({
    VoidCallback? onUpload,
    VoidCallback? onDownload,
  }) async {
    final client = _syncClient;
    if (client == null) return;

    AnxLog.info('Sync: syncFiles');

    final List<RemoteFile> remoteBooks =
        await client.safeReadDir('/anx/data/file');
    final Set<String> remoteBooksName = remoteBooks
        .where((e) => e.name != null && e.name!.isNotEmpty)
        .map((e) => 'file/${e.name!}')
        .toSet();

    final List<RemoteFile> remoteCovers =
        await client.safeReadDir('/anx/data/cover');
    final Set<String> remoteCoversName = remoteCovers
        .where((e) => e.name != null && e.name!.isNotEmpty)
        .map((e) => 'cover/${e.name!}')
        .toSet();

    // Query SQLite AFTER remote directory listing completes so books imported,
    // replaced, or re-covered during the network round-trip are always visible.
    final allBooks = await bookDao.selectBooks(includeDeleted: true);
    final activeBooks =
        allBooks.where((b) => !b.isDeleted).toList(growable: false);
    final deletedBooks =
        allBooks.where((b) => b.isDeleted).toList(growable: false);

    final Set<String> currentBooks =
        activeBooks.map((b) => b.filePath).where((p) => p.isNotEmpty).toSet();
    final Set<String> currentCover =
        activeBooks.map((b) => b.coverPath).where((p) => p.isNotEmpty).toSet();

    final Set<String> totalCurrentFiles = {...currentCover, ...currentBooks};

    final fileDir = io.Directory(getBasePath('file'));
    final coverDir = io.Directory(getBasePath('cover'));
    final Set<String> localBooks = fileDir.existsSync()
        ? fileDir
            .listSync()
            .whereType<io.File>()
            .map((e) => 'file/${basename(e.path)}')
            .toSet()
        : <String>{};
    final Set<String> localCovers = coverDir.existsSync()
        ? coverDir
            .listSync()
            .whereType<io.File>()
            .map((e) => 'cover/${basename(e.path)}')
            .toSet()
        : <String>{};

    // Abort if totalCurrentFiles is empty
    if (totalCurrentFiles.isEmpty) {
      await _showSyncAbortedDialog();
      return;
    }

    // Sync cover files
    for (var file in currentCover) {
      if (!_canSyncFile(file)) continue;
      if (!remoteCoversName.contains(file) && localCovers.contains(file)) {
        await _uploadMissingFile(getBasePath(file), 'anx/data/$file');
        onUpload?.call();
      }
      if (!io.File(getBasePath(file)).existsSync() &&
          remoteCoversName.contains(file)) {
        await downloadFile('anx/data/$file', getBasePath(file));
        onDownload?.call();
      }
    }

    // Sync book files
    for (var file in currentBooks) {
      if (!_canSyncFile(file)) continue;
      if (!remoteBooksName.contains(file) && localBooks.contains(file)) {
        await _uploadMissingFile(getBasePath(file), 'anx/data/$file');
        onUpload?.call();
      }
    }

    // Never permanently delete arbitrary local or remote files via set-difference.
    // Unknown remote files may have been freshly uploaded by another device, and
    // untracked local files may belong to an in-flight import/replacement.
    // Only move explicitly soft-deleted local copies (`is_deleted = 1` AND not
    // referenced by any active book) into a recoverable local trash folder.
    final Set<String> explicitlyDeletedPaths = <String>{
      for (final book in deletedBooks) ...[
        if (book.filePath.isNotEmpty &&
            !totalCurrentFiles.contains(book.filePath))
          book.filePath,
        if (book.coverPath.isNotEmpty &&
            !totalCurrentFiles.contains(book.coverPath))
          book.coverPath,
      ],
    };

    if (explicitlyDeletedPaths.isNotEmpty) {
      // Re-verify active paths once more right before moving any local file.
      final freshActivePaths = <String>{
        ...(await bookDao.getCurrentBooks()),
        ...(await bookDao.getCurrentCover()),
      };
      for (final relPath in explicitlyDeletedPaths) {
        if (freshActivePaths.contains(relPath) || !_canSyncFile(relPath))
          continue;
        final localFile = io.File(getBasePath(relPath));
        if (!localFile.existsSync()) continue;
        try {
          final trashPath = getBasePath('.trash/sync/$relPath');
          final trashFile = io.File(trashPath);
          if (!trashFile.parent.existsSync()) {
            trashFile.parent.createSync(recursive: true);
          }
          if (trashFile.existsSync()) {
            await trashFile.delete();
          }
          await localFile.rename(trashPath);
          AnxLog.info(
            'Sync: moved explicitly deleted local file to recoverable trash: $relPath',
          );
        } catch (e) {
          AnxLog.warning(
            'Sync: failed to quarantine deleted local file $relPath: $e',
          );
        }
      }
    }

    await ref.read(syncStatusProvider.notifier).refresh();
  }

  Future<bool> syncDatabase(
    SyncDirection direction, {
    DbWritePrecondition? verifiedPrecondition,
  }) async {
    final client = _syncClient;
    if (client == null) return false;

    String remoteDbFileName = 'database$currentDbVersion.db';
    final RemoteFile? remoteDb;
    final DbWritePrecondition precondition;
    if (verifiedPrecondition != null) {
      precondition = verifiedPrecondition;
      remoteDb = verifiedPrecondition.remoteFile;
    } else {
      try {
        remoteDb = await client.readProps('anx/$remoteDbFileName');
      } catch (e, s) {
        AnxLog.severe(
          'syncDatabase aborted: failed to read remote DB props: $e\n$s',
        );
        return false;
      }
      precondition = DbWritePrecondition(
        expectedEtag: _normalizeEtag(remoteDb?.eTag),
        expectAbsent: remoteDb == null,
        remoteFile: remoteDb,
      );
    }

    final databasePath = await getAnxDataBasesPath();
    final localDbPath = join(databasePath, 'app_database.db');

    RemoteTransferMetadata? completedTransferMeta;
    bool? completedWasUpload;

    Future<bool> downloadRemoteSnapshot() async {
      final revBeforeDownload =
          PdfPersistenceCoordinator.instance.committedLocalRevision;
      final result = await DatabaseSyncManager.safeDownloadDatabase(
        client: client,
        remoteDbFileName: remoteDbFileName,
        onProgress: (received, total) {
          changeState(state.copyWith(
            direction: SyncDirection.download,
            fileName: remoteDbFileName,
            isSyncing: received < total,
            count: received,
            total: total,
          ));
        },
      );

      if (!result.isSuccess) {
        await DatabaseSyncManager.showSyncErrorDialog(result);
        AnxLog.severe('Database sync failed: ${result.message}');
        return false;
      }

      completedTransferMeta = result.transferMetadata;
      completedWasUpload = false;

      // Remote DB replaced local DB -> supersede pre-download local commits and
      // drop obsolete pre-download auto upload requests so we don't immediately
      // re-upload over the freshly downloaded database.
      PdfPersistenceCoordinator.instance
          .markRemoteDatabaseApplied(revBeforeDownload);
      _syncQueue.discardSupersededAutoRequests(revBeforeDownload);
      return true;
    }

    Future<bool> uploadCurrentSnapshot({
      required DbWritePrecondition writePrecondition,
      bool allowConflictRecovery = true,
    }) async {
      if (await _rejectEmptyLibraryUploadIfNeeded()) {
        return false;
      }
      final snapshotRevision =
          PdfPersistenceCoordinator.instance.committedLocalRevision;
      // Use VACUUM INTO to create a snapshot, avoiding database locking/closing
      final snapshotPath = await DBHelper.prepareUploadSnapshot();
      try {
        // Always skip pre-delete (replace: false) and enforce conditional PUT
        // (`If-Match` / `If-None-Match: *`) so a concurrent remote write by
        // another device is rejected with 412 instead of silently deleted.
        completedTransferMeta = await uploadFile(
          snapshotPath,
          'anx/$remoteDbFileName',
          false,
          writePrecondition.expectedEtag,
          writePrecondition.expectAbsent,
        );
        completedWasUpload = true;
        PdfPersistenceCoordinator.instance
            .markLocalCommitUploaded(snapshotRevision);
        return true;
      } on SyncPreconditionFailedException catch (e) {
        AnxLog.warning(
          'syncDatabase: remote DB changed before PUT (412); preserving local pending progress: $e',
        );
        if (!allowConflictRecovery) {
          return false;
        }
        final RemoteFile? latestRemote;
        try {
          latestRemote = await client.readProps('anx/$remoteDbFileName');
        } catch (readErr) {
          AnxLog.severe(
            'syncDatabase: failed to re-read remote DB props after 412: $readErr',
          );
          return false;
        }
        if (latestRemote == null) {
          return false;
        }
        final chosen = await _showSyncDirectionDialog(
          io.File(localDbPath),
          latestRemote,
        );
        if (chosen == null) {
          return false;
        }
        if (chosen == SyncDirection.download) {
          return await downloadRemoteSnapshot();
        }
        return await uploadCurrentSnapshot(
          writePrecondition: DbWritePrecondition(
            expectedEtag: _normalizeEtag(latestRemote.eTag),
            expectAbsent: false,
            remoteFile: latestRemote,
          ),
          allowConflictRecovery: false,
        );
      } finally {
        // Clean up snapshot file
        final snapshotFile = io.File(snapshotPath);
        if (snapshotFile.existsSync()) {
          await snapshotFile.delete();
        }
      }
    }

    try {
      switch (direction) {
        case SyncDirection.upload:
          final ok = await uploadCurrentSnapshot(
            writePrecondition: precondition,
          );
          if (!ok) return false;
          break;

        case SyncDirection.download:
          if (remoteDb != null) {
            final ok = await downloadRemoteSnapshot();
            if (!ok) return false;
          } else {
            await _showSyncAbortedDialog();
            return false;
          }
          break;

        case SyncDirection.both:
          final localModTime = DBHelper.getLatestModTime(localDbPath);
          final hasKnownLocalChanges =
              PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit;
          final confirmedSameRemote =
              remoteDb != null && _isConfirmedSameRemoteVersion(remoteDb);

          if (remoteDb == null ||
              (hasKnownLocalChanges && confirmedSameRemote) ||
              (!hasKnownLocalChanges &&
                  remoteDb.mTime != null &&
                  remoteDb.mTime!.isBefore(localModTime))) {
            final ok = await uploadCurrentSnapshot(
              writePrecondition: precondition,
            );
            if (!ok) return false;
          } else if (remoteDb.mTime != null &&
              remoteDb.mTime!.isAfter(localModTime)) {
            final ok = await downloadRemoteSnapshot();
            if (!ok) return false;
          } else {
            // Unconfirmed/conflicting remote version within close timestamp:
            // never auto-overwrite remote.
            return false;
          }
          break;
      }

      // Record ONLY the version metadata returned directly by the actual
      // GET/PUT transfer response. Never issue a post-hoc `readProps` here:
      // another device could have uploaded E2 between our GET/PUT and the
      // follow-up PROPFIND, which would falsely mark E2 as synced on this device.
      final confirmedEtag = _normalizeEtag(completedTransferMeta?.eTag);
      Prefs().lastUploadBookEtag = confirmedEtag;
      if (completedTransferMeta?.mTime != null) {
        Prefs().lastUploadBookDate = completedTransferMeta!.mTime;
      } else if (confirmedEtag != null) {
        Prefs().lastUploadBookDate =
            completedWasUpload == true ? DateTime.now() : remoteDb?.mTime;
      } else {
        // Transfer response carried neither ETag nor Last-Modified: keep
        // synced version unconfirmed so future auto-uploads prompt on conflict.
        Prefs().lastUploadBookDate = null;
      }
      return true;
    } catch (e) {
      AnxLog.severe('Failed to sync database\n$e');
      rethrow;
    }
  }

  bool _canSyncFile(String path, [String? otherPath]) {
    if (!SyncClientBase.isComicTransfer(path, otherPath)) return true;
    final client = _syncClient;
    return client != null && Prefs().allowsComicFilesFor(client.config);
  }

  bool _canTransferBook(Book book) {
    if (_canSyncFile(book.filePath)) return true;
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      AnxToast.show(L10n.of(context).syncComicFilesDisabled);
    }
    return false;
  }

  // Another device can create the file after the directory listing. Avoid
  // pre-deleting it and require the server to check If-None-Match: * on PUT.
  Future<void> _uploadMissingFile(String localPath, String remotePath) async {
    await uploadFile(localPath, remotePath, false, null, true);
  }

  Future<RemoteTransferMetadata?> uploadFile(
    String localPath,
    String remotePath, [
    bool replace = true,
    String? ifMatchEtag,
    bool ifNoneMatchAny = false,
  ]) async {
    if (!_canSyncFile(remotePath, localPath)) {
      throw StateError('Comic file sync disabled');
    }
    final isStandalone = !_syncInFlight;
    if (isStandalone) {
      _activeStandaloneFileTransfers++;
    }
    RemoteTransferMetadata? transferMeta;
    try {
      changeState(state.copyWith(
        direction: SyncDirection.upload,
        fileName: localPath.split('/').last,
      ));

      final client = _syncClient;
      if (client != null) {
        ref.read(syncStatusProvider.notifier).addUploading(remotePath);
        try {
          transferMeta = await client.uploadFile(
            localPath,
            remotePath,
            replace: replace,
            ifMatchEtag: ifMatchEtag,
            ifNoneMatchAny: ifNoneMatchAny ||
                ((ifMatchEtag ?? '').trim().isEmpty &&
                    SyncClientBase.isComicTransfer(remotePath, localPath)),
            onProgress: (sent, total) {
              changeState(state.copyWith(
                isSyncing: true,
                count: sent,
                total: total,
              ));
            },
          );
        } finally {
          ref.read(syncStatusProvider.notifier).removeUploading(remotePath);
        }
      }
    } finally {
      changeState(state.copyWith(isSyncing: false));
      if (isStandalone) {
        _activeStandaloneFileTransfers =
            (_activeStandaloneFileTransfers - 1).clamp(0, 1 << 30);
        _drainNextQueuedSyncIfIdle();
      }
    }
    return transferMeta;
  }

  Future<void> downloadFile(String remotePath, String localPath) async {
    if (!_canSyncFile(remotePath, localPath)) {
      throw StateError('Comic file sync disabled');
    }
    final isStandalone = !_syncInFlight;
    if (isStandalone) {
      _activeStandaloneFileTransfers++;
    }
    try {
      changeState(state.copyWith(
        direction: SyncDirection.download,
        fileName: remotePath.split('/').last,
      ));

      final client = _syncClient;
      if (client != null) {
        ref.read(syncStatusProvider.notifier).addDownloading(remotePath);
        try {
          await client.downloadFile(
            remotePath,
            localPath,
            onProgress: (received, total) {
              changeState(state.copyWith(
                isSyncing: true,
                count: received,
                total: total,
              ));
            },
          );
        } finally {
          ref.read(syncStatusProvider.notifier).removeDownloading(remotePath);
        }
      }
    } finally {
      changeState(state.copyWith(isSyncing: false));
      if (isStandalone) {
        _activeStandaloneFileTransfers =
            (_activeStandaloneFileTransfers - 1).clamp(0, 1 << 30);
        _drainNextQueuedSyncIfIdle();
      }
    }
  }

  Future<List<String>> listRemoteBookFiles() async {
    final client = _syncClient;
    if (client == null) return [];

    final remoteFiles = await client.safeReadDir('/anx/data/file');
    return remoteFiles.map((e) => e.name!).toList();
  }

  Future<bool> downloadBook(Book book) async {
    if (!_canTransferBook(book)) return false;
    if (_bookAccount(book) == null) return false;
    try {
      final syncStatus = await ref.read(syncStatusProvider.future);
      if (!syncStatus.remoteOnly.contains(book.id)) {
        final context = navigatorKey.currentContext;
        if (context != null && context.mounted) {
          AnxToast.show(L10n.of(context).bookSyncStatusBookNotFoundRemote);
        }
        return false;
      }
      await _downloadBook(book);
      return true;
    } catch (_) {
      return false;
    }
  }

  // A file name in the shelf cache does not establish that the user's
  // current server still holds a readable copy. Pin each operation to one
  // account even when the client is reconfigured in place.
  (SyncClientBase, Object?, Object?)? _bookAccount(Book book) {
    if (!Prefs().webdavStatus || !_canSyncFile(book.filePath)) return null;
    final client = _syncClient;
    if (client == null) return null;
    final config = client.config;
    return (client, config['url'], config['username']);
  }

  final _releasing = <String>{};

  Future<void> releaseBook(Book book) async {
    final account = _bookAccount(book);
    if (account == null || !_releasing.add(book.filePath)) return;
    final client = account.$1;
    final local = io.File(book.fileFullPath);
    final path = 'anx/data/${book.filePath}';
    _activeStandaloneFileTransfers++;
    try {
      final original = await local.stat();
      if (original.type != io.FileSystemEntityType.file || original.size < 1) {
        throw const io.FileSystemException('No local file to verify');
      }
      var remote = await client.readProps(path);
      if (remote == null && account == _bookAccount(book)) {
        await _uploadMissingFile(local.path, path);
        if (account != _bookAccount(book)) return;
        remote = await client.readProps(path);
      }
      if (remote == null ||
          remote.isDir == true ||
          (remote.size != null &&
              remote.size! > 0 &&
              remote.size != original.size) ||
          account != _bookAccount(book)) {
        throw const io.FileSystemException(
            'Cloud copy unavailable or incomplete');
      }
      final cloudDigest = await client.bookSha256(path, eTag: remote.eTag);
      final localDigest = await sha256.bind(local.openRead()).first;
      if (localDigest.toString() != cloudDigest ||
          account != _bookAccount(book)) {
        throw const io.FileSystemException(
            'Cloud copy differs from local file');
      }
      final current = await bookDao.selectBookById(book.id);
      final checked = await client.readProps(path);
      final latest = local.statSync();
      if (checked == null ||
          checked.isDir == true ||
          checked.eTag != remote.eTag ||
          checked.size != remote.size ||
          latest.size != original.size ||
          latest.modified != original.modified ||
          current.filePath != book.filePath ||
          current.isDeleted ||
          account != _bookAccount(book)) {
        throw const io.FileSystemException('Book changed during verification');
      }
      local.deleteSync();
      if (!book.isComic) await BookIndex.instance.remove(book.id);
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(L10n.of(context).bookSyncStatusSpaceReleased);
      }
    } catch (e) {
      AnxLog.warning('Could not verify or remove local book: ${e.runtimeType}');
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(L10n.of(context).bookSyncStatusReleaseKept);
      }
    } finally {
      _releasing.remove(book.filePath);
      ref.invalidate(syncStatusProvider);
      _activeStandaloneFileTransfers--;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> downloadMultipleBooks(List<int> bookIds) async {
    AnxLog.info(
        'WebDAV: Starting download for ${bookIds.length} remote books.');
    int successCount = 0;
    int failCount = 0;

    try {
      final client = _syncClient;
      if (client != null) {
        await client.ping();
      } else {
        throw Exception('No sync client configured');
      }
    } catch (e) {
      AnxLog.severe(
          'WebDAV connection failed before batch download, ping failed\n${e.toString()}');
      return;
    }

    for (final bookId in bookIds) {
      try {
        final book = await bookDao.selectBookById(bookId);
        if (!_canSyncFile(book.filePath)) continue;
        AnxLog.info('WebDAV: Downloading book ID $bookId');
        await _downloadBook(book);
        successCount++;
      } catch (e) {
        AnxLog.severe(
            'WebDAV: Failed to download book ID $bookId (${e.runtimeType})');
        failCount++;
      }
    }

    final context = navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final l10n = L10n.of(context);
    final report = [
      if (successCount + failCount > 0 || bookIds.isEmpty)
        l10n.webdavBatchDownloadFinishedReport(successCount, failCount),
      if (successCount + failCount < bookIds.length)
        l10n.syncComicFilesDisabled,
    ].join('\n');
    AnxLog.info(report);
    AnxToast.show(report);
  }

  Future<void> _downloadBook(Book book) async {
    final localPath = getBasePath(book.filePath);
    final local = io.File(localPath);
    if (local.existsSync()) return;
    final account = _bookAccount(book);
    if (account == null) throw StateError('File sync disabled');
    _activeStandaloneFileTransfers++;
    final partial =
        io.File('$localPath.${DateTime.now().microsecondsSinceEpoch}.part');
    try {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(
            L10n.of(context).bookSyncStatusDownloadingBook(book.filePath));
      }
      await downloadFile('anx/data/${book.filePath}', partial.path);
      if (await partial.length() == 0) {
        throw const io.FileSystemException('Empty book download');
      }
      // CBZ and PDF imports keep their original bytes. A converted TXT
      // may have an EPUB path but still carry the source TXT digest.
      final expected = book.md5?.toLowerCase();
      if ((book.isComic || book.isPdf) &&
          expected != null &&
          RegExp(r'^[a-f0-9]{32}$').hasMatch(expected)) {
        final actual = await md5.bind(partial.openRead()).first;
        if (actual.toString() != expected) {
          throw const FormatException('Downloaded book checksum mismatch');
        }
      }
      final current = await bookDao.selectBookById(book.id);
      if (current.isDeleted ||
          current.filePath != book.filePath ||
          account != _bookAccount(book)) {
        throw StateError('Book or WebDAV account changed during transfer');
      }
      // A manual import or another transfer may have finished while waiting.
      if (!local.existsSync()) partial.renameSync(localPath);
      ref.invalidate(syncStatusProvider);
    } catch (e) {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        final l10n = L10n.of(context);
        AnxToast.show(e is FormatException
            ? l10n.bookSyncStatusFileMismatch
            : l10n.bookSyncStatusDownloadFailed);
      }
      AnxLog.severe('Failed to download book\n$e');
      ref.invalidate(syncStatusProvider);
      rethrow;
    } finally {
      try {
        if (await partial.exists()) await partial.delete();
      } finally {
        _activeStandaloneFileTransfers--;
        _drainNextQueuedSyncIfIdle();
      }
    }
  }

  Future<bool> isCurrentEmpty() async {
    List<String> currentBooks = await bookDao.getCurrentBooks();
    List<String> currentCover = await bookDao.getCurrentCover();
    List<String> totalCurrentFiles = [...currentCover, ...currentBooks];
    return totalCurrentFiles.isEmpty;
  }

  /// Get available database backup list
  Future<List<String>> getAvailableBackups() async {
    return await DatabaseSyncManager.getAvailableBackups();
  }

  /// Show database backup management dialog
  Future<void> showBackupManagementDialog() async {
    try {
      final backups = await getAvailableBackups();

      await SmartDialog.show(
        builder: (context) => AlertDialog(
          title: Text(L10n.of(context).databaseBackupManagement),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(L10n.of(context).availableBackups),
                const SizedBox(height: 12),
                if (backups.isEmpty)
                  Text(
                    L10n.of(context).noBackupsAvailable,
                    style: const TextStyle(color: Colors.grey),
                  )
                else
                  SizedBox(
                    height: 200,
                    child: ListView.builder(
                      itemCount: backups.length,
                      itemBuilder: (context, index) {
                        final backup = backups[index];
                        final fileName = backup.split('/').last;
                        final timestamp = fileName
                            .replaceAll('backup_database_', '')
                            .replaceAll('.db', '');

                        return ListTile(
                          title: Text('Backup ${index + 1}'),
                          subtitle: Text(timestamp),
                          trailing: ElevatedButton(
                            onPressed: () async {
                              // Navigator.of(context).pop();
                              await _restoreFromBackup(backup);
                            },
                            child: Text(L10n.of(context).restore),
                          ),
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(L10n.of(context).commonCancel),
            ),
          ],
        ),
      );
    } catch (e) {
      AnxLog.severe('Failed to show backup management dialog: $e');
      AnxToast.show('Failed to get backup list: $e');
    }
  }

  /// Restore database from specified backup
  Future<void> _restoreFromBackup(String backupPath) async {
    try {
      final databasePath = await getAnxDataBasesPath();
      final localDbPath = join(databasePath, 'app_database.db');

      if (!await DatabaseSyncManager.confirmRestore(backupPath)) return;
      await restoreLibrary(() async {
        final result = await DatabaseSyncManager.replaceDatabaseSafely(
            sourceDbPath: backupPath,
            localDbPath: localDbPath,
            requireNonEmptyBooks: false);
        if (!result.isSuccess) throw StateError(result.message);
      });

      // Refresh related providers
      try {
        ref.read(bookListProvider.notifier).refresh();
        ref.read(groupDaoProvider.notifier).refresh();
      } catch (e) {
        AnxLog.info('Failed to refresh providers after restore: $e');
      }

      AnxToast.show(L10n.of(navigatorKey.currentContext!).restoreSuccess);
      AnxLog.info('Database restored from backup');
    } catch (e) {
      AnxLog.severe('Failed to restore from backup: $e');
      AnxToast.show('Restore failed: $e');
    }
  }

  Future<void> _showSyncAbortedDialog() async {
    if (testSyncAbortedHandler != null) {
      await testSyncAbortedHandler!();
      return;
    }
    await SmartDialog.show(
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).webdavSyncAborted),
        content: Text(L10n.of(context).webdavSyncAbortedContent),
        actions: [
          TextButton(
            onPressed: () {
              SmartDialog.dismiss();
            },
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }
}

class DbWritePrecondition {
  const DbWritePrecondition({
    this.expectedEtag,
    required this.expectAbsent,
    this.remoteFile,
  });

  final String? expectedEtag;
  final bool expectAbsent;
  final RemoteFile? remoteFile;
}
