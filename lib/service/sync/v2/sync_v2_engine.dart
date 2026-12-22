import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/preference_groups.dart';
import 'package:anx_reader/service/sync/v2/preference_sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'reading_time_checkpoint.dart';
import 'retired_devices.dart';
import 'settings_source.dart';

class SyncV2Options {
  const SyncV2Options({
    this.syncAiHistory = false,
    this.readingData = const {},
    this.readingAccount,
    this.preferenceAccess,
    this.syncGeneralSettings = false,
    this.syncAiApiKeys = false,
    this.syncAppearanceSettings = false,
    this.computeMissingMd5 = true,
  });

  final bool syncAiHistory;
  final Set<ReadingData> readingData;
  final String? readingAccount;
  final PreferenceAccess? preferenceAccess;
  bool get anySettings =>
      syncGeneralSettings ||
      syncAppearanceSettings ||
      preferenceAccess?.active.isNotEmpty == true;
  final bool syncGeneralSettings;
  final bool syncAiApiKeys;
  final bool syncAppearanceSettings;
  final bool computeMissingMd5;

  Map<SyncV2Module, SyncV2Status> initialStatuses() {
    SyncV2Status optional(bool enabled) =>
        enabled ? SyncV2Status.skipped : SyncV2Status.disabled;
    return {
      SyncV2Module.library: SyncV2Status.skipped,
      SyncV2Module.aiHistory: optional(syncAiHistory),
      for (final kind in ReadingData.values)
        kind.module: optional(readingData.contains(kind)),
      SyncV2Module.settings: optional(anySettings),
      SyncV2Module.manifest: SyncV2Status.skipped,
      SyncV2Module.files: SyncV2Status.skipped,
    };
  }
}

class SyncV2RunResult {
  const SyncV2RunResult({
    required this.report,
    required this.deviceId,
    required this.localDbUpdated,
    this.fileInventory,
    required this.remoteDevicesSeen,
    required this.progressNotices,
    this.errorMessage,
  });

  final SyncV2Report report;
  bool get success => report.success;
  bool get accessDenied => report.errors.containsValue(SyncFailure.access);
  bool get canSyncFiles => report.published && !accessDenied;
  final String deviceId;
  final bool localDbUpdated;
  final String? fileInventory;
  bool get remoteStateUploaded => report.remoteStateUploaded;
  final int remoteDevicesSeen;
  int get booksMerged => report.booksMerged;
  int get notesMerged => report.notesMerged;
  int get readingTimeCellsUpdated => report.readingTimeCellsUpdated;
  final List<ProgressJumpNotice> progressNotices;
  final String? errorMessage;

  SyncV2RunResult withFinalReport(SyncV2Report report, String? error) =>
      SyncV2RunResult(
        report: report,
        deviceId: deviceId,
        localDbUpdated: localDbUpdated,
        fileInventory: fileInventory,
        remoteDevicesSeen: remoteDevicesSeen,
        progressNotices: progressNotices,
        errorMessage: error,
      );
}

/// Each device publishes its own library and optional documents.
class SyncV2Engine {
  SyncV2Engine({
    required this.metaStore,
    this.applyGroup,
    Future<List<AiChatHistoryEntry>> Function()? readLocalAiHistory,
    Future<void> Function(List<AiChatHistoryEntry> entries)?
        replaceLocalAiHistory,
    Future<Map<String, dynamic>> Function()? readLocalPrefsBackup,
    Future<void> Function(Map<String, dynamic> entries)? applyLocalPrefsEntries,
  })  : _readLocalAiHistory = readLocalAiHistory,
        _replaceLocalAiHistory = replaceLocalAiHistory,
        _readLocalPrefsBackup = readLocalPrefsBackup,
        _applyLocalPrefsEntries = applyLocalPrefsEntries;

  final SyncMetaStore metaStore;
  final Future<void> Function(Set<String>, Future<void> Function())? applyGroup;
  final Future<List<AiChatHistoryEntry>> Function()? _readLocalAiHistory;
  final Future<void> Function(List<AiChatHistoryEntry> entries)?
      _replaceLocalAiHistory;
  final Future<Map<String, dynamic>> Function()? _readLocalPrefsBackup;
  final Future<void> Function(Map<String, dynamic> entries)?
      _applyLocalPrefsEntries;

  static const String _kvLastStateHash = 'v2_last_uploaded_state_hash';
  static const String _kvLastManifest = 'v2_last_published_manifest';
  static const String _kvLastSyncIso = 'v2_last_sync_iso';

  Future<void> setRetired(SyncClientBase client, String id,
      {required bool remove}) async {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) ||
        remove && id == await metaStore.getOrCreateDeviceId()) {
      throw ArgumentError('Invalid device');
    }
    final registry = await RetiredDevices.read(client, metaStore,
        listed: false, editing: true);
    if (registry.entries.containsKey(id) == remove) return;
    final source = await SettingsSource.read(client, metaStore);
    if (remove && source.device == id) throw const TransferSourceFirst();
    await SettingsSource.probe(client);
    if (remove) {
      final manifests = <String, DeviceManifest>{};
      final snapshot = await _loadOrFetchRemoteDeviceState(
          client: client,
          otherDeviceId: id,
          cached: null,
          clock: await metaStore.loadClock(),
          manifests: manifests);
      if (snapshot == null) throw const FormatException('Missing device');
      final entry = DeviceManifest(
          schemaVersion: syncV2SchemaVersion,
          deviceId: id,
          deviceName: snapshot.deviceName,
          platform: manifests[id]?.platform ?? 'unknown',
          updatedAtIso: manifests[id]?.updatedAtIso ?? snapshot.generatedAtIso,
          latestHlc: snapshot.latestHlc,
          stateHash: snapshot.computeSemanticHash());
      final path = RetiredDevices.archive(entry);
      await client.mkdirAll('anx/sync_v2/retired');
      try {
        await client.writeBytes(path,
            Uint8List.fromList(utf8.encode(jsonEncode(snapshot.toJson()))),
            ifNoneMatchAny: true);
      } on SyncPreconditionFailedException {
        // A previous attempt can stop between the archive and register PUTs.
      }
      final bytes = await client.readBytes(path);
      if (bytes == null) throw const FormatException('Missing archive');
      _decodeSnapshot(utf8.decode(bytes), id, entry);
      registry.entries[id] = entry;
    } else {
      registry.entries.remove(id);
    }
    await source.checkCurrent(client);
    await registry.save(client, metaStore);
    if (remove && (await SettingsSource.read(client, metaStore)).device == id) {
      // The other device may have been promoted between the last check and
      // our PUT. Only revert the exact removal we just published.
      final check = await RetiredDevices.read(client, metaStore,
          listed: true, editing: true);
      if (check.entries[id]?.stateHash == registry.entries[id]?.stateHash) {
        check.entries.remove(id);
        await check.save(client, metaStore);
      }
      throw const TransferSourceFirst();
    }
  }

  Future<SyncV2RunResult> runMetadataSync({
    required SyncClientBase client,
    required Database localDb,
    SyncV2Options options = const SyncV2Options(),
  }) async {
    final deviceId = await metaStore.getOrCreateDeviceId();
    final deviceName = await metaStore.getOrCreateDeviceName();
    final clock = await metaStore.loadClock();
    final modules = options.initialStatuses();
    final errors = <SyncV2Module, SyncFailure>{};
    var sourceMissing = 0;
    final failedDevices = <String, SyncFailure>{};
    final manifests = <String, DeviceManifest>{};
    List<String>? peers;
    late RawSqliteSnapshot localRawAfter;
    late SyncV2MergeOutcome outcome;
    late String ownStateHash;
    bool accessDenied() => errors.containsValue(SyncFailure.access);
    final uploaded = <SyncV2Module>{};
    final appliedModules = <SyncV2Module>{};
    var changes = const <SyncBookChange>[];
    var readingTimeCellsUpdated = 0;
    var remoteStateUploaded = false;
    var remoteDevicesSeen = 0;
    var booksMerged = 0;
    var notesMerged = 0;
    SyncV2MergeOutcome? applied;
    String? errorMessage;

    Future<void> failed(SyncV2Module module, Object error) async {
      modules[module] = SyncV2Status.failed;
      errors[module] = SyncFailure.classify(error);
      // Decoding errors can include the original JSON and private text.
      errorMessage ??= error is FormatException ||
              ReadingData.values.any((kind) => kind.module == module)
          ? '${module.name}: ${error.runtimeType}'
          : error.toString();
      final summary = 'Sync v2 ${module.name} failed (${error.runtimeType})';
      AnxLog.warning(summary);
      await metaStore.appendLog(level: 'warning', summary: summary);
    }

    Future<void> syncLibrary() async {
      // 1. Ensure Sync v2 device root exists.
      await client.mkdirAll('anx/sync_v2/devices/$deviceId');

      // 2. Snapshot local SQLite and reconcile with local entity metadata.
      final restoreGeneration = await metaStore.restoreGeneration;
      await ReadingTimeCheckpoint.recover(
          localDb, metaStore, deviceId, restoreGeneration);
      late RawSqliteSnapshot localRawBefore;
      late DeviceStateSnapshot localState;
      try {
        localRawBefore = await SqliteSnapshotCodec.extractRawSnapshot(
          localDb,
          computeMissingLocalMd5: options.computeMissingMd5,
        );
        localState = await SqliteSnapshotCodec.buildLocalDeviceSnapshot(
          deviceId: deviceId,
          deviceName: deviceName,
          raw: localRawBefore,
          metaStore: metaStore,
          clock: clock,
        );
      } catch (e) {
        await failed(SyncV2Module.library, e);
        if (accessDenied() ||
            !(options.anySettings || options.readingData.isNotEmpty)) {
          return;
        }
      }

      // 3. Discover other devices under `/anx/sync_v2/devices/`.
      final deviceDirs = await client.safeReadDir('anx/sync_v2/devices');
      final retired = await RetiredDevices.read(client, metaStore,
          listed: deviceDirs.any((e) => e.name == 'retired.json'));
      if (retired.entries.containsKey(deviceId)) throw const DeviceRemoved();
      final remoteDeviceIds = deviceDirs
          .where((e) => e.isDir == true && (e.name?.isNotEmpty ?? false))
          .map((e) => e.name!.replaceAll('/', '').trim())
          .where((id) =>
              RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) &&
              id != deviceId &&
              !retired.entries.containsKey(id))
          .toSet()
          .toList()
        ..sort();
      peers = remoteDeviceIds;

      final cachedDevices = await metaStore.loadRemoteDevices();
      final remoteSnapshots = <DeviceStateSnapshot>[];
      remoteDevicesSeen = remoteDeviceIds.length;

      for (final otherId in [...remoteDeviceIds, ...retired.entries.keys]) {
        try {
          final snapshot = await _loadOrFetchRemoteDeviceState(
            client: client,
            otherDeviceId: otherId,
            cached: cachedDevices[otherId],
            frozen: retired.entries[otherId],
            clock: clock,
            manifests: manifests,
          );
          if (snapshot != null) remoteSnapshots.add(snapshot);
        } catch (e) {
          failedDevices[otherId] = SyncFailure.classify(e);
          await failed(SyncV2Module.library, e);
          if (accessDenied()) return;
        }
      }
      // Never merge or publish a subset, even if other peers were readable.
      if (modules[SyncV2Module.library] == SyncV2Status.failed) return;

      final knownCounters = await metaStore.loadAllReadingTimeCounters();
      // 5. Deterministic pure CRDT-lite + field-level HLC merge.
      final restored = await metaStore.getKv('library_restored') == '1';
      outcome = SyncV2Merger.merge(
        clock: clock,
        localDeviceId: deviceId,
        localState: localState,
        knownReadingCountersByDevice: knownCounters,
        remoteStates: remoteSnapshots,
        currentAppliedReadingTotals: localRawBefore.readingTotals,
        restoredReadingTotals:
            restored ? localRawBefore.readingTotals : const {},
      );

      final writerNames =
          SyncV2Merger.writerNames([localState, ...remoteSnapshots]);
      await DeletionReview.check(
          metaStore, localRawBefore, localState, outcome, clock,
          writerNames: writerNames);

      // 6. Apply merged state to local app_database.db when needed.
      localRawAfter = localRawBefore;
      if (outcome.localDbChanged ||
          restored ||
          outcome.books.values.any((b) =>
              !b.isDeleted && !localRawBefore.books.containsKey(b.bookKey))) {
        final localMoves =
            await SqliteSnapshotCodec.applyMergedOutcomeToLocalDb(
          localDb,
          outcome,
          before: localRawBefore,
          checkpoint: (txn) => ReadingTimeCheckpoint.record(
              txn,
              outcome,
              deviceId,
              restoreGeneration,
              localRawBefore.pendingTimeDeletes.keys),
          clock: clock,
        );
        applied = outcome;
        // A tombstone or a newer clock need not change any visible row.
        // Compare the actual database before/after, before the next request.
        localRawAfter = await SqliteSnapshotCodec.extractRawSnapshot(localDb);
        changes = SyncBookChange.compare(
          localRawBefore,
          localRawAfter,
          localMoves: localMoves,
          progressSource: (key) =>
              writerNames[outcome.books[key]?.progressHlc.nodeId],
        );
        booksMerged =
            changes.where((e) => e.update != null || e.to != null).length;
        notesMerged = changes.fold(0, (total, change) => total + change.notes);
        readingTimeCellsUpdated = {
          ...localRawBefore.readingTotals.keys,
          ...localRawAfter.readingTotals.keys
        }
            .where((key) =>
                localRawBefore.readingTotals[key] !=
                localRawAfter.readingTotals[key])
            .length;
        if (changes.isNotEmpty || readingTimeCellsUpdated > 0) {
          appliedModules.add(SyncV2Module.library);
        }
        for (final notice in outcome.progressNotices) {
          await metaStore.saveProgressNotice(notice);
        }
      }

      // 7. Persist updated sync_meta.db state.
      await metaStore.replaceAllEntityMeta(
        books: outcome.books,
        notes: outcome.notes,
        groups: outcome.groups,
        tags: outcome.tags,
        bookTags: outcome.bookTags,
        themes: outcome.themes,
      );
      await metaStore.saveReadingTimeState(
        countersByDevice: outcome.readingTimeByDevice,
        appliedTotals: outcome.mergedReadingTotals,
        cleared: outcome.readingTimeCleared,
        handled: localRawBefore.pendingTimeDeletes.keys,
      );
      if (applied != null) await ReadingTimeCheckpoint.finish(localDb);
      // A retry after saving metadata but before draining SQLite will skip
      // these tokens. A newer delete of the same day has a different token.
      if (localRawBefore.pendingTimeDeletes.isNotEmpty) {
        final batch = localDb.batch();
        for (final token in localRawBefore.pendingTimeDeletes.keys) {
          batch.delete('anx_pending_time_delete',
              where: 'token=?', whereArgs: [token]);
        }
        await batch.commit(noResult: true);
      }
      await metaStore.saveClock(clock);
      await DeletionReview.clear(metaStore);
      if (restored) await metaStore.setKv('library_restored', null);

      // 8. Build final own DeviceStateSnapshot and upload ONLY when changed.
      final ownCounters =
          outcome.readingTimeByDevice[deviceId] ?? const <String, int>{};
      final extCounters = outcome.readingTimeByDevice[externalBridgeDeviceId] ??
          const <String, int>{};
      final finalOwnSnapshot = DeviceStateSnapshot(
        deviceId: deviceId,
        deviceName: deviceName,
        generatedAtIso: DateTime.now().toIso8601String(),
        latestHlc: clock.current,
        books: outcome.books,
        notes: outcome.notes,
        groups: outcome.groups,
        tags: outcome.tags,
        bookTags: outcome.bookTags,
        themes: outcome.themes,
        ownReadingTime: ownCounters,
        externalReadingTime: extCounters,
        readingTimeCleared: outcome.readingTimeCleared,
      );

      ownStateHash = finalOwnSnapshot.computeSemanticHash();
      final lastUploadedHash = await metaStore.getKv(_kvLastStateHash);

      if (ownStateHash != lastUploadedHash) {
        final stateBytes = Uint8List.fromList(
            utf8.encode(jsonEncode(finalOwnSnapshot.toJson())));
        await client.writeBytesAtomic(
          'anx/sync_v2/devices/$deviceId/state.json',
          stateBytes,
        );
        await metaStore.rememberSharedBooks(finalOwnSnapshot.books.keys);
        await metaStore.setKv(_kvLastStateHash, ownStateHash);
        remoteStateUploaded = true;
        uploaded.add(SyncV2Module.library);
      }

      modules[SyncV2Module.library] = SyncV2Status.completed;
    }

    Future<void> syncRemaining(List<String> remoteDeviceIds) async {
      final libraryReady =
          modules[SyncV2Module.library] == SyncV2Status.completed;
      // 9. A failed module must retain its last published digest, even when
      // another module changed and a new manifest has to be published.
      final previous = await metaStore.getKv(_kvLastManifest);
      final previousManifest = previous == null
          ? null
          : DeviceManifest.fromJson(
              jsonDecode(previous) as Map<String, dynamic>);
      String? aiHash;
      String? settingsHash;

      // History references local book IDs. Settings and reading documents
      // have their own identities and can sync without a library merge.
      if (libraryReady && options.syncAiHistory) {
        try {
          final idToKey = <int, String>{
            for (final b in localRawAfter.books.values) b.localId: b.bookKey,
          };
          final keyToId = <String, int>{
            for (final b in localRawAfter.books.values) b.bookKey: b.localId,
          };
          aiHash = await SyncOptionalModules.syncAiHistory(
            onUploaded: () => uploaded.add(SyncV2Module.aiHistory),
            onApplied: () => appliedModules.add(SyncV2Module.aiHistory),
            client: client,
            metaStore: metaStore,
            localDeviceId: deviceId,
            remoteDeviceIds: remoteDeviceIds,
            expectedRemoteDeviceIds: {
              for (final e in manifests.entries)
                if (e.value.aiHistoryHash?.isNotEmpty == true) e.key,
            },
            localBookIdToKey: idToKey,
            bookKeyToLocalId: keyToId,
            readLocalHistory: _readLocalAiHistory,
            replaceLocalHistory: _replaceLocalAiHistory,
          );
          modules[SyncV2Module.aiHistory] = SyncV2Status.completed;
        } catch (e) {
          aiHash = previousManifest?.aiHistoryHash;
          await failed(SyncV2Module.aiHistory, e);
          if (accessDenied()) return;
        }
      }

      if (options.anySettings) {
        try {
          settingsHash = await SyncOptionalModules.syncSettings(
            onSourceMissing: (count) => sourceMissing = count,
            onUploaded: () => uploaded.add(SyncV2Module.settings),
            onApplied: () => appliedModules.add(SyncV2Module.settings),
            client: client,
            metaStore: metaStore,
            clock: clock,
            localDeviceId: deviceId,
            remoteDeviceIds: remoteDeviceIds,
            expectedRemoteDeviceIds: {
              for (final e in manifests.entries)
                if (e.value.settingsHash?.isNotEmpty == true) e.key,
            },
            access: options.preferenceAccess,
            syncGeneral: options.syncGeneralSettings,
            syncApiKeys: options.syncAiApiKeys,
            syncAppearance: options.syncAppearanceSettings,
            readLocalPrefsBackup: _readLocalPrefsBackup,
            applyLocalPrefsEntries: _applyLocalPrefsEntries,
          );
          await metaStore.saveClock(clock);
          final access = options.preferenceAccess;
          if (access != null && access.active.isNotEmpty) {
            await PreferenceSync(metaStore, access).sync(
                client: client,
                clock: clock,
                device: deviceId,
                peers: remoteDeviceIds,
                database: localDb,
                onUploaded: () => uploaded.add(SyncV2Module.settings),
                onApplied: () => appliedModules.add(SyncV2Module.settings),
                apply: applyGroup ?? (_, write) => write());
          }
          modules[SyncV2Module.settings] = SyncV2Status.completed;
        } catch (e) {
          settingsHash = previousManifest?.settingsHash;
          await failed(SyncV2Module.settings, e);
          if (accessDenied()) return;
        }
      }

      final reading = ReadingDataSync(metaStore);
      for (final kind in options.readingData) {
        try {
          await reading.sync(
              account: options.readingAccount!,
              kind: kind,
              client: client,
              device: deviceId,
              peers: remoteDeviceIds,
              onUploaded: () => uploaded.add(kind.module),
              onApplied: () => appliedModules.add(kind.module));
          modules[kind.module] = SyncV2Status.completed;
        } catch (e) {
          await failed(kind.module, e);
          if (accessDenied()) return;
        }
      }

      if (!libraryReady) return;

      // Peers invalidate cached state only after the manifest is published.
      // Track its stable fields separately so interrupted writes can retry
      // without uploading unchanged state or optional modules again.
      final manifest = DeviceManifest(
        schemaVersion: syncV2SchemaVersion,
        deviceId: deviceId,
        deviceName: deviceName,
        platform: AnxPlatform.type.name,
        updatedAtIso: DateTime.now().toIso8601String(),
        latestHlc: clock.current,
        stateHash: ownStateHash,
        aiHistoryHash: aiHash,
        settingsHash: settingsHash,
      );
      final stableManifest = jsonEncode(manifest.toJson()
        ..remove('updatedAtIso')
        ..remove('latestHlc'));
      if (stableManifest != previous) {
        await client.writeBytesAtomic(
          'anx/sync_v2/devices/$deviceId/manifest.json',
          Uint8List.fromList(utf8.encode(jsonEncode(manifest.toJson()))),
        );
        uploaded.add(SyncV2Module.manifest);
        await metaStore.setKv(_kvLastManifest, stableManifest);
      }

      modules[SyncV2Module.manifest] = SyncV2Status.completed;
    }

    try {
      await syncLibrary();
    } catch (e) {
      await failed(SyncV2Module.library, e);
    }
    // A failed directory listing gives us no safe set of peers to merge.
    if (peers != null && !accessDenied()) {
      try {
        await syncRemaining(peers!);
      } catch (e) {
        await failed(SyncV2Module.manifest, e);
      }
    }

    final report = SyncV2Report(
      completedAt: DateTime.now(),
      modules: Map.unmodifiable(modules),
      remoteStateUploaded: remoteStateUploaded,
      booksMerged: booksMerged,
      notesMerged: notesMerged,
      readingTimeCellsUpdated: readingTimeCellsUpdated,
      errors: errors,
      failedDevices: failedDevices,
      sourceMissing: sourceMissing,
      uploaded: uploaded,
      applied: appliedModules,
      changes: changes,
    );
    if (report.success) {
      await metaStore.setKv(
          _kvLastSyncIso, report.completedAt.toIso8601String());
    }
    final status =
        report.success ? 'OK' : (report.partial ? 'partial' : 'failed');
    final summary =
        'Sync v2 $status (devices=$remoteDevicesSeen, books=$booksMerged, notes=$notesMerged, rt=${report.readingTimeCellsUpdated}, upload=$remoteStateUploaded)';
    AnxLog.info(summary);
    await metaStore.appendLog(
      level: report.success ? 'info' : 'warning',
      summary: summary,
    );
    return SyncV2RunResult(
      report: report,
      deviceId: deviceId,
      localDbUpdated: applied != null,
      // Never use the complete state hash for file scheduling. Progress,
      // notes and timers all change it without changing either directory.
      fileInventory: report.published
          ? sha256
              .convert(utf8.encode(jsonEncode([
                for (final key in localRawAfter.books.keys.toList()..sort())
                  _fileEntry(localRawAfter.books[key]!),
              ])))
              .toString()
          : null,
      remoteDevicesSeen: remoteDevicesSeen,
      progressNotices: applied?.progressNotices ?? const [],
      errorMessage: errorMessage,
    );
  }

  static List<Object?> _fileEntry(RawBookRow b) => [
        b.bookKey,
        b.fileMd5,
        b.filePath,
        b.coverPath,
        b.isDeleted,
        b.deletedAtMs
      ];

  Future<DeviceStateSnapshot?> _loadOrFetchRemoteDeviceState({
    required SyncClientBase client,
    required String otherDeviceId,
    required CachedRemoteDevice? cached,
    DeviceManifest? frozen,
    required HlcClock clock,
    required Map<String, DeviceManifest> manifests,
  }) async {
    final manifestPath = 'anx/sync_v2/devices/$otherDeviceId/manifest.json';
    final statePath = frozen == null
        ? 'anx/sync_v2/devices/$otherDeviceId/state.json'
        : RetiredDevices.archive(frozen);

    DeviceManifest? manifest = frozen;
    final manifestBytes =
        frozen == null ? await client.readBytes(manifestPath) : null;
    if (manifestBytes != null) {
      final json =
          jsonDecode(utf8.decode(manifestBytes)) as Map<String, dynamic>;
      // Older manifests may omit the schema, but still identify their state.
      if (json['deviceId'] != otherDeviceId ||
          (json.containsKey('schemaVersion') &&
              json['schemaVersion'] != syncV2SchemaVersion) ||
          json['stateHash'] is! String ||
          (json['stateHash'] as String).isEmpty) {
        throw const FormatException('Invalid device manifest');
      }
      manifest = DeviceManifest.fromJson(json);
      manifests[otherDeviceId] = manifest;
    }

    // Validate cached JSON too. A corrupt local copy is repairable by GET.
    final cachedJson = cached?.cachedStateJson;
    DeviceStateSnapshot? snap;
    if (manifest != null &&
        cached?.stateHash == manifest.stateHash &&
        cachedJson != null) {
      try {
        snap = _decodeSnapshot(cachedJson, otherDeviceId, manifest);
      } on FormatException {
        // Fall through and validate the server copy before replacing it.
      } on TypeError {
        // Incompatible local cache.
      }
    }

    final fetched = snap == null;
    String? rawStr = cachedJson;
    if (snap == null) {
      // A new directory may have no state yet. A previously observed device
      // or a declared manifest must have a readable library.
      final stateBytes = await client.readBytes(statePath);
      if (stateBytes == null && manifest == null && cached == null) return null;
      if (stateBytes == null || stateBytes.isEmpty) {
        throw const FormatException('Missing device snapshot');
      }
      rawStr = utf8.decode(stateBytes);
      snap = _decodeSnapshot(rawStr, otherDeviceId, manifest);
      await metaStore.rememberSharedBooks(snap.books.keys);
    }
    clock.observe(snap.latestHlc);
    if (fetched ||
        cached?.lastSeenAt != manifest?.updatedAtIso ||
        cached?.deviceName != snap.deviceName) {
      await metaStore.upsertRemoteDevice(
        CachedRemoteDevice(
          deviceId: otherDeviceId,
          deviceName: snap.deviceName,
          platform: manifest?.platform ?? 'unknown',
          lastSeenAt: manifest?.updatedAtIso ?? snap.generatedAtIso,
          stateHash: manifest?.stateHash ?? snap.computeSemanticHash(),
          aiHash: manifest?.aiHistoryHash,
          settingsHash: manifest?.settingsHash,
          cachedStateJson: rawStr,
        ),
      );
    }
    return snap;
  }

  // The models tolerate missing fields in old local metadata. A peer's
  // published library must never lose a collection or row during decoding.
  static DeviceStateSnapshot _decodeSnapshot(
      String raw, String deviceId, DeviceManifest? manifest) {
    final json = jsonDecode(raw) as Map<String, dynamic>;
    bool validClock(Object? value) =>
        value is String && HlcTimestamp.parse(value).encode() == value;
    if (json['deviceId'] != deviceId ||
        json['schemaVersion'] != syncV2SchemaVersion ||
        !validClock(json['latestHlc'])) {
      throw const FormatException('Invalid snapshot identity');
    }
    // These fields have been present since the first v2 writer. A legacy
    // state without a manifest still needs to pass the same shape checks.
    const fields = {
      'books': [
        'bookKey',
        'title',
        'author',
        'coverPath',
        'filePath',
        'groupKey',
        'createTimeIso',
        'metaHlc',
        'lastReadPosition',
        'progressUpdateTimeIso',
        'progressHlc',
        'deleteHlc',
      ],
      'notes': [
        'noteKey',
        'bookKey',
        'cfi',
        'type',
        'content',
        'chapter',
        'color',
        'styleHlc',
        'readerNoteHlc',
        'updateTimeIso',
        'deleteHlc',
      ],
      'groups': ['groupKey', 'name', 'hlc'],
      'tags': ['tagKey', 'name', 'hlc'],
      'bookTags': ['key', 'bookKey', 'tagKey', 'hlc'],
      'themes': [
        'themeKey',
        'backgroundColor',
        'textColor',
        'backgroundImagePath',
        'hlc'
      ],
    };
    for (final table in fields.entries) {
      final rows = json[table.key] as Map<String, dynamic>;
      for (final row in rows.entries) {
        final record = row.value as Map;
        if (row.key.isEmpty ||
            record[table.value.first] != row.key ||
            table.value.any((field) => field == 'hlc' || field.endsWith('Hlc')
                ? !validClock(record[field])
                : record[field] is! String) ||
            record['isDeleted'] is! bool) {
          throw const FormatException('Invalid snapshot record');
        }
        if (table.key == 'books' &&
            (record['rating'] is! num ||
                record['readingPercentage'] is! num ||
                SyncKeyBuilder.bookKey(
                      fileMd5: record['fileMd5'],
                      filePath: record['filePath'],
                      title: record['title'],
                    ) !=
                    row.key)) {
          throw const FormatException('Invalid snapshot book');
        }
      }
    }
    void checkTime(Object? raw) {
      final cells = raw as Map<String, dynamic>;
      for (final cell in cells.entries) {
        if (SyncKeyBuilder.parseReadingTimeKey(cell.key) == null ||
            cell.value is! int ||
            (cell.value as int) < 0) {
          throw const FormatException('Invalid reading time');
        }
      }
    }

    checkTime(json['ownReadingTime']);
    checkTime(json['externalReadingTime']);
    if (json.containsKey('readingTimeCleared')) {
      for (final writer in (json['readingTimeCleared'] as Map).values) {
        checkTime(writer);
      }
    }
    // Renaming a device only changes its manifest, not its library digest.
    if (manifest != null && manifest.deviceName.isNotEmpty) {
      json['deviceName'] = manifest.deviceName;
    }
    final snapshot = DeviceStateSnapshot.fromJson(json);
    if (manifest != null &&
        snapshot.computeSemanticHash() != manifest.stateHash) {
      throw const FormatException('Device snapshot does not match manifest');
    }
    return snapshot;
  }
}
