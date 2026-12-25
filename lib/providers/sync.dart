import 'package:anx_reader/service/sync/v2/retired_devices.dart';
import 'package:anx_reader/service/sync/v2/legacy_library.dart';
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
import 'package:path/path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/utils/task_page.dart';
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

final syncV2HistoryProvider =
    FutureProvider.autoDispose.family<List<SyncV2Report>, String?>(
  (ref, account) => SyncV2Report.history(Sync()._storeFor(account)),
);

// Only coalesce repeated button taps. The sync queue still accepts work
// from other sources (including edits made during an ongoing transfer).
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

  factory Sync() {
    return _instance;
  }

  Sync._internal();

  // Sync v2 metadata store & runtime diagnostics
  final _stores = <String?, SyncMetaStore>{};
  SyncMetaStore get _metaStore => _storeFor(Prefs().syncAccountScope);

  SyncMetaStore _storeFor(String? account) {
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
  bool _syncInFlight = false;
  int _activeStandaloneFileTransfers = 0;
  bool get busyWithLibrary =>
      _syncInFlight || _activeStandaloneFileTransfers > 0 || state.isSyncing;
  Completer<void>? _idleCompleter;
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
    _syncInFlight = false;
    _activeStandaloneFileTransfers = 0;
    _lastAutoV2SyncAt = null;
    _lastFileSyncScope = null;
    _lastSyncError = null;
    _lastSyncV2Result = null;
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

  Future<Map<String, String>> removedDevices() =>
      RetiredDevices.cached(_metaStore);
  Future<void> setDeviceRemoved(String id, {required bool remove}) async {
    final client = _syncClient;
    if (!canRunDiagnosticAction || client == null)
      throw StateError('Sync unavailable');
    _syncInFlight = true;
    changeState(state.copyWith(isSyncing: true));
    try {
      if (!await shouldSync() || !identical(client, _syncClient))
        throw StateError('Sync account changed');
      await SyncV2Engine(metaStore: _metaStore)
          .setRetired(client, id, remove: remove);
      _lastAutoV2SyncAt = null;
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

  Future<void> checkLibraryFiles() async {
    if (!canRunDiagnosticAction) return;
    final client = _syncClient;
    if (client == null) return;
    _syncInFlight = true;
    try {
      await _runSyncV2Locked(
          client: client, trigger: SyncTrigger.manual, forceFileSync: true);
    } finally {
      _syncInFlight = false;
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> migrateLegacyLibrary(BuildContext context,
      {required bool useLocal}) async {
    final client = _syncClient;
    final store = _metaStore;
    bool current() =>
        identical(client, _syncClient) &&
        store.accountScope == Prefs().syncAccountScope;
    if (client == null || !canRunDiagnosticAction)
      throw StateError('Sync unavailable');
    _syncInFlight = true;
    changeState(state.copyWith(isSyncing: true));
    try {
      if (!await shouldSync() ||
          !current() ||
          !await PdfPersistenceCoordinator.instance.flushBeforeSync()) {
        throw StateError('Library busy');
      }
      final accepted = await LegacyLibrary.migrate(client, store,
          current: current,
          useLocal: useLocal,
          preview: (path) => DatabaseSyncManager.confirmRestore(context, path),
          restore: (path) async {
            final dbPath = join(await getAnxDataBasesPath(), 'app_database.db');
            if (!current()) throw StateError('Sync account changed');
            await _restoreLocked(() async {
              final result = await DatabaseSyncManager.replaceDatabaseSafely(
                  sourceDbPath: path,
                  localDbPath: dbPath,
                  isCurrent: current,
                  remapLocalTranslations: true);
              if (!result.isSuccess) throw StateError(result.message);
            }, closeStores: false);
            ref.invalidate(bookListProvider);
            ref.invalidate(groupDaoProvider);
          });
      if (accepted && current())
        await _runSyncV2Locked(
            client: client, trigger: SyncTrigger.manual, forceFileSync: true);
    } finally {
      _syncInFlight = false;
      changeState(
          state.copyWith(isSyncing: _activeStandaloneFileTransfers > 0));
      _drainNextQueuedSyncIfIdle();
    }
  }

  Future<void> _restoreLocked(Future<void> Function() restore,
      {bool closeStores = true}) async {
    // Mark before swapping so even a process restart can't turn absent
    // rows into deletions. The database directory retains this device's store.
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

  bool get canResetSyncV2 => canRunDiagnosticAction;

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
    AnxLog.info(
      'Sync: running queued sync (${next.direction}, ${next.trigger})',
    );
    unawaited(
      syncData(
        next.direction,
        null,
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
      _lastAutoV2SyncAt = null;
      _lastFileSyncScope = null;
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
      AnxLog.info(
        'Sync busy (sync=$_syncInFlight, fileTransfers=$_activeStandaloneFileTransfers), queued ($direction, $trigger)',
      );
      return;
    }

    _syncInFlight = true;
    try {
      await _runSyncV2Locked(
          client: client, trigger: trigger, forceFileSync: false);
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
      syncAiHistory: Prefs().syncAiHistory,
      readingData: ReadingData.enabled,
      readingAccount: ReadingData.account,
      preferenceAccess: PreferenceAccess.current(),
      syncGeneralSettings: Prefs().syncGeneralSettings,
      syncAiApiKeys: Prefs().syncAiApiKeys,
      syncAppearanceSettings: Prefs().syncAppearanceSettings,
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
      await LegacyLibrary.check(client, store);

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

      final inventory = result.fileInventory;
      final lastScan =
          DateTime.tryParse(await store.getKv('files.checked') ?? '');
      final now = DateTime.now().toUtc();
      final shouldSyncBinaries = forceFileSync ||
          lastScan == null ||
          lastScan.isAfter(now) ||
          now.difference(lastScan) >= const Duration(days: 1) ||
          await store.getKv('files.inventory') != inventory ||
          await store.getKv('files.scope') != fileScope ||
          previous?.modules[SyncV2Module.files] == SyncV2Status.failed;
      if (result.canSyncFiles &&
          shouldSyncBinaries &&
          !(await isCurrentEmpty())) {
        if (!current()) return;
        // safeReadDir already creates a missing folder on 404.
        await syncFiles(
          onFailure: (file, error) => failedFiles[file] = error,
          onUpload: () => uploaded.add(SyncV2Module.files),
          onDownload: () => applied.add(SyncV2Module.files),
        );
        if (!current()) return;
        if (failedFiles.isEmpty) {
          // Stamp only the inventory that triggered this successful pass.
          await store.setKv('files.inventory', inventory);
          await store.setKv('files.scope', fileScope);
          await store.setKv('files.checked', now.toIso8601String());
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

  /// Restore database from specified backup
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
    final context = navigatorKey.currentContext;
    if (context == null) return;
    await showDialog<void>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).webdavSyncAborted),
        content: Text(L10n.of(context).webdavSyncAbortedContent),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }
}
