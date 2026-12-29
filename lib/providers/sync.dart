import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/providers/bgimg.dart';
import 'package:anx_reader/providers/ai_history.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/providers/tb_groups.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/recently_deleted.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_progress.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/provider_settings_sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_change_monitor.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:anx_reader/service/sync/cloud/cloud_book_files.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show imageCache;
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart';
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

final syncV2HistoryProvider =
    FutureProvider.autoDispose.family<List<SyncV2Report>, String?>(
  (ref, account) => SyncV2Report.history(Sync()._storeFor(account)),
);

// Separate from the last completed sync report. The live event stream can
// lose access while there is no sync in progress.
final cloudAuthRevokedProvider = StateProvider<bool>((ref) => false);

final _manualSyncPending = StateProvider<bool>((ref) => false);

Future<void> requestManualSync(WidgetRef ref) async {
  final pending = ref.read(_manualSyncPending.notifier);
  if (pending.state || ref.read(syncProvider).isSyncing) return;
  pending.state = true;
  try {
    await ref
        .read(syncProvider.notifier)
        .syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
  } catch (error) {
    AnxLog.warning('Manual sync failed (${error.runtimeType})');
    final context = navigatorKey.currentContext;
    if (context != null && context.mounted) {
      AnxToast.show(L10n.of(context).syncV2Failed);
    }
  } finally {
    if (pending.mounted) pending.state = false;
  }
}

class LibraryRestoreUnavailable extends StateError {
  LibraryRestoreUnavailable() : super('Local library restore unavailable');
}

@Riverpod(keepAlive: true)
class Sync extends _$Sync {
  static final Sync _instance = Sync._internal();

  factory Sync() => _instance;

  Sync._internal();

  final _stores = <String?, SyncMetaStore>{};
  SyncMetaStore get _metaStore => _storeFor(Prefs().syncAccountScope);

  SyncMetaStore _storeFor(String? account) {
    return _stores.putIfAbsent(
      account,
      () => SyncMetaStore(accountScope: account),
    );
  }

  DateTime? _lastAutoSyncAt;
  String? _lastFileSyncScope;
  String? _lastSyncError;
  CloudSyncResult? _lastCloudResult;

  final _progressSession = CloudProgressSession();
  (CloudSyncClient, bool, String, String)? _reconciled;
  bool _queuedEvent = false;
  CloudSseSubscription? _sseSubscription;
  Timer? _sseDebounce;
  Timer? _retryTimer;
  int _networkRetries = 0;
  int _streamRevision = 0;

  String? get lastSyncError => _lastSyncError;
  CloudSyncResult? get lastCloudResult => _lastCloudResult;
  bool get isAuthRevoked => ref.read(cloudAuthRevokedProvider);

  void _accessLost() {
    stopEventStream();
    CloudServiceProfile.accessLost();
    ref.read(cloudAuthRevokedProvider.notifier).state = true;
  }

  final SyncRequestQueue _syncQueue = SyncRequestQueue();
  bool _syncInFlight = false;
  int _activeStandaloneFileTransfers = 0;
  bool get busyWithLibrary =>
      _syncInFlight || _activeStandaloneFileTransfers > 0 || state.isSyncing;
  Completer<void>? _idleCompleter;

  final _activeTransfers = <String, SyncDirection>{};
  final _releasing = <String>{};

  @visibleForTesting
  Future<void> Function()? testSyncAbortedHandler;

  @visibleForTesting
  ModelInstall? testModelInstall;

  @visibleForTesting
  Future<void> closeSyncV2StoreForTesting() async {
    stopEventStream();
    await _closeStores();
  }

  Future<void> _closeStores() async {
    _progressSession.invalidate();
    _reconciled = null;
    for (final store in _stores.values) {
      await store.close();
    }
    _stores.clear();
  }

  bool isFileActive(String filePath, SyncDirection direction) {
    final norm = syncFileName(filePath);
    return _activeTransfers[norm] == direction;
  }

  void _setFileActive(String filePath, SyncDirection? direction) {
    final norm = syncFileName(filePath);
    if (direction == null) {
      _activeTransfers.remove(norm);
    } else {
      _activeTransfers[norm] = direction;
    }
    try {
      ref.read(syncStatusProvider.notifier).refreshTransfers();
    } catch (_) {}
  }

  void _beginFileWork() {
    _activeStandaloneFileTransfers++;
    changeState(state.copyWith(isSyncing: true));
  }

  void _endFileWork() {
    if (_activeStandaloneFileTransfers > 0) _activeStandaloneFileTransfers--;
    changeState(
      state.copyWith(
        isSyncing: _syncInFlight || _activeStandaloneFileTransfers > 0,
      ),
    );
    _drainNextQueuedSyncIfIdle();
  }

  @override
  SyncStateModel build() {
    var account = Prefs().syncAccountScope;
    var token = Prefs().cloudSyncConfig['token'];
    void checkAccount() {
      final current = Prefs().syncAccountScope;
      final nextToken = Prefs().cloudSyncConfig['token'];
      if (account == current && token == nextToken) return;
      account = current;
      token = nextToken;
      ref.read(cloudAuthRevokedProvider.notifier).state = false;
      stopEventStream();
      _syncQueue.clear();
      _queuedEvent = false;
      _progressSession.invalidate();
      _reconciled = null;
      _lastAutoSyncAt = null;
      _lastFileSyncScope = null;
      _lastCloudResult = null;
      _lastSyncError = null;
      ref.invalidate(syncV2ReportProvider);
      ref.invalidate(syncV2HistoryProvider);
      if (Prefs().cloudSyncEnabled && Prefs().autoSync && _syncClient != null) {
        unawaited(startEventStream());
      }
    }

    Prefs().addListener(checkAccount);
    ref.onDispose(() {
      stopEventStream();
      Prefs().removeListener(checkAccount);
    });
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

  CloudSyncClient? get _syncClient {
    if (LibraryWorkspace.transferBlocked) return null;
    if (SyncClientFactory.currentClient == null) {
      SyncClientFactory.initializeCurrentClient();
    }
    return SyncClientFactory.currentClient;
  }

  Future<void> init() async {
    final client = _syncClient;
    if (client == null) {
      AnxLog.info('Anx Cloud: no server configured');
      return;
    }
    AnxLog.info('Anx Cloud: initialized (${client.baseUrl})');
    if (Prefs().cloudSyncEnabled && Prefs().autoSync) {
      await startEventStream();
    }
  }

  /// Starts the live SSE stream to receive near-instant cross-device updates.
  Future<void> startEventStream() async {
    stopEventStream();
    final revision = _streamRevision;
    final client = _syncClient;
    // A final flush can finish after pause closed the event socket.
    // Wait for resume instead of reviving it in the background.
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (client == null ||
        !Prefs().autoSync ||
        !Prefs().cloudSyncEnabled ||
        isAuthRevoked ||
        lifecycle == AppLifecycleState.paused ||
        lifecycle == AppLifecycleState.hidden) return;
    final lastSeq =
        int.tryParse(await _metaStore.getKv(CloudSyncEngine.kvLastSeq) ?? '') ??
            0;
    if (_streamRevision != revision) return;
    // The stream only carries change notifications. Its dedicated socket
    // survives a reduction of transfer permissions on the same account.
    final active = _syncClient;
    if (active == null ||
        active.token != client.token ||
        active.libraryId != client.libraryId ||
        active.generation != client.generation ||
        active.baseUrl != client.baseUrl) {
      return;
    }
    _sseSubscription = active.subscribeEvents(
      since: lastSeq,
      onEvent: (event) {
        if (!Prefs().cloudSyncEnabled || !Prefs().autoSync || isAuthRevoked) {
          return;
        }
        // Limit the wait from the first event, even during a long burst.
        if (_sseDebounce?.isActive ?? false) return;
        _sseDebounce = Timer(const Duration(milliseconds: 350), () {
          unawaited(
            syncData(
              SyncDirection.both,
              null,
              trigger: SyncTrigger.auto,
              bypassCooldown: true,
            ),
          );
        });
      },
      onAuthRevoked: () {
        _lastSyncError = 'Cloud library access lost';
        _accessLost();
        AnxLog.warning('Anx Cloud: SSE rejected (access lost)');
      },
    );
  }

  // A single HTTP request may fail while SSE stays connected. No reconnect
  // or device event will wake an outstanding local edit in that case.
  void _scheduleNetworkRetry(CloudSyncClient client) {
    const delays = [2, 5, 15];
    if (_networkRetries >= delays.length ||
        _sseSubscription == null ||
        !Prefs().autoSync ||
        !Prefs().cloudSyncEnabled ||
        isAuthRevoked) return;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: delays[_networkRetries++]), () {
      _retryTimer = null;
      if (_sseSubscription != null &&
          Prefs().autoSync &&
          Prefs().cloudSyncEnabled &&
          !isAuthRevoked &&
          identical(client, _syncClient)) {
        unawaited(syncData(SyncDirection.both, null, bypassCooldown: true));
      }
    });
  }

  void stopEventStream() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _networkRetries = 0;
    _streamRevision++;
    _sseDebounce?.cancel();
    _sseDebounce = null;
    _sseSubscription?.close();
    _sseSubscription = null;
  }

  Future<bool> shouldSync({bool isManual = false}) async {
    if (!Prefs().cloudSyncEnabled) return false;
    if (isAuthRevoked && !isManual) return false;

    if (Prefs().onlySyncWhenWifi &&
        !(await Connectivity().checkConnectivity())
            .contains(ConnectivityResult.wifi)) {
      if (Prefs().syncCompletedToast && navigatorKey.currentContext != null) {
        AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavOnlyWifi);
      }
      return false;
    }
    return true;
  }

  Future<void> syncData(
    SyncDirection direction,
    WidgetRef? ref, {
    SyncTrigger trigger = SyncTrigger.auto,
    bool bypassCooldown = false,
  }) async {
    final client = _syncClient;
    if (client == null) {
      AnxLog.info('Anx Cloud: no client configured');
      return;
    }
    if (trigger == SyncTrigger.auto && !Prefs().autoSync) {
      return;
    }

    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      if (bypassCooldown) _queuedEvent = true;
      _syncQueue.enqueue(
        direction,
        trigger,
        enqueuedAtRevision:
            PdfPersistenceCoordinator.instance.committedLocalRevision,
      );
      return;
    }

    _syncInFlight = true;
    try {
      await _runCloudSyncLocked(
        client: client,
        trigger: trigger,
        forceBlobSync: trigger == SyncTrigger.manual,
        bypassCooldown: bypassCooldown,
      );
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> _runCloudSyncLocked({
    required CloudSyncClient client,
    required SyncTrigger trigger,
    required bool forceBlobSync,
    bool bypassCooldown = false,
  }) async {
    final store = _metaStore;
    bool current() =>
        identical(client, _syncClient) &&
        store.accountScope == Prefs().syncAccountScope;

    final pdfFlushed =
        await PdfPersistenceCoordinator.instance.flushBeforeSync();
    if (!pdfFlushed) {
      AnxLog.warning('Anx Cloud: paused due to pending PDF local write');
      return;
    }

    if (!(await shouldSync(isManual: trigger == SyncTrigger.manual)) ||
        !current()) {
      return;
    }

    final fileScope = Prefs().comicFileSyncScope ?? '';
    var changeSnapshot = SyncChangeMonitor.instance.capture();
    final hasLocalWork = changeSnapshot.hasChanges ||
        (_lastFileSyncScope != null && _lastFileSyncScope != fileScope) ||
        SyncDirtyTracker.instance.hasUnsyncedChanges ||
        PdfPersistenceCoordinator.instance.hasUnuploadedLocalCommit;

    if (trigger == SyncTrigger.auto &&
        !bypassCooldown &&
        !hasLocalWork &&
        _lastAutoSyncAt != null &&
        DateTime.now().difference(_lastAutoSyncAt!) <
            const Duration(seconds: 15)) {
      return;
    }

    // A user action or an earlier event already retries the pending work.
    _retryTimer?.cancel();
    _retryTimer = null;
    final snapshotPdfRev =
        PdfPersistenceCoordinator.instance.committedLocalRevision;
    final snapshotDirtyRev = SyncDirtyTracker.instance.localRevision;

    changeState(state.copyWith(
      direction: SyncDirection.both,
      isSyncing: true,
      fileName: 'Anx Cloud',
      count: 0,
      total: 0,
    ));

    FolderNameTaken? folderConflict;
    final shouldToast =
        trigger == SyncTrigger.manual && Prefs().syncCompletedToast;
    if (shouldToast && navigatorKey.currentContext != null) {
      AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavSyncing);
    }

    final modules = <SyncV2Module, SyncV2Status>{
      SyncV2Module.library: SyncV2Status.skipped,
      SyncV2Module.manifest: SyncV2Status.skipped,
      SyncV2Module.files: SyncV2Status.skipped,
      SyncV2Module.aiHistory:
          Prefs().syncAiHistory ? SyncV2Status.skipped : SyncV2Status.disabled,
      SyncV2Module.settings: (Prefs().syncGeneralSettings ||
              Prefs().syncAppearanceSettings ||
              PreferenceAccess.current().active.isNotEmpty)
          ? SyncV2Status.skipped
          : SyncV2Status.disabled,
      SyncV2Module.vectors:
          VectorSettings.enabled ? SyncV2Status.skipped : SyncV2Status.disabled,
      for (final kind in ReadingData.values)
        kind.module: ReadingData.enabled.contains(kind)
            ? SyncV2Status.skipped
            : SyncV2Status.disabled,
    };
    final errors = <SyncV2Module, SyncFailure>{};
    final failedFiles = <String, SyncFailure>{};
    final uploaded = <SyncV2Module>{};
    final applied = <SyncV2Module>{};
    VectorSummary? vectors;

    _lastCloudResult = null;
    _lastSyncError = null;
    var booksMerged = 0;
    var notesMerged = 0;
    var readingTimeCellsUpdated = 0;
    var remotePushed = false;
    var progressOnly = false;
    var changes = const <SyncBookChange>[];

    try {
      final localDb = await DBHelper().database;
      final baseDocs = await getAnxDocumentsPath();
      final selection = (
        client,
        Prefs().syncAiHistory,
        fileScope,
        ReadingData.enabled.map((kind) => kind.name).join(',')
      );

      final shortcut = !forceBlobSync &&
          selection == _reconciled &&
          !changeSnapshot.hasChanges &&
          (!Prefs().syncAiHistory ||
              !SyncDirtyTracker.instance.isAiHistoryDirty) &&
          (modules[SyncV2Module.settings] == SyncV2Status.disabled ||
              !SyncDirtyTracker.instance.isSettingsDirty) &&
          !VectorSettings.enabled;
      final engine = CloudSyncEngine(
        metaStore: store,
        resolveBasePath: (rel) async => getBasePath(rel),
      );
      final result = await engine.runSync(
        client: client,
        localDb: localDb,
        options: CloudSyncOptions(
          syncBookBlobs: true,
          syncCovers: true,
          allowComicFiles: Prefs().syncComicFiles,
          baseDirPath: baseDocs,
          progressSession: _progressSession,
          tryProgress: shortcut,
        ),
      );
      if (!current()) return;

      progressOnly = result.progressOnly;
      _lastCloudResult = result;
      folderConflict = result.folderConflict;
      _lastSyncError = result.errorMessage;
      booksMerged = result.booksMerged;
      notesMerged = result.notesMerged;
      readingTimeCellsUpdated = result.readingTimeCellsUpdated;
      remotePushed = result.remotePushed;
      changes = result.changes;
      failedFiles.addAll(result.failedFiles);

      if (!result.success && result.failure != null) {
        if (result.failure == SyncFailure.access) {
          _accessLost();
        }
        modules[SyncV2Module.library] = SyncV2Status.failed;
        errors[SyncV2Module.library] = result.failure!;
      } else {
        modules[SyncV2Module.library] = SyncV2Status.completed;
        modules[SyncV2Module.manifest] = SyncV2Status.completed;
        if (result.remotePushed) uploaded.add(SyncV2Module.library);
        if (result.localDbChanged) applied.add(SyncV2Module.library);
        _sseSubscription?.updateCursor(result.lastSeq);
        if (_sseSubscription == null && Prefs().autoSync) {
          unawaited(startEventStream());
        }

        if (failedFiles.isNotEmpty) {
          modules[SyncV2Module.files] = SyncV2Status.failed;
          errors[SyncV2Module.files] = failedFiles.values.first;
        } else {
          modules[SyncV2Module.files] = SyncV2Status.completed;
          if (result.booksUploaded > 0 || result.coversUploaded > 0) {
            uploaded.add(SyncV2Module.files);
          }
          if (result.coversDownloaded > 0) {
            applied.add(SyncV2Module.files);
          }
        }

        // Refresh UI providers when local DB changed.
        await RecentlyDeleted(localDb).reconcile(cloudReconciled: true);
        if (result.localDbChanged) {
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
            AnxLog.info('CloudSync: failed to refresh bookshelf providers: $e');
          }
        }

        // Optional modules (non-fatal to core sync)
        final deviceId = await store.getOrCreateDeviceId();
        final clock = await store.loadClock();

        // Only a complete, successful reconciliation in this process can
        // supply a baseline. The server independently checks the change log.
        if (result.progressOnly) {
          for (final m in modules.keys) {
            if (modules[m] == SyncV2Status.skipped) {
              modules[m] = SyncV2Status.completed;
            }
          }
        }
        // AI History
        if (!result.progressOnly && Prefs().syncAiHistory && current()) {
          try {
            final books = await bookDao.selectBooks();
            final idToKey = <int, String>{};
            final keyToId = <String, int>{};
            for (final b in books) {
              final k = SyncKeyBuilder.bookKey(
                fileMd5: b.md5,
                filePath: b.filePath,
                title: b.title,
              );
              idToKey[b.id] = k;
              keyToId[k] = b.id;
            }
            await SyncOptionalModules.syncAiHistory(
              client: client,
              metaStore: store,
              localDeviceId: deviceId,
              localBookIdToKey: idToKey,
              bookKeyToLocalId: keyToId,
              onUploaded: () => uploaded.add(SyncV2Module.aiHistory),
              onApplied: () {
                applied.add(SyncV2Module.aiHistory);
                ref.invalidate(aiHistoryProvider);
              },
            );
            modules[SyncV2Module.aiHistory] = SyncV2Status.completed;
          } catch (e) {
            modules[SyncV2Module.aiHistory] = SyncV2Status.failed;
            errors[SyncV2Module.aiHistory] = SyncFailure.classify(e);
          }
        }

        // Reading Data (roles, skills, chapters, replacements, OCR, memories)
        final readingScope = ReadingData.account;
        if (!result.progressOnly &&
            readingScope != null &&
            ReadingData.enabled.isNotEmpty) {
          final rdSync = ReadingDataSync(store);
          for (final kind in ReadingData.enabled) {
            if (!current()) break;
            try {
              await rdSync.sync(
                account: readingScope,
                kind: kind,
                client: client,
                device: deviceId,
                onUploaded: () => uploaded.add(kind.module),
                onApplied: () => applied.add(kind.module),
              );
              modules[kind.module] = SyncV2Status.completed;
            } catch (e) {
              modules[kind.module] = SyncV2Status.failed;
              errors[kind.module] = SyncFailure.classify(e);
            }
          }
        }

        // Settings & Grouped Preferences
        final access = PreferenceAccess.current();
        if (!result.progressOnly &&
            (Prefs().syncGeneralSettings ||
                Prefs().syncAppearanceSettings ||
                access.active.isNotEmpty) &&
            current()) {
          try {
            if (Prefs().syncGeneralSettings || Prefs().syncAppearanceSettings) {
              await SyncOptionalModules.syncSettings(
                client: client,
                metaStore: store,
                clock: clock,
                localDeviceId: deviceId,
                syncGeneral: Prefs().syncGeneralSettings,
                syncApiKeys: Prefs().syncAiApiKeys,
                syncAppearance: Prefs().syncAppearanceSettings,
                access: access,
                onUploaded: () => uploaded.add(SyncV2Module.settings),
                onApplied: () => applied.add(SyncV2Module.settings),
                applyLocalPrefsEntries: (entries) async {
                  if (!current())
                    throw StateError('Cloud sync account changed');
                  final monitor = SyncChangeMonitor.instance;
                  final keys = entries.keys.toSet();
                  final before = monitor.capture(except: keys);
                  await Prefs().applyPrefsBackupMap(entries);
                  changeSnapshot =
                      monitor.afterPull(changeSnapshot, before, keys);
                  if (entries.keys.any((key) =>
                      key == 'aiProviders' ||
                      key == 'selectedAiService' ||
                      key.startsWith(aiDefaultModelPrefix) ||
                      key.startsWith('aiRoute_') ||
                      key.startsWith('aiConfig_'))) {
                    ref.invalidate(aiProvidersProvider);
                  }
                },
              );
            }
            if (access.active.isNotEmpty) {
              await PreferenceSync(store, access).sync(
                client: client,
                onAssetConflict: (path) {
                  failedFiles[path] = SyncFailure.conflict;
                  modules[SyncV2Module.files] = SyncV2Status.failed;
                  errors[SyncV2Module.files] = SyncFailure.conflict;
                },
                clock: clock,
                device: deviceId,
                database: localDb,
                onUploaded: () => uploaded.add(SyncV2Module.settings),
                onApplied: () => applied.add(SyncV2Module.settings),
                apply: (keys, write) async {
                  if (!current())
                    throw StateError('Cloud sync account changed');
                  final monitor = SyncChangeMonitor.instance;
                  final before = monitor.capture(except: keys);
                  await write();
                  changeSnapshot =
                      monitor.afterPull(changeSnapshot, before, keys);
                  if (keys.any((k) =>
                      k == 'aiProviders' ||
                      k == 'selectedAiService' ||
                      k.startsWith(aiDefaultModelPrefix) ||
                      k.startsWith('aiRoute_'))) {
                    ref.invalidate(aiProvidersProvider);
                  }
                },
              );
            }
            await store.saveClock(clock);
            modules[SyncV2Module.settings] = SyncV2Status.completed;
          } catch (e) {
            modules[SyncV2Module.settings] = SyncV2Status.failed;
            errors[SyncV2Module.settings] = SyncFailure.classify(e);
          } finally {
            if (current() && applied.contains(SyncV2Module.settings)) {
              ref.invalidate(bgimgProvider);
            }
          }
        }

        // Vector Cloud Indexes
        if (VectorSettings.enabled &&
            current() &&
            !VectorJobs.instance.running) {
          try {
            final jobs = VectorJobs.instance;
            vectors = await jobs.sync(
              VectorCloud(client),
              await selectedLocalModel(installer: testModelInstall),
            );
            if (vectors != null) {
              if (vectors.sent > 0) uploaded.add(SyncV2Module.vectors);
              if (vectors.received > 0) applied.add(SyncV2Module.vectors);
              if (vectors.failed > 0) {
                modules[SyncV2Module.vectors] = SyncV2Status.failed;
                errors[SyncV2Module.vectors] =
                    jobs.error ?? SyncFailure.unknown;
              } else if (!vectors.blocked && !vectors.paused) {
                modules[SyncV2Module.vectors] = SyncV2Status.completed;
              }
            }
          } catch (e) {
            modules[SyncV2Module.vectors] = SyncV2Status.failed;
            errors[SyncV2Module.vectors] = SyncFailure.classify(e);
          }
        }

        if (!current()) return;
        if (errors.containsValue(SyncFailure.access) ||
            failedFiles.containsValue(SyncFailure.access)) {
          _accessLost();
        }
        _reconciled = result.success && errors.isEmpty ? selection : null;
        if (_reconciled != null) _progressSession.reconciled();
        _lastAutoSyncAt = DateTime.now();
        _lastFileSyncScope = fileScope;
        SyncDirtyTracker.instance.markSyncedUpTo(snapshotDirtyRev,
            clearAiHistory:
                modules[SyncV2Module.aiHistory] == SyncV2Status.completed,
            clearSettings:
                modules[SyncV2Module.settings] == SyncV2Status.completed);
        // The reader can turn several more pages while a receipt is in
        // flight. Queue just one follow-up for the latest committed position.
        if (progressOnly && SyncDirtyTracker.instance.isCoreDirty) {
          await syncData(SyncDirection.both, null);
        }
        PdfPersistenceCoordinator.instance
            .markLocalCommitUploaded(snapshotPdfRev);
        SyncChangeMonitor.instance.published(changeSnapshot, modules);
        Prefs().lastUploadBookDate = DateTime.now();
      }
    } catch (error) {
      if (!current()) return;
      _reconciled = null;
      final failure = SyncFailure.classify(error);
      if (failure == SyncFailure.access) {
        _accessLost();
      }
      _lastSyncError = error.toString();
      modules[SyncV2Module.library] = SyncV2Status.failed;
      errors[SyncV2Module.library] = failure;
    } finally {
      if (current()) {
        if (trigger == SyncTrigger.auto &&
            errors.containsValue(SyncFailure.network)) {
          _scheduleNetworkRetry(client);
        } else {
          _networkRetries = 0;
        }
        final report = SyncV2Report(
          completedAt: DateTime.now(),
          modules: modules,
          trigger: trigger,
          vectors: vectors,
          errors: errors,
          failedFiles: failedFiles,
          uploaded: uploaded,
          applied: applied,
          changes: changes,
          booksMerged: booksMerged,
          notesMerged: notesMerged,
          readingTimeCellsUpdated: readingTimeCellsUpdated,
          remoteStateUploaded: remotePushed,
        );
        try {
          await report.save(store);
        } catch (_) {}
        ref.invalidate(syncV2ReportProvider);
        ref.invalidate(syncV2HistoryProvider);
        ref.invalidate(deletionReviewProvider);
        ref.invalidate(readingConflictsProvider);
        ref.invalidate(providerSyncCountsProvider);
        // A page turn cannot change file availability. Keep the last known
        // directory until the library sync succeeds. Otherwise a lost
        // progress receipt triggers a second, full-library request.
        if (!progressOnly &&
            modules[SyncV2Module.library] == SyncV2Status.completed) {
          ref.invalidate(syncStatusProvider);
        }

        if (shouldToast && navigatorKey.currentContext != null) {
          final l10n = L10n.of(navigatorKey.currentContext!);
          AnxToast.show(report.success
              ? l10n.webdavSyncComplete
              : folderConflict?.message(l10n) ?? l10n.syncV2Failed);
        }
      }

      changeState(state.copyWith(
        isSyncing: _activeStandaloneFileTransfers > 0,
        fileName: '',
        count: 0,
        total: 0,
      ));
    }
  }

  // ---- Remote Files & On-Demand Book Downloads ----

  Future<Map<String, CloudBookBlobInfo>> listRemoteBookBlobs() async {
    final client = _syncClient;
    if (client == null || !Prefs().cloudSyncEnabled) return {};
    final entries = await client.listBooks();
    final map = <String, CloudBookBlobInfo>{
      for (final e in entries) e.record.bookKey: e.blob,
    };
    await CloudSyncEngine.saveCachedBookBlobs(_metaStore, map);
    return map;
  }

  bool _canTransferBook(Book book) => !book.isComic || Prefs().syncComicFiles;

  Future<bool> downloadBook(Book book) async {
    final client = _syncClient;
    if (client == null && Prefs().cloudSyncEnabled) {
      ref
          .read(bookDownloadProvider(downloadKey(book, null)).notifier)
          .unavailable();
    }
    if (client == null ||
        !Prefs().cloudSyncEnabled ||
        !_canTransferBook(book)) {
      return false;
    }
    _beginFileWork();
    try {
      final session = SyncFileSession(client);
      final edition = book.copyWith();
      await _downloadBook(edition, session);
      await _applyDownloadedSettings(session, [edition]);
      return true;
    } catch (_) {
      return false;
    } finally {
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }
  }

  Future<void> downloadMultipleBooks(List<int> bookIds) async {
    final client = _syncClient;
    if (client == null || !Prefs().cloudSyncEnabled) return;
    final session = SyncFileSession(client);
    var successCount = 0;
    var failCount = 0;
    var skipped = 0;
    final received = <Book>[];
    _beginFileWork();
    try {
      session.check();
      await client.ping();
      for (final bookId in bookIds) {
        session.check();
        try {
          final book = await bookDao.selectBookById(bookId);
          if (!_canTransferBook(book)) {
            skipped++;
            continue;
          }
          await _downloadBook(book, session);
          received.add(book);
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
      await _applyDownloadedSettings(session, received);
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

  // Concurrent file transfers may finish together. Serialize updates of the
  // account's book register and keep the file lock until the settings are ready.
  Future<void> _bookSettingsTail = Future.value();
  Completer<void>? _syncReleased;

  Future<void> _applyDownloadedSettings(
      SyncFileSession session, List<Book> books) {
    if (books.isEmpty || !session.isCurrent) return Future.value();
    return _bookSettingsTail = _bookSettingsTail.then((_) async {
      try {
        // A shelf download may have started while an existing sync was
        // applying settings. Its file lock holds back any subsequent sync.
        if (_syncInFlight) {
          await (_syncReleased ??= Completer<void>()).future;
        }
        if (!session.isCurrent || isAuthRevoked) return;
        final access = PreferenceAccess.current();
        if (!access.enabled(PreferenceGroup.books)) return;
        final changed =
            await PreferenceSync(_metaStore, access).applyDownloaded(
          client: session.client,
          database: await bookDao.database,
          keys: {
            for (final book in books)
              SyncKeyBuilder.bookKey(fileMd5: book.md5, filePath: book.filePath)
          },
          checkSession: session.check,
          apply: (keys, write) async {
            final monitor = SyncChangeMonitor.instance;
            final before = monitor.capture(except: keys);
            await write();
            monitor.acceptPulledSettings(before, keys);
          },
        );
        if (changed && session.isCurrent) ref.invalidate(syncV2ReportProvider);
      } catch (error) {
        // A preferences failure must not turn a verified book into a failed
        // download. Keep its missing entry available for a manual retry.
        if (session.isCurrent) ref.invalidate(syncV2ReportProvider);
        AnxLog.warning('Book settings check failed (${error.runtimeType})');
      }
    });
  }

  Future<void> _downloadBook(Book book, SyncFileSession session) {
    final key = downloadKey(book, session.client);
    return ref
        .read(bookDownloadProvider(key).notifier)
        .track((progress) => _receiveBook(book, session, progress));
  }

  Future<void> _receiveBook(
    Book book,
    SyncFileSession session,
    ProgressCallback progress,
  ) async {
    final file = syncFilePath(book.filePath, 'file');
    final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: book.md5, filePath: book.filePath, title: book.title);
    _setFileActive(book.filePath, SyncDirection.download);
    try {
      session.check();
      final cachedBlobs = await CloudSyncEngine.loadCachedBookBlobs(_metaStore);
      final blob = cachedBlobs[bookKey];
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(
          L10n.of(context).bookSyncStatusDownloadingBook(syncFileName(file)),
        );
      }
      progress(0, blob?.fileSizeBytes ?? 0);

      void onProgress(int received, int total) {
        final effectiveTotal = total > 0 ? total : (blob?.fileSizeBytes ?? 0);
        progress(received, effectiveTotal);
        changeState(state.copyWith(
          direction: SyncDirection.download,
          isSyncing: true,
          fileName: syncFileName(file),
          count: received,
          total: effectiveTotal,
        ));
      }

      await CloudBookFiles(
              session, await bookDao.database, _metaStore, documentPath)
          .download(book, onProgress: onProgress);
    } catch (e) {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted && session.isCurrent) {
        final l10n = L10n.of(context);
        AnxToast.show(switch (e) {
          UnverifiedTextConversion() => l10n.bookSyncStatusUnverifiedText,
          FormatException() => l10n.bookSyncStatusFileMismatch,
          CloudFileMissing() => l10n.bookSyncStatusBookNotFoundRemote,
          _ => l10n.bookSyncStatusDownloadFailed,
        });
      }
      AnxLog.warning('Failed to download book (${e.runtimeType})');
      rethrow;
    } finally {
      _setFileActive(book.filePath, null);
    }
  }

  /// Releases local storage for [source] after verifying Anx Cloud holds the
  /// exact SHA-256 blob (uploading first if confirmed by the user).
  Future<void> releaseBook(
    Book source, {
    Future<bool> Function(int bytes, String destination)? confirmUpload,
  }) async {
    final client = _syncClient;
    final book = source.copyWith();
    if (client == null ||
        !Prefs().cloudSyncEnabled ||
        !_canTransferBook(book) ||
        !_releasing.add(book.filePath)) {
      return;
    }
    final session = SyncFileSession(client);
    _beginFileWork();
    _setFileActive(book.filePath, SyncDirection.upload);
    try {
      final bytes = await CloudBookFiles(
              session, await bookDao.database, _metaStore, documentPath)
          .release(book, confirmUpload: confirmUpload,
              onProgress: (sent, total) {
        changeState(state.copyWith(
            direction: SyncDirection.upload,
            isSyncing: true,
            fileName: syncFileName(book.filePath),
            count: sent,
            total: total));
      });
      if (bytes == 0) return;
      if (!book.isComic) await BookIndex.instance.remove(book.id);
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(L10n.of(context).bookSyncStatusSpaceReleased);
      }
    } catch (e) {
      AnxLog.warning(
          'Could not verify or release local book: ${e.runtimeType}');
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(L10n.of(context).bookSyncStatusReleaseKept);
      }
    } finally {
      _setFileActive(book.filePath, null);
      _releasing.remove(book.filePath);
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }
  }

  Future<ReleaseResult> cleanVerifiedBooks(bool Function() cancelled) async {
    final client = _syncClient;
    if (client == null || busyWithLibrary || !Prefs().cloudSyncEnabled) {
      throw StateError('Cloud is unavailable');
    }
    _beginFileWork();
    try {
      final files = CloudBookFiles(SyncFileSession(client),
          await bookDao.database, _metaStore, documentPath);
      return await files.cleanVerified(
          cancelled: cancelled,
          allowComics: Prefs().syncComicFiles,
          afterRelease: (book) async {
            if (!book.isComic) await BookIndex.instance.remove(book.id);
          });
    } finally {
      _endFileWork();
      ref.invalidate(syncStatusProvider);
    }
  }

  Future<void> checkLibraryFiles() async {
    if (!canRunDiagnosticAction) return;
    final client = _syncClient;
    if (client == null) return;
    _syncInFlight = true;
    try {
      await _runCloudSyncLocked(
        client: client,
        trigger: SyncTrigger.manual,
        forceBlobSync: true,
        bypassCooldown: true,
      );
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  // ---- Device Management & Diagnostics ----

  int _deviceListRevision = 0;

  Future<List<SyncKnownDeviceInfo>> listKnownDevices(
      {bool requireOnline = false}) async {
    final client = _syncClient;
    if (client != null && Prefs().cloudSyncEnabled) {
      try {
        final revision = requireOnline ? ++_deviceListRevision : null;
        final devices = await client.listDevices();
        if (!identical(client, SyncClientFactory.currentClient)) {
          throw StateError('Cloud session changed');
        }
        if (!requireOnline) return devices;
        final own = devices
            .where((d) => d.deviceId == client.deviceId && !d.revoked)
            .firstOrNull;
        if (own != null && own.deviceName.isNotEmpty) {
          final store = _metaStore;
          if (await store.getOrCreateDeviceName() != own.deviceName &&
              revision == _deviceListRevision &&
              identical(client, SyncClientFactory.currentClient)) {
            await store.setDeviceName(own.deviceName);
          }
        } else {
          throw StateError('Current device missing');
        }
        return devices;
      } catch (e) {
        if (e is CloudAuthRevokedException &&
            identical(client, SyncClientFactory.currentClient)) {
          _accessLost();
        }
        if (requireOnline) rethrow;
        AnxLog.warning('Anx Cloud: failed to list devices (${e.runtimeType})');
      }
    }
    if (requireOnline) throw StateError('Anx Cloud unavailable');
    return _metaStore.listKnownDevices();
  }

  Future<void> revokeDevice(String deviceId) async {
    final client = _syncClient;
    if (client == null) throw StateError('Anx Cloud unavailable');
    await client.revokeDevice(deviceId);
  }

  Future<List<SyncDiagnosticEntry>> listSyncLogs({int limit = 50}) async {
    return _metaStore.listLogs(limit: limit);
  }

  Future<String> getLocalDeviceId() async {
    final configuredId = Prefs().cloudSyncConfig['deviceId']?.toString().trim();
    if (configuredId != null && configuredId.isNotEmpty) return configuredId;
    return _metaStore.getOrCreateDeviceId();
  }

  Future<String> getLocalDeviceName() => _metaStore.getOrCreateDeviceName();

  Future<void> setLocalDeviceName(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed.length > 80) {
      throw const FormatException('Invalid device name');
    }
    final client = _syncClient;
    if (client == null || !canRunDiagnosticAction || client.deviceId.isEmpty) {
      throw StateError('Anx Cloud unavailable');
    }
    try {
      await client.renameDevice(client.deviceId, trimmed);
    } on CloudAuthRevokedException {
      if (identical(client, SyncClientFactory.currentClient)) _accessLost();
      rethrow;
    }
    if (!identical(client, SyncClientFactory.currentClient)) {
      throw StateError('Cloud session changed');
    }
    // A list request started before the PATCH can arrive after it.
    _deviceListRevision++;
    await _metaStore.setDeviceName(trimmed);
  }

  Future<void> chooseDeletion(DeletionReview review,
      {required bool keep}) async {
    await review.choose(_metaStore, keep: keep);
    ref.invalidate(deletionReviewProvider);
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
        },
      );

  Future<List<PendingReadingItem>> pendingReadingEdits(ReadingData kind) =>
      ReadingDataSync(_metaStore).localEdits(kind);

  Future<void> chooseReadingVersion(
    ReadingConflict conflict,
    String? chosen,
  ) async {
    await ReadingDataSync(_metaStore).resolve(conflict, chosen);
    ref.invalidate(readingConflictsProvider);
    SyncDirtyTracker.instance.markCoreDirty(scheduleDebouncedSync: true);
  }

  Future<void> clearSyncV2History() async {
    await _metaStore.clearReportHistory();
    ref.invalidate(syncV2HistoryProvider);
  }

  bool get canRunDiagnosticAction =>
      Prefs().cloudSyncEnabled &&
      !isAuthRevoked &&
      Prefs().syncAccountScope != null &&
      !_syncInFlight &&
      _activeStandaloneFileTransfers == 0 &&
      !state.isSyncing;

  bool get canResetSyncV2 => canRunDiagnosticAction;

  Future<bool> resetSyncV2Metadata() async {
    if (!canResetSyncV2) return false;
    final store = _metaStore;
    _syncInFlight = true;
    changeState(state.copyWith(isSyncing: true));
    try {
      await store.resetSyncState();
      ref.invalidate(syncV2ReportProvider);
      ref.invalidate(syncV2HistoryProvider);
      _lastAutoSyncAt = null;
      _lastFileSyncScope = null;
      _lastSyncError = null;
      _lastCloudResult = null;
      SyncDirtyTracker.instance.markCoreDirty();
      return true;
    } finally {
      _syncInFlight = false;
      changeState(
        state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0),
      );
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

  // ---- Local Library Restore & Backups ----

  // The check and the hold are synchronous. Database and ZIP restores must
  // both exclude transfers and workspace changes, even after a long preview.
  Future<void> restoreLibrary(Future<void> Function() restore) async {
    if (LibraryWorkspace.cloud ||
        !LibraryWorkspace.beginChange(
            busy: _syncInFlight || _activeStandaloneFileTransfers > 0)) {
      throw LibraryRestoreUnavailable();
    }
    _syncInFlight = true;
    try {
      await DatabaseSyncManager.retainBeforeRestore();
      final store = _metaStore;
      final previous = await store.beginLibraryRestore();
      try {
        await _closeStores();
        if (LibraryWorkspace.cloud || LibraryWorkspace.switching) {
          throw LibraryRestoreUnavailable();
        }
        await restore();
      } catch (_) {
        // _closeStores detached this handle. Rolling back reopens it.
        try {
          await store.rollbackLibraryRestore(previous);
        } finally {
          await store.close();
        }
        rethrow;
      }
      SyncDirtyTracker.instance.markCoreDirty();
    } finally {
      _syncInFlight = false;
      LibraryWorkspace.finishChange();
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<List<String>> getAvailableBackups() async {
    if (LibraryWorkspace.cloud || LibraryWorkspace.transferBlocked) {
      throw LibraryRestoreUnavailable();
    }
    return DatabaseSyncManager.getAvailableBackups();
  }

  Future<void> restoreDatabaseBackup(String backupPath) async {
    if (!(await getAvailableBackups()).contains(backupPath)) {
      throw StateError('Backup is no longer available');
    }
    await restoreLibrary(() async {
      final result = await DatabaseSyncManager.replaceDatabaseSafely(
        sourceDbPath: backupPath,
        localDbPath: join(await getAnxDataBasesPath(), 'app_database.db'),
        remapLocalTranslations: true,
        requireNonEmptyBooks: false,
        isCurrent: () => !LibraryWorkspace.cloud && !LibraryWorkspace.switching,
      );
      if (!result.isSuccess) throw StateError(result.message);
    });
    ref.invalidate(bookListProvider);
    ref.invalidate(groupDaoProvider);
  }

  // ---- Queue Drainage ----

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
    if (_syncInFlight) return;
    _syncReleased?.complete();
    _syncReleased = null;
    if (_activeStandaloneFileTransfers > 0) return;
    final next = _syncQueue.takeNext();
    if (next == null) {
      _notifyIdleIfDone();
      return;
    }
    final bypassCooldown = _queuedEvent;
    _queuedEvent = false;
    unawaited(
      syncData(next.direction, null,
          trigger: next.trigger, bypassCooldown: bypassCooldown),
    );
  }
}
