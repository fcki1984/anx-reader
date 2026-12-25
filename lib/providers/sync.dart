import 'dart:async';
import 'dart:io' as io;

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
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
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
import 'package:anx_reader/utils/task_page.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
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
  bool _authRevoked = false;

  CloudSseSubscription? _sseSubscription;
  Timer? _sseDebounce;

  String? get lastSyncError => _lastSyncError;
  CloudSyncResult? get lastCloudResult => _lastCloudResult;
  bool get isAuthRevoked => _authRevoked;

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
    void checkAccount() {
      final current = Prefs().syncAccountScope;
      if (account == current) return;
      account = current;
      _authRevoked = false;
      stopEventStream();
      _syncQueue.clear();
      _lastAutoSyncAt = null;
      _lastFileSyncScope = null;
      _lastCloudResult = null;
      _lastSyncError = null;
      ref.invalidate(syncV2ReportProvider);
      ref.invalidate(syncV2HistoryProvider);
      if (Prefs().cloudSyncEnabled && _syncClient != null) {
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
    final client = _syncClient;
    if (client == null || !Prefs().cloudSyncEnabled || _authRevoked) return;
    final lastSeq =
        int.tryParse(await _metaStore.getKv(CloudSyncEngine.kvLastSeq) ?? '') ??
            0;
    _sseSubscription = client.subscribeEvents(
      since: lastSeq,
      onEvent: (event) {
        if (!Prefs().cloudSyncEnabled || !Prefs().autoSync || _authRevoked) {
          return;
        }
        _sseDebounce?.cancel();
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
        _authRevoked = true;
        _lastSyncError = 'Device token revoked';
        stopEventStream();
        AnxLog.warning('Anx Cloud: SSE rejected (device token revoked)');
      },
    );
  }

  void stopEventStream() {
    _sseDebounce?.cancel();
    _sseDebounce = null;
    _sseSubscription?.close();
    _sseSubscription = null;
  }

  Future<bool> shouldSync({bool isManual = false}) async {
    if (!Prefs().cloudSyncEnabled) return false;
    if (_authRevoked && !isManual) return false;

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
    if (trigger == SyncTrigger.manual) {
      _authRevoked = false;
    }

    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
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

    final shouldToast =
        trigger == SyncTrigger.manual && Prefs().syncCompletedToast;
    if (shouldToast && navigatorKey.currentContext != null) {
      AnxToast.show(L10n.of(navigatorKey.currentContext!).webdavSyncing);
    }

    final modules = <SyncV2Module, SyncV2Status>{
      SyncV2Module.library: SyncV2Status.skipped,
      SyncV2Module.manifest: SyncV2Status.skipped,
      SyncV2Module.files: SyncV2Status.skipped,
      SyncV2Module.aiHistory: Prefs().syncAiHistory
          ? SyncV2Status.skipped
          : SyncV2Status.disabled,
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
    var changes = const <SyncBookChange>[];

    try {
      final localDb = await DBHelper().database;
      final baseDocs = await getAnxDocumentsPath();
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
        ),
      );
      if (!current()) return;

      _lastCloudResult = result;
      _lastSyncError = result.errorMessage;
      booksMerged = result.booksMerged;
      notesMerged = result.notesMerged;
      readingTimeCellsUpdated = result.readingTimeCellsUpdated;
      remotePushed = result.remotePushed;
      changes = result.changes;
      failedFiles.addAll(result.failedFiles);

      if (!result.success && result.failure != null) {
        if (result.failure == SyncFailure.access) {
          _authRevoked = true;
          stopEventStream();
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
        if (result.localDbChanged) {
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
            AnxLog.info('CloudSync: failed to refresh bookshelf providers: $e');
          }
        }

        // Optional modules (non-fatal to core sync)
        final deviceId = await store.getOrCreateDeviceId();
        final clock = await store.loadClock();

        // AI History
        if (Prefs().syncAiHistory && current()) {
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
        if (readingScope != null && ReadingData.enabled.isNotEmpty) {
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
        if ((Prefs().syncGeneralSettings ||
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
                  if (!current()) throw StateError('Cloud sync account changed');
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
                clock: clock,
                device: deviceId,
                database: localDb,
                onUploaded: () => uploaded.add(SyncV2Module.settings),
                onApplied: () => applied.add(SyncV2Module.settings),
                apply: (keys, write) async {
                  if (!current()) throw StateError('Cloud sync account changed');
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
          }
        }

        // Vector Cloud Indexes
        if (VectorSettings.enabled && current() && !VectorJobs.instance.running) {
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
                errors[SyncV2Module.vectors] = jobs.error ?? SyncFailure.unknown;
              } else if (!vectors.blocked && !vectors.paused) {
                modules[SyncV2Module.vectors] = SyncV2Status.completed;
              }
            }
          } catch (e) {
            modules[SyncV2Module.vectors] = SyncV2Status.failed;
            errors[SyncV2Module.vectors] = SyncFailure.classify(e);
          }
        }

        _lastAutoSyncAt = DateTime.now();
        _lastFileSyncScope = fileScope;
        SyncDirtyTracker.instance.markSyncedUpTo(snapshotDirtyRev);
        PdfPersistenceCoordinator.instance
            .markLocalCommitUploaded(snapshotPdfRev);
        SyncChangeMonitor.instance.published(changeSnapshot, modules);
        Prefs().lastUploadBookDate = DateTime.now();
      }
    } catch (error) {
      final failure = SyncFailure.classify(error);
      if (failure == SyncFailure.access) {
        _authRevoked = true;
        stopEventStream();
      }
      _lastSyncError = error.toString();
      modules[SyncV2Module.library] = SyncV2Status.failed;
      errors[SyncV2Module.library] = failure;
    } finally {
      if (current()) {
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
        ref.invalidate(syncStatusProvider);

        if (shouldToast && navigatorKey.currentContext != null) {
          final l10n = L10n.of(navigatorKey.currentContext!);
          AnxToast.show(report.success ? l10n.webdavSyncComplete : l10n.syncV2Failed);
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

  bool _canTransferBook(Book book) =>
      !book.isComic || Prefs().syncComicFiles;

  Future<bool> downloadBook(Book book) async {
    final client = _syncClient;
    if (client == null && Prefs().cloudSyncEnabled) {
      ref
          .read(bookDownloadProvider(downloadKey(book, null)).notifier)
          .unavailable();
    }
    if (client == null || !Prefs().cloudSyncEnabled || !_canTransferBook(book)) {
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

  Future<void> downloadMultipleBooks(List<int> bookIds) async {
    final client = _syncClient;
    if (client == null || !Prefs().cloudSyncEnabled) return;
    final session = SyncFileSession(client);
    var successCount = 0;
    var failCount = 0;
    var skipped = 0;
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
    Book book,
    SyncFileSession session,
    ProgressCallback progress,
  ) async {
    final file = syncFilePath(book.filePath, 'file');
    final local = io.File(getBasePath(file));
    final bookKey = SyncKeyBuilder.bookKey(
      fileMd5: book.md5,
      filePath: book.filePath,
      title: book.title,
    );
    _setFileActive(book.filePath, SyncDirection.download);
    try {
      if (local.existsSync()) {
        await session.verifyCopy(book, local);
        return;
      }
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

      if (blob != null && blob.hasFile) {
        await session.client.downloadBlob(
          sha256Hex: blob.fileSha256!,
          destPath: local.path,
          onProgress: onProgress,
        );
      } else {
        await session.client.downloadBookFile(
          bookKey: bookKey,
          destPath: local.path,
          onProgress: onProgress,
        );
      }
      await _metaStore.rememberSharedBooks([bookKey]);
    } catch (e) {
      final context = navigatorKey.currentContext;
      if (context != null && context.mounted && session.isCurrent) {
        final l10n = L10n.of(context);
        AnxToast.show(switch (e) {
          UnverifiedTextConversion() => l10n.bookSyncStatusUnverifiedText,
          FormatException() => l10n.bookSyncStatusFileMismatch,
          io.PathNotFoundException() => l10n.bookSyncStatusBookNotFoundRemote,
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
      final file = syncFilePath(book.filePath, 'file');
      final local = io.File(getBasePath(file));
      final stat = await local.stat();
      if (stat.type != io.FileSystemEntityType.file || stat.size < 1) {
        throw const io.FileSystemException('No local file to verify');
      }
      final digest = (await sha256.bind(local.openRead()).first).toString();
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: book.md5,
        filePath: book.filePath,
        title: book.title,
      );
      session.check();

      final check = await client.checkBlobs(sha256s: [digest]);
      if (!check.presentSha256s.contains(digest)) {
        if (confirmUpload == null) return;
        if (!await confirmUpload(stat.size, client.baseUrl)) return;
        session.check();
        await client.uploadBlob(
          sha256Hex: digest,
          file: local,
          kind: 'book',
          bookKey: bookKey,
          fileName: syncFileName(file),
          onProgress: (sent, total) {
            changeState(state.copyWith(
              direction: SyncDirection.upload,
              isSyncing: true,
              fileName: syncFileName(file),
              count: sent,
              total: total > 0 ? total : stat.size,
            ));
          },
        );
      }

      // Confirm blob presence on cloud before deleting local copy.
      final verify = await client.checkBlobs(sha256s: [digest]);
      if (!verify.presentSha256s.contains(digest)) {
        throw const io.FileSystemException('Cloud blob verification failed');
      }
      await session.rememberCopy(book, digest);
      await _metaStore.rememberSharedBooks([bookKey]);

      final shared = await bookDao.querySingle(
        BookDao.table,
        columns: ['id'],
        mapper: (row) => row['id'],
        where: "id <> ? AND replace(file_path, char(92), '/') = ?",
        whereArgs: [book.id, file],
      );
      if (shared != null) {
        throw const io.FileSystemException('File path shared by another book');
      }
      local.deleteSync();
      if (!book.isComic) await BookIndex.instance.remove(book.id);

      final blobs = await CloudSyncEngine.loadCachedBookBlobs(_metaStore);
      blobs[bookKey] = CloudBookBlobInfo(
        bookKey: bookKey,
        fileSha256: digest,
        coverSha256: blobs[bookKey]?.coverSha256,
        fileSizeBytes: stat.size,
        format: blobs[bookKey]?.format,
      );
      await CloudSyncEngine.saveCachedBookBlobs(_metaStore, blobs);

      final context = navigatorKey.currentContext;
      if (context != null && context.mounted) {
        AnxToast.show(L10n.of(context).bookSyncStatusSpaceReleased);
      }
    } catch (e) {
      AnxLog.warning('Could not verify or release local book: ${e.runtimeType}');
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

  Future<List<SyncKnownDeviceInfo>> listKnownDevices() async {
    final client = _syncClient;
    if (client != null && Prefs().cloudSyncEnabled) {
      try {
        return await client.listDevices();
      } catch (e) {
        AnxLog.warning('Anx Cloud: failed to list devices (${e.runtimeType})');
      }
    }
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
    await _metaStore.setDeviceName(name);
    final client = _syncClient;
    if (client != null && Prefs().cloudSyncEnabled && client.deviceId.isNotEmpty) {
      try {
        await client.renameDevice(client.deviceId, name.trim());
      } catch (e) {
        AnxLog.warning('Anx Cloud: failed to rename device on server: $e');
      }
    }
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
      _authRevoked = false;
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

  Future<void> _restoreLocked(Future<void> Function() restore,
      {bool closeStores = true}) async {
    await DatabaseSyncManager.retainBeforeRestore();
    final store = _metaStore;
    final previous = await store.beginLibraryRestore();
    try {
      if (closeStores) await _closeStores();
      await restore();
    } catch (_) {
      await store.rollbackLibraryRestore(previous);
      rethrow;
    }
    SyncDirtyTracker.instance.markCoreDirty();
  }

  Future<void> restoreLibrary(Future<void> Function() restore) async {
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) {
      throw StateError(L10n.of(navigatorKey.currentContext!).restoreBusy);
    }
    _syncInFlight = true;
    try {
      await _restoreLocked(restore);
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<List<String>> getAvailableBackups() async {
    return DatabaseSyncManager.getAvailableBackups();
  }

  Future<void> showBackupManagementDialog(BuildContext owner) async {
    try {
      final backups = await getAvailableBackups();
      if (!owner.mounted || !taskPageVisible(owner)) return;
      var restoring = false;
      await showDialog<void>(
        context: owner,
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
                              if (restoring) return;
                              restoring = true;
                              try {
                                await _restoreFromBackup(context, backup);
                              } finally {
                                restoring = false;
                              }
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
      if (owner.mounted && taskPageVisible(owner)) {
        AnxToast.show(L10n.of(owner).commonFailed);
      }
    }
  }

  Future<void> _restoreFromBackup(BuildContext owner, String backupPath) async {
    try {
      final databasePath = await getAnxDataBasesPath();
      final localDbPath = join(databasePath, 'app_database.db');

      if (!owner.mounted ||
          !await DatabaseSyncManager.confirmRestore(owner, backupPath)) {
        return;
      }
      await restoreLibrary(() async {
        final result = await DatabaseSyncManager.replaceDatabaseSafely(
          sourceDbPath: backupPath,
          localDbPath: localDbPath,
          remapLocalTranslations: true,
          requireNonEmptyBooks: false,
        );
        if (!result.isSuccess) throw StateError(result.message);
      });

      try {
        ref.read(bookListProvider.notifier).refresh();
        ref.read(groupDaoProvider.notifier).refresh();
      } catch (e) {
        AnxLog.info('Failed to refresh providers after restore: $e');
      }

      AnxToast.show(L10n.of(navigatorKey.currentContext!).restoreSuccess);
    } catch (e) {
      AnxLog.severe('Failed to restore from backup: $e');
      final t = L10n.of(navigatorKey.currentContext!);
      AnxToast.show(e is StateError && e.message == t.restoreBusy
          ? t.restoreBusy
          : t.commonFailed);
    }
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
    if (_syncInFlight || _activeStandaloneFileTransfers > 0) return;
    final next = _syncQueue.takeNext();
    if (next == null) {
      _notifyIdleIfDone();
      return;
    }
    unawaited(
      syncData(next.direction, null, trigger: next.trigger),
    );
  }
}
