import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/settings_source.dart';
import 'package:anx_reader/service/sync/v2/settings_source_view.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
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
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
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
  final _stores = <String?, SyncMetaStore>{};
  SyncMetaStore get _metaStore {
    final account = Prefs().syncAccountScope;
    return _stores.putIfAbsent(
        account, () => SyncMetaStore(accountScope: account));
  }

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
  bool get busyWithLibrary =>
      _syncInFlight || _activeStandaloneFileTransfers > 0 || state.isSyncing;
  Completer<void>? _idleCompleter;
  DbWritePrecondition? _lastDeterminedDbPrecondition;

  @visibleForTesting
  Future<SyncDirection?> Function(io.File localDb, RemoteFile remoteDb)?
      testDirectionConflictHandler;

  @visibleForTesting
  Future<void> Function()? testSyncAbortedHandler;

  @visibleForTesting
  ModelInstall? testModelInstall;

  @visibleForTesting
  Future<void> closeSyncV2StoreForTesting() async {
    await _closeStores();
  }

  Future<void> _closeStores() async {
    for (final store in _stores.values) {
      await store.close();
    }
    _stores.clear();
  }

  @visibleForTesting
  void resetSyncCoordinationForTesting() {
    SyncChangeMonitor.instance.resetForTesting();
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
    testModelInstall = null;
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

  Future<String?> settingsSourceName() => SettingsSource.cachedName(_metaStore);
  final _previewClients = Expando<SyncClientBase>();

  Future<SettingsSourceView> previewSettingsSource() async {
    final client = _syncClient;
    final store = _metaStore;
    if (client == null || !await shouldSync()) {
      throw StateError('Sync unavailable');
    }
    final view = await SettingsSource.preview(client, store);
    if (!identical(client, _syncClient)) {
      throw StateError('Sync account changed');
    }
    _previewClients[view] = client;
    return view;
  }

  Future<void> saveSettingsSource(SettingsSourceView preview,
      {required String? sourceId, required Set<SourceGroup> paused}) async {
    final client = _previewClients[preview];
    if (client == null ||
        !identical(client, _syncClient) ||
        !await shouldSync() ||
        !identical(client, _syncClient) ||
        busyWithLibrary) {
      throw const SyncPreconditionFailedException(SettingsSource.path);
    }
    _syncInFlight = true;
    changeState(state.copyWith(isSyncing: true));
    try {
      await SettingsSource.choose(client, _metaStore, preview,
          sourceId: sourceId, paused: paused);
      if (!identical(client, _syncClient)) {
        throw StateError('Sync account changed');
      }
      _lastAutoV2SyncAt = null;
      // Apply only the previewed values. Producing a separate settings
      // payload here would leave a stale manifest and could merge unrelated
      // provider credentials while confirming a display-only change.
      if (sourceId != null && sourceId != preview.localId) {
        final store = _metaStore;
        final current = await SettingsSource.read(client, store);
        final allowed = preview.allowed.difference(paused);
        final expected = preview.devices.singleWhere((d) => d.id == sourceId);
        final entries = SettingsSource.filter(current.values, allowed);
        if (!identical(client, _syncClient) ||
            current.device != sourceId ||
            !SettingsSource.mapEqualsByValue(
                entries, SettingsSource.filter(expected.values, allowed))) {
          throw const SyncPreconditionFailedException(SettingsSource.path);
        }
        final monitor = SyncChangeMonitor.instance;
        final keys = entries.keys.toSet();
        final before = monitor.capture(except: keys);
        await Prefs().applyPrefsBackupMap(entries);
        if (!identical(client, _syncClient)) {
          throw StateError('Sync account changed');
        }
        monitor.acceptPulledSettings(before, keys);
        ref.invalidate(aiProvidersProvider);
      }
    } finally {
      _syncInFlight = false;
      changeState(
          state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0));
      _drainNextQueuedSyncIfIdle();
    }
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
      final store = _metaStore;
      final previous = await store.beginLibraryRestore();
      try {
        await _closeStores();
        await restore();
      } catch (_) {
        await store.rollbackLibraryRestore(previous);
        rethrow;
      }
      SyncDirtyTracker.instance.markCoreDirty();
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<List<PreferenceIssue>> pendingPreferences() =>
      PreferenceSync(_metaStore, PreferenceAccess.current()).pending(
          database: () => DBHelper().database,
          guard: (apply) async {
            if (busyWithLibrary) throw StateError('Sync busy');
            _syncInFlight = true;
            try {
              await apply();
              ref.invalidate(aiProvidersProvider);
              ref.invalidate(syncV2ReportProvider);
            } finally {
              _syncInFlight = false;
              _drainNextQueuedSyncIfIdle();
            }
          });

  Future<List<PendingReadingItem>> pendingReadingEdits(ReadingData kind) =>
      ReadingDataSync(_metaStore).localEdits(kind);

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

  bool get canRunDiagnosticAction =>
      Prefs().webdavStatus &&
      Prefs().syncAccountScope != null &&
      !_syncInFlight &&
      _activeStandaloneFileTransfers == 0 &&
      !state.isSyncing;

  bool get canResetSyncV2 => canRunDiagnosticAction && Prefs().syncV2Enabled;

  bool get canRescanCalibre =>
      canResetSyncV2 && Prefs().syncCalibreBridgeEnabled;

  Future<bool> resetSyncV2Metadata() async {
    if (!canResetSyncV2) return false;
    final client = _syncClient;
    if (client == null) return false;
    final store = _metaStore;
    _syncInFlight = true;
    changeState(state.copyWith(isSyncing: true));
    try {
      await store.resetSyncState();
      if (!identical(client, _syncClient) ||
          store.accountScope != Prefs().syncAccountScope) {
        return false;
      }
      ref.invalidate(syncV2ReportProvider);
      ref.invalidate(syncV2HistoryProvider);
      _lastAutoV2SyncAt = null;
      _lastFileSyncScope = null;
      _lastSyncError = null;
      _lastSyncV2Result = null;
      SyncDirtyTracker.instance.markCoreDirty();
      return true;
    } finally {
      _syncInFlight = false;
      changeState(
          state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0));
      _drainNextQueuedSyncIfIdle();
    }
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
    if (!canRescanCalibre) return;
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
    var account = Prefs().syncAccountScope;
    void checkAccount() {
      final current = Prefs().syncAccountScope;
      if (account == current) return;
      account = current;
      _syncQueue.clear();
      _pendingFollowUpRef = null;
      _lastAutoV2SyncAt = null;
      _lastFileSyncScope = null;
      _lastDeterminedDbPrecondition = null;
      _lastSyncV2Result = null;
      _lastSyncError = null;
      ref.invalidate(syncV2ReportProvider);
      ref.invalidate(syncV2HistoryProvider);
    }

    Prefs().addListener(checkAccount);
    ref.onDispose(() => Prefs().removeListener(checkAccount));
    return initialState;
  }

  static const initialState = SyncStateModel(
    direction: SyncDirection.both,
    isSyncing: false,
    total: 0,
    count: 0,
    fileName: '',
  );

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

  Future<void> _createAnxDir(SyncClientBase client) async {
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
      await _createAnxDir(client);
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
        await _createAnxDir(client);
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
      if (finalDirection == null || !identical(client, _syncClient)) {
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

      if (!identical(client, _syncClient)) return;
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

        if (!identical(client, _syncClient)) return;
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
        changeState(
            state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0));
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
    final store = _metaStore;
    bool current() =>
        identical(client, _syncClient) &&
        store.accountScope == Prefs().syncAccountScope;
    final pdfFlushed =
        await PdfPersistenceCoordinator.instance.flushBeforeSync();
    if (!pdfFlushed) {
      AnxLog.warning(
        'SyncV2: paused because pending PDF local write failed; retained for retry',
      );
      return;
    }

    if (!(await shouldSync()) || !current()) {
      return;
    }

    // Auto-sync cooldown: skip redundant remote polling within 20s when nothing
    // changed locally.
    // A cached metadata-only run must not suppress the first opted-in upload.
    final fileScope = Prefs().comicFileSyncScope ?? '';
    var changeSnapshot = SyncChangeMonitor.instance.capture();
    final hasLocalWork = changeSnapshot.hasChanges ||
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
      preferenceAccess: PreferenceAccess.current(),
      syncGeneralSettings: Prefs().syncGeneralSettings,
      syncAiApiKeys: Prefs().syncAiApiKeys,
      syncAppearanceSettings: Prefs().syncAppearanceSettings,
      forceCalibreRead: forceCalibreRead,
    );

    final modules = options.initialStatuses();
    final errors = <SyncV2Module, SyncFailure>{};
    final failedFiles = <String, SyncFailure>{};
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
      previous = await SyncV2Report.load(store);
      await client.ping();
      await _createAnxDir(client);

      final localDb = await DBHelper().database;
      final engine = SyncV2Engine(
        metaStore: store,
        applyGroup: (keys, write) async {
          if (!current()) throw StateError('Sync account changed');
          final monitor = SyncChangeMonitor.instance;
          final before = monitor.capture(except: keys);
          await write();
          changeSnapshot = monitor.afterPull(changeSnapshot, before, keys);
          if (!current()) throw StateError('Sync account changed');
          if (keys.any((k) =>
              k == 'aiProviders' ||
              k == 'selectedAiService' ||
              k.startsWith(aiDefaultModelPrefix) ||
              k.startsWith('aiRoute_'))) ref.invalidate(aiProvidersProvider);
        },
        applyLocalPrefsEntries: (entries) async {
          if (!current()) throw StateError('Sync account changed');
          final monitor = SyncChangeMonitor.instance;
          final keys = entries.keys.toSet();
          final before = monitor.capture(except: keys);
          await Prefs().applyPrefsBackupMap(entries);
          changeSnapshot = monitor.afterPull(changeSnapshot, before, keys);
          if (!current()) throw StateError('Sync account changed');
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
      if (!current()) return;
      _lastSyncV2Result = result;
      _lastSyncError = result.errorMessage;
      modules.addAll(result.report.modules);
      errors.addAll(result.report.errors);
      uploaded.addAll(result.report.uploaded);
      applied.addAll(result.report.applied);

      // Peers can discover the new snapshot only after manifest publication.
      if (result.report.published) {
        SyncChangeMonitor.instance.published(changeSnapshot, modules);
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
        await RecentlyDeleted(await bookDao.database).reconcile();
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
      if (result.canSyncFiles &&
          shouldSyncBinaries &&
          !(await isCurrentEmpty())) {
        if (!current()) return;
        await syncFiles(
          onFailure: (file, error) => failedFiles[file] = error,
          onUpload: () => uploaded.add(SyncV2Module.files),
          onDownload: () => applied.add(SyncV2Module.files),
        );
        if (!current()) return;
        if (failedFiles.isEmpty) {
          _lastFileSyncScope = fileScope;
          modules[SyncV2Module.files] = SyncV2Status.completed;
        } else {
          modules[SyncV2Module.files] = SyncV2Status.failed;
          errors[SyncV2Module.files] = failedFiles.values.first;
        }
      }
      // Optional, independently recoverable cache. Never mark the library
      // or file sync as failed if the local encoder or its transfer fails.
      if (current() && result.canSyncFiles && VectorSettings.enabled) {
        try {
          final jobs = VectorJobs.instance;
          vectors = await jobs.sync(VectorCloud(client),
              await selectedLocalModel(installer: testModelInstall));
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
      if (!current()) return;
      final failedModule =
          _lastSyncV2Result == null ? SyncV2Module.library : SyncV2Module.files;
      modules[failedModule] = SyncV2Status.failed;
      errors[failedModule] = SyncFailure.classify(e);
      _lastSyncError = e.toString();
      final summary = 'Sync v2 ${failedModule.name} failed (${e.runtimeType})';
      AnxLog.warning(summary);
      await store.appendLog(level: 'error', summary: summary);
    } finally {
      try {
        if (current()) {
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
            failedFiles: failedFiles.isEmpty &&
                    modules[SyncV2Module.files] == SyncV2Status.failed
                ? previous?.failedFiles ?? const {}
                : failedFiles,
            sourceMissing: result?.report.sourceMissing ?? 0,
            failedDevices: result?.report.failedDevices ??
                previous?.failedDevices ??
                const {},
            vectors: vectors,
            changes: result?.report.changes ?? const [],
            booksMerged: result?.booksMerged ?? 0,
            notesMerged: result?.notesMerged ?? 0,
            readingTimeCellsUpdated: result?.readingTimeCellsUpdated ?? 0,
            remoteStateUploaded: result?.remoteStateUploaded ?? false,
          );
          _lastSyncV2Result = result?.withFinalReport(report, _lastSyncError);
          await report.save(store);
          ref.invalidate(syncV2ReportProvider);
          ref.invalidate(syncV2HistoryProvider);
          if (current() &&
              (shouldToast ||
                  (!report.success && trigger == SyncTrigger.manual)) &&
              navigatorKey.currentContext != null) {
            final l10n = L10n.of(navigatorKey.currentContext!);
            AnxToast.show(report.success
                ? l10n.webdavSyncComplete
                : report.partial
                    ? l10n.syncV2Partial
                    : l10n.syncV2Failed);
          }
        }
      } finally {
        changeState(
            state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0));
      }
    }
  }

  Future<void> syncFiles({
    VoidCallback? onUpload,
    VoidCallback? onDownload,
    void Function(String file, SyncFailure error)? onFailure,
  }) async {
    final client = _syncClient;
    if (client == null) return;
    final session = SyncFileSession(client)..check();
    _beginFileWork();
    try {
      await _syncLibraryFiles(session, onUpload, onDownload, onFailure);
    } finally {
      _endFileWork();
    }
  }

  Future<void> _syncLibraryFiles(
    SyncFileSession session,
    VoidCallback? onUpload,
    VoidCallback? onDownload,
    void Function(String file, SyncFailure error)? onFailure,
  ) async {
    Future<Map<String, RemoteFile>> listing(String folder) async {
      final entries = await session.client.safeReadDir('/anx/data/$folder');
      session.check();
      return {
        for (final entry in entries)
          if (entry.isDir != true && entry.name?.isNotEmpty == true)
            '$folder/${entry.name}': entry,
      };
    }

    final remoteBooks = await listing('file');
    final remoteCovers = await listing('cover');

    // Query SQLite AFTER remote directory listing completes so books imported,
    // replaced, or re-covered during the network round-trip are always visible.
    final allBooks = await bookDao.selectBooks(includeDeleted: true);
    final activeBooks =
        allBooks.where((b) => !b.isDeleted).toList(growable: false);
    // Timestamped deletions are staged once by RecentlyDeleted, including
    // an empty library. Legacy tombstones retain their old quarantine.
    final deletedBooks =
        allBooks.where((b) => b.isDeleted && b.deletedAtMs == null);

    final originals = {
      for (final book in activeBooks)
        if (book.filePath.isNotEmpty) book.filePath.replaceAll('\\', '/'): book,
    };
    final currentCover = {
      for (final book in activeBooks)
        if (book.coverPath.isNotEmpty) book.coverPath.replaceAll('\\', '/'),
    };

    final Set<String> totalCurrentFiles = {...currentCover, ...originals.keys};

    if (totalCurrentFiles.isEmpty) {
      await _showSyncAbortedDialog();
      return;
    }

    // Originals are fetched on demand. A conflict over one missing file
    // must not prevent unrelated conditional uploads or cover downloads.
    (Object, StackTrace)? firstFailure;
    for (final storedPath in totalCurrentFiles) {
      session.check();
      if (!_canSyncFile(storedPath)) continue;
      final isCover = currentCover.contains(storedPath);
      try {
        final file = syncFilePath(storedPath, isCover ? 'cover' : 'file');
        final local = io.File(getBasePath(file));
        final remote = (isCover ? remoteCovers : remoteBooks)[file];
        if (remote == null && local.existsSync()) {
          if (local.lengthSync() == 0) {
            throw const FormatException('Empty local file');
          }
          if (!isCover) {
            final book = originals[storedPath]!;
            final conversion = await session.verifyCopy(book, local);
            if (conversion != null) {
              await _checkBook(book, session);
              await session.publishConversion(book, conversion);
            }
            await _checkBook(book, session);
          }
          await _uploadMissingFile(local.path, 'anx/data/$file');
          if (!isCover) await _rememberSharedFile(originals[storedPath]!);
          onUpload?.call();
        } else if (isCover && remote != null && !local.existsSync()) {
          await downloadFile('anx/data/$file', local.path, expected: remote);
          onDownload?.call();
        }
      } catch (error, stack) {
        session.check();
        final failure = SyncFailure.classify(error);
        onFailure?.call(storedPath, failure);
        if (failure == SyncFailure.access) rethrow;
        firstFailure ??= (error, stack);
      }
    }
    session.check();

    // Never permanently delete arbitrary local or remote files via set-difference.
    // Unknown remote files may have been freshly uploaded by another device, and
    // untracked local files may belong to an in-flight import/replacement.
    // Only move explicitly soft-deleted local copies (`is_deleted = 1` AND not
    // referenced by any active book) into a recoverable local trash folder.
    final explicitlyDeletedPaths = <String>{};
    for (final book in deletedBooks) {
      for (final (source, folder) in [
        (book.filePath, 'file'),
        (book.coverPath, 'cover'),
      ]) {
        if (source.isEmpty) continue;
        try {
          final path = syncFilePath(source, folder);
          if (!totalCurrentFiles.contains(path)) {
            explicitlyDeletedPaths.add(path);
          }
        } on FormatException {
          // A malformed path is never authority to move a local file.
          continue;
        }
      }
    }

    if (explicitlyDeletedPaths.isNotEmpty) {
      // Re-verify active paths once more right before moving any local file.
      final fresh = await bookDao.selectNotDeleteBooks();
      final freshActivePaths = {
        for (final book in fresh) ...[
          book.filePath.replaceAll('\\', '/'),
          book.coverPath.replaceAll('\\', '/'),
        ],
      };
      for (final relPath in explicitlyDeletedPaths) {
        session.check();
        if (freshActivePaths.contains(relPath) || !_canSyncFile(relPath)) {
          continue;
        }
        final localFile = io.File(getBasePath(relPath));
        if (!localFile.existsSync()) continue;
        try {
          final trashPath = getBasePath('.trash/sync/$relPath');
          final trashFile = io.File(trashPath);
          if (!trashFile.parent.existsSync()) {
            trashFile.parent.createSync(recursive: true);
          }
          // Preserve an earlier copy if the name was reused.
          if (trashFile.existsSync()) continue;
          localFile.renameSync(trashPath);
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

    if (ref.exists(syncStatusProvider)) {
      await ref.read(syncStatusProvider.notifier).refresh();
    }
    session.check();
    // Legacy callers still receive a failure, after independent jobs finish.
    if (firstFailure != null && onFailure == null) {
      Error.throwWithStackTrace(firstFailure.$1, firstFailure.$2);
    }
  }

  Future<bool> syncDatabase(
    SyncDirection direction, {
    DbWritePrecondition? verifiedPrecondition,
  }) async {
    final client = _syncClient;
    if (client == null) return false;
    bool isCurrent() => identical(client, _syncClient);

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
      if (!isCurrent()) return false;
      final revBeforeDownload =
          PdfPersistenceCoordinator.instance.committedLocalRevision;
      final result = await DatabaseSyncManager.safeDownloadDatabase(
        client: client,
        isCurrent: isCurrent,
        remoteDbFileName: remoteDbFileName,
        onProgress: (received, total) {
          changeState(state.copyWith(
            direction: SyncDirection.download,
            fileName: remoteDbFileName,
            isSyncing: true,
            count: received,
            total: total,
          ));
        },
      );

      if (!isCurrent()) return false;
      if (!result.isSuccess) {
        await DatabaseSyncManager.showSyncErrorDialog(result);
        AnxLog.severe('Database sync failed: ${result.message}');
        return false;
      }

      completedTransferMeta = result.transferMetadata;
      completedWasUpload = false;
      await _metaStore.rememberLegacySnapshot(localDbPath);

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
        // Snapshot creation may outlive the account that confirmed this upload.
        if (!isCurrent()) return false;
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
        if (!isCurrent()) return false;
        completedWasUpload = true;
        await _metaStore.rememberLegacySnapshot(snapshotPath);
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
        if (chosen == null || !isCurrent()) {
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
      if (!isCurrent()) return false;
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
      if (!isCurrent()) return false;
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

  // A file batch, its individual transfers and standalone requests can
  // overlap. Only the last owner may release the queue and the busy state.
  void _beginFileWork() {
    _activeStandaloneFileTransfers++;
    if (!state.isSyncing) changeState(state.copyWith(isSyncing: true));
  }

  void _endFileWork() {
    _activeStandaloneFileTransfers--;
    if (_activeStandaloneFileTransfers == 0) {
      changeState(state.copyWith(
        isSyncing: _syncInFlight,
        fileName: '',
        count: 0,
        total: 0,
      ));
      _drainNextQueuedSyncIfIdle();
    }
  }

  final _transfers = <SyncFileSession, (String, SyncDirection)>{};

  bool isFileActive(String filePath, SyncDirection direction) {
    final path = filePath.replaceAll('\\', '/');
    return _transfers.entries.any(
        (e) => e.value == ('anx/data/$path', direction) && e.key.isCurrent);
  }

  void _refreshTransfers() {
    if (ref.exists(syncStatusProvider)) {
      ref.read(syncStatusProvider.notifier).refreshTransfers();
    }
  }

  Future<T> _transfer<T>(
    String remotePath,
    String localPath,
    SyncDirection direction,
    Future<T> Function(SyncFileSession session, ProgressCallback progress)
        action,
  ) async {
    final client = _syncClient;
    if (client == null || !_canSyncFile(remotePath, localPath)) {
      throw StateError('File sync disabled');
    }
    final session = SyncFileSession(client)..check();
    final path =
        remotePath.replaceAll('\\', '/').replaceFirst(RegExp('^/+'), '');
    _beginFileWork();
    _transfers[session] = (path, direction);
    void progress(int count, int total) {
      if (!_transfers.containsKey(session) || !session.isCurrent) return;
      changeState(state.copyWith(
        isSyncing: true,
        direction: direction,
        fileName: syncFileName(path),
        count: count,
        total: total,
      ));
    }

    try {
      progress(0, 0);
      _refreshTransfers();
      final result = await action(session, progress);
      session.check();
      return result;
    } finally {
      _transfers.remove(session);
      if (_transfers.isNotEmpty) {
        final (remaining, activeDirection) = _transfers.values.last;
        changeState(state.copyWith(
          direction: activeDirection,
          fileName: syncFileName(remaining),
          count: 0,
          total: 0,
        ));
      }
      _endFileWork();
      _refreshTransfers();
    }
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
  ]) =>
      _transfer(remotePath, localPath, SyncDirection.upload,
          (session, progress) {
        final conditional = ifNoneMatchAny ||
            ((ifMatchEtag ?? '').trim().isEmpty &&
                (remotePath.startsWith('anx/data/') ||
                    SyncClientBase.isComicTransfer(remotePath, localPath)));
        return session.client.uploadFile(
          localPath,
          remotePath,
          replace: replace && !conditional,
          ifMatchEtag: ifMatchEtag,
          ifNoneMatchAny: conditional,
          onProgress: progress,
        );
      });

  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    RemoteFile? expected,
    Future<void> Function(io.File partial)? verify,
    ProgressCallback? onProgress,
  }) =>
      _transfer<void>(remotePath, localPath, SyncDirection.download,
          (session, progress) async {
        final local = io.File(localPath);
        final partial =
            io.File('$localPath.${DateTime.now().microsecondsSinceEpoch}.part');
        try {
          final response = await session.client.downloadFile(
            remotePath,
            partial.path,
            onProgress: (received, total) {
              if (!session.isCurrent || !_transfers.containsKey(session)) {
                return;
              }
              progress(received, total);
              onProgress?.call(received, total);
            },
          );
          session.check();
          final size = await partial.length();
          if (size == 0 ||
              ((expected?.size ?? 0) > 0 && expected!.size != size)) {
            throw const FormatException('Incomplete file download');
          }
          if (_normalizeEtag(expected?.eTag) != null &&
              _normalizeEtag(response?.eTag) != null &&
              !_etagsEqual(expected?.eTag, response?.eTag)) {
            throw SyncPreconditionFailedException(remotePath);
          }
          await verify?.call(partial);
          session.check();
          if (!_canSyncFile(remotePath, localPath)) {
            throw StateError('File sync disabled');
          }
          // A manual import or another transfer may have finished meanwhile.
          if (!local.existsSync()) {
            partial.renameSync(localPath);
          } else if (expected != null) {
            throw SyncPreconditionFailedException(remotePath);
          }
        } finally {
          if (await partial.exists()) await partial.delete();
        }
      });

  Future<List<RemoteFile>> listRemoteBookFiles() async {
    final client = _syncClient;
    if (client == null || !Prefs().webdavStatus) return [];
    final session = SyncFileSession(client)..check();
    final remoteFiles = await client.safeReadDir('/anx/data/file');
    session.check();
    return [
      for (final entry in remoteFiles)
        if (entry.isDir != true && entry.name?.isNotEmpty == true) entry,
    ];
  }

  Future<bool> downloadBook(Book book) async {
    final client = _syncClient;
    if (client == null && Prefs().webdavStatus) {
      ref
          .read(bookDownloadProvider(downloadKey(book, null)).notifier)
          .unavailable();
    }
    if (client == null || !Prefs().webdavStatus || !_canTransferBook(book)) {
      return false;
    }
    _beginFileWork();
    try {
      await _downloadBook(book.copyWith(), SyncFileSession(client));
      return true;
    } catch (_) {
      return false;
    } finally {
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }
  }

  // A file transfer can succeed independently of metadata publication.
  Future<void> _rememberSharedFile(Book book) =>
      _metaStore.rememberSharedBooks([
        SyncKeyBuilder.bookKey(fileMd5: book.md5, filePath: book.filePath),
      ]);

  Future<void> _checkBook(Book book, SyncFileSession session) async {
    final current = await bookDao.selectBookById(book.id);
    session.check();
    if (book.isDeleted ||
        current.isDeleted ||
        current.filePath != book.filePath ||
        current.md5 != book.md5 ||
        !_canSyncFile(book.filePath)) {
      throw StateError('Book changed or sync disabled');
    }
  }

  final _releasing = <String>{};

  Future<void> releaseBook(
    Book source, {
    Future<bool> Function(int bytes, String destination)? confirmUpload,
  }) async {
    final client = _syncClient;
    final book = source.copyWith();
    if (client == null ||
        !Prefs().webdavStatus ||
        !_canTransferBook(book) ||
        !_releasing.add(book.filePath)) {
      return;
    }
    final session = SyncFileSession(client);
    _beginFileWork();
    try {
      final file = syncFilePath(book.filePath, 'file');
      final local = io.File(getBasePath(file));
      final path = 'anx/data/$file';
      final original = await local.stat();
      if (original.type != io.FileSystemEntityType.file || original.size < 1) {
        throw const io.FileSystemException('No local file to verify');
      }
      // Do not upload or release a different edition under the saved name.
      final conversion = await session.verifyCopy(book, local);
      await _checkBook(book, session);
      var remote = await client.readProps(path);
      session.check();
      if (remote == null) {
        // A missing object always requires separate approval. Use the same
        // account and edition that were inspected before displaying the prompt.
        if (confirmUpload == null) return;
        final base = Uri.tryParse(client.config['url']?.toString() ?? '');
        if (base == null ||
            !base.hasAuthority ||
            !['https', 'http'].contains(base.scheme)) {
          throw const FormatException('Invalid sync destination');
        }
        // Never show userinfo, paths with embedded tokens or query parameters.
        final target = '${base.origin}/…/anx/data/file/';
        if (!await confirmUpload(original.size, target)) return;
        await _checkBook(book, session);
        final current = await local.stat();
        if (current.type != original.type ||
            current.size != original.size ||
            current.modified != original.modified ||
            current.changed != original.changed) {
          throw const io.FileSystemException(
              'Local copy changed during confirmation');
        }
        if (conversion != null) {
          await _checkBook(book, session);
          await session.publishConversion(book, conversion);
        }
        await _checkBook(book, session);
        await _uploadMissingFile(local.path, path);
        await _rememberSharedFile(book);
        session.check();
        remote = await client.readProps(path);
      }
      session.check();
      if (remote == null ||
          remote.isDir == true ||
          SyncClientBase.normalizeEtag(remote.eTag) == null ||
          remote.eTag!.trimLeft().toLowerCase().startsWith('w/') ||
          (remote.size != null &&
              remote.size! > 0 &&
              remote.size != original.size) ||
          !_canSyncFile(book.filePath)) {
        throw const io.FileSystemException(
            'Cloud copy unavailable or incomplete');
      }
      final cloudDigest = await client.bookSha256(path, eTag: remote.eTag);
      final localDigest = await sha256.bind(local.openRead()).first;
      if (localDigest.toString() != cloudDigest) {
        throw const io.FileSystemException(
            'Cloud copy differs from local file');
      }
      await session.rememberCopy(book, cloudDigest);
      await _rememberSharedFile(book);
      session.check();
      final checked = await client.readProps(path);
      final shared = await bookDao.querySingle(BookDao.table,
          columns: ['id'],
          mapper: (row) => row['id'],
          where: "id <> ? AND replace(file_path, char(92), '/') = ?",
          whereArgs: [book.id, file]);
      await _checkBook(book, session);
      final latest = local.statSync();
      if (shared != null ||
          checked == null ||
          checked.isDir == true ||
          checked.eTag != remote.eTag ||
          checked.size != remote.size ||
          latest.size != original.size ||
          latest.modified != original.modified ||
          latest.changed != original.changed) {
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
        final l10n = L10n.of(context);
        if (e is UnverifiedTextConversion) {
          AnxToast.show(l10n.bookSyncStatusUnverifiedText, duration: 8000);
        } else {
          AnxToast.show(l10n.bookSyncStatusReleaseKept);
        }
      }
    } finally {
      _releasing.remove(book.filePath);
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }
  }

  Future<void> downloadMultipleBooks(List<int> bookIds) async {
    final client = _syncClient;
    if (client == null || !Prefs().webdavStatus) return;
    final session = SyncFileSession(client);
    int successCount = 0;
    int failCount = 0;
    int skipped = 0;
    _beginFileWork();
    try {
      session.check();
      await client.ping();
      for (final bookId in bookIds) {
        session.check();
        try {
          final book = await bookDao.selectBookById(bookId);
          if (!_canSyncFile(book.filePath)) {
            skipped++;
            continue;
          }
          await _downloadBook(book, session);
          successCount++;
        } catch (error) {
          if (!session.isCurrent ||
              SyncFailure.classify(error) == SyncFailure.access) {
            rethrow;
          }
          failCount++;
        }
      }
    } catch (error) {
      failCount = bookIds.length - successCount - skipped;
      AnxLog.warning('Stopped batch download (${error.runtimeType})');
    } finally {
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }

    final context = navigatorKey.currentContext;
    if (context == null || !context.mounted || !session.isCurrent) return;
    final l10n = L10n.of(context);
    final report = [
      if (successCount + failCount > 0 || bookIds.isEmpty)
        l10n.webdavBatchDownloadFinishedReport(successCount, failCount),
      if (skipped > 0) l10n.syncComicFilesDisabled,
    ].join('\n');
    AnxToast.show(report);
  }

  Future<void> _downloadBook(Book book, SyncFileSession session) {
    final key = downloadKey(book, session.client);
    return ref
        .read(bookDownloadProvider(key).notifier)
        .track((progress) => _receiveBook(book, session, progress));
  }

  Future<void> _receiveBook(
      Book book, SyncFileSession session, ProgressCallback progress) async {
    final file = syncFilePath(book.filePath, 'file');
    final local = io.File(getBasePath(file));
    final path = 'anx/data/$file';
    try {
      if (local.existsSync()) {
        await session.verifyCopy(book, local);
        await _checkBook(book, session);
        return;
      }
      await _checkBook(book, session);
      final remote = await session.client.readProps(path);
      session.check();
      if (remote == null || remote.isDir == true) {
        throw io.PathNotFoundException(
            path, const io.OSError('Missing remote book'));
      }
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(
            L10n.of(context).bookSyncStatusDownloadingBook(syncFileName(file)));
      }
      progress(0, remote.size ?? 0);
      await downloadFile(path, local.path,
          expected: remote,
          onProgress: (received, total) =>
              progress(received, total > 0 ? total : remote.size ?? 0),
          verify: (partial) async {
            await session.verifyCopy(book, partial, downloaded: true);
            await _checkBook(book, session);
          });
      await _rememberSharedFile(book);
    } catch (e) {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted && session.isCurrent) {
        final l10n = L10n.of(context);
        if (e is UnverifiedTextConversion) {
          AnxToast.show(l10n.bookSyncStatusUnverifiedText, duration: 8000);
        } else {
          AnxToast.show(switch (e) {
            FormatException() ||
            SyncPreconditionFailedException() =>
              l10n.bookSyncStatusFileMismatch,
            io.PathNotFoundException() => l10n.bookSyncStatusBookNotFoundRemote,
            _ => l10n.bookSyncStatusDownloadFailed,
          });
        }
      }
      AnxLog.warning('Failed to download book (${e.runtimeType})');
      rethrow;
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

      await showDialog<void>(
        context: navigatorKey.currentContext!,
        builder: (context) => AlertDialog(
          title: Text(L10n.of(context).databaseBackupManagement),
          scrollable: true,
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
                        final fileName = basename(backup);
                        final timestamp = fileName
                            .replaceAll('backup_database_', '')
                            .replaceAll('.db', '');

                        return ListTile(
                          title: Text(timestamp),
                          trailing: ElevatedButton(
                            onPressed: () async {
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
      AnxToast.show(L10n.of(navigatorKey.currentContext!).commonFailed);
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
            remapLocalTranslations: true,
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
      final t = L10n.of(navigatorKey.currentContext!);
      AnxToast.show(e is StateError && e.message == t.restoreBusy
          ? t.restoreBusy
          : t.commonFailed);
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
