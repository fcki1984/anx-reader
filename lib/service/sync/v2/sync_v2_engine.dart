import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/book_index/book_memory.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/book_memory_sync.dart';
import 'package:anx_reader/service/sync/v2/calibre_db_bridge.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_optional_modules.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class SyncV2Options {
  const SyncV2Options({
    this.enableCalibreBridge = true,
    this.syncAiHistory = false,
    this.syncBookMemory = false,
    this.syncGeneralSettings = false,
    this.syncAiApiKeys = false,
    this.syncAppearanceSettings = false,
    this.forceCalibreRead = false,
    this.computeMissingMd5 = true,
  });

  final bool enableCalibreBridge;
  final bool syncAiHistory;
  final bool syncBookMemory;
  final bool syncGeneralSettings;
  final bool syncAiApiKeys;
  final bool syncAppearanceSettings;
  final bool forceCalibreRead;
  final bool computeMissingMd5;
}

class SyncV2RunResult {
  const SyncV2RunResult({
    required this.success,
    required this.deviceId,
    required this.localDbUpdated,
    required this.remoteStateUploaded,
    required this.calibreBridgeImported,
    required this.calibreBridgePushed,
    required this.remoteDevicesSeen,
    required this.booksMerged,
    required this.notesMerged,
    required this.readingTimeCellsUpdated,
    required this.progressNotices,
    this.errorMessage,
  });

  final bool success;
  final String deviceId;
  final bool localDbUpdated;
  final bool remoteStateUploaded;
  final int calibreBridgeImported;
  final bool calibreBridgePushed;
  final int remoteDevicesSeen;
  final int booksMerged;
  final int notesMerged;
  final int readingTimeCellsUpdated;
  final List<ProgressJumpNotice> progressNotices;
  final String? errorMessage;
}

/// Core Per-Device Single-Writer Sync v2 Engine (Option A+).
///
/// Guarantees:
/// - Each device ONLY writes under `/anx/sync_v2/devices/<device_id>/` -> zero
///   write races, zero ETag/412 failures, zero conflict popups.
/// - Seamless 3-way bridge with `/anx/database7.db` for `anx-calibre-manager`.
/// - Opt-in AI history and grouped settings sync.
class SyncV2Engine {
  SyncV2Engine({
    required this.metaStore,
    this.bookMemory,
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
  final BookMemory? bookMemory;
  final Future<List<AiChatHistoryEntry>> Function()? _readLocalAiHistory;
  final Future<void> Function(List<AiChatHistoryEntry> entries)?
      _replaceLocalAiHistory;
  final Future<Map<String, dynamic>> Function()? _readLocalPrefsBackup;
  final Future<void> Function(Map<String, dynamic> entries)?
      _applyLocalPrefsEntries;

  static const String _kvLastStateHash = 'v2_last_uploaded_state_hash';
  static const String _kvLastManifest = 'v2_last_published_manifest';
  static const String _kvLastSyncIso = 'v2_last_sync_iso';

  /// Runs a full fast-channel Sync v2 cycle (metadata + optional modules +
  /// optional `anx-calibre-manager` bridge). Never shows blocking UI dialogs.
  Future<SyncV2RunResult> runMetadataSync({
    required SyncClientBase client,
    required Database localDb,
    SyncV2Options options = const SyncV2Options(),
  }) async {
    final deviceId = await metaStore.getOrCreateDeviceId();
    final deviceName = await metaStore.getOrCreateDeviceName();
    final clock = await metaStore.loadClock();

    try {
      // 1. Ensure Sync v2 device root exists.
      await client.mkdirAll('anx/sync_v2/devices/$deviceId');

      // 2. Snapshot local SQLite and reconcile with local entity metadata.
      final localRawBefore = await SqliteSnapshotCodec.extractRawSnapshot(
        localDb,
        computeMissingLocalMd5: options.computeMissingMd5,
      );
      final localState = await SqliteSnapshotCodec.buildLocalDeviceSnapshot(
        deviceId: deviceId,
        deviceName: deviceName,
        raw: localRawBefore,
        metaStore: metaStore,
        clock: clock,
      );

      // 3. Discover other devices under `/anx/sync_v2/devices/`.
      final deviceDirs = await client.safeReadDir('anx/sync_v2/devices');
      final remoteDeviceIds = deviceDirs
          .where((e) => e.isDir == true && (e.name?.isNotEmpty ?? false))
          .map((e) => e.name!.replaceAll('/', '').trim())
          .where((id) => id.isNotEmpty && id != deviceId && !id.startsWith('.'))
          .toList()
        ..sort();

      final cachedDevices = await metaStore.loadRemoteDevices();
      final remoteSnapshots = <DeviceStateSnapshot>[];
      final remoteMemoryHashes = <String, Map<String, String>>{};

      for (final otherId in remoteDeviceIds) {
        final snapshot = await _loadOrFetchRemoteDeviceState(
          client: client,
          otherDeviceId: otherId,
          cached: cachedDevices[otherId],
          clock: clock,
          memoryHashes: options.syncBookMemory ? remoteMemoryHashes : null,
        );
        if (snapshot != null) {
          remoteSnapshots.add(snapshot);
        }
      }

      // 4. Optional `anx-calibre-manager` bridge pull from `/anx/database7.db`.
      CalibreBridgePullResult bridgePull = const CalibreBridgePullResult();
      if (options.enableCalibreBridge) {
        try {
          bridgePull = await CalibreDbBridge.pullExternalDelta(
            client: client,
            metaStore: metaStore,
            clock: clock,
            forceRead: options.forceCalibreRead,
          );
          if (bridgePull.deltaSnapshot != null) {
            remoteSnapshots.add(bridgePull.deltaSnapshot!);
          }
        } catch (e, s) {
          AnxLog.warning('SyncV2: Calibre bridge pull failed (non-fatal): $e', s);
          await metaStore.appendLog(
            level: 'warning',
            summary: 'Calibre bridge pull skipped',
            details: e.toString(),
          );
        }
      }

      // 5. Deterministic pure CRDT-lite + field-level HLC merge.
      final knownCounters = await metaStore.loadAllReadingTimeCounters();
      final appliedTotals = await metaStore.loadAppliedReadingTotals();
      final outcome = SyncV2Merger.merge(
        localDeviceId: deviceId,
        localState: localState,
        knownReadingCountersByDevice: knownCounters,
        remoteStates: remoteSnapshots,
        currentAppliedReadingTotals: appliedTotals,
      );

      // 6. Apply merged state to local app_database.db when needed.
      if (outcome.localDbChanged) {
        await SqliteSnapshotCodec.applyMergedOutcomeToLocalDb(
          localDb,
          outcome,
        );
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
      );
      await metaStore.saveClock(clock);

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
      );

      final ownStateHash = finalOwnSnapshot.computeSemanticHash();
      final lastUploadedHash = await metaStore.getKv(_kvLastStateHash);
      var remoteStateUploaded = false;

      if (ownStateHash != lastUploadedHash) {
        final stateBytes =
            Uint8List.fromList(utf8.encode(jsonEncode(finalOwnSnapshot.toJson())));
        await client.writeBytesAtomic(
          'anx/sync_v2/devices/$deviceId/state.json',
          stateBytes,
        );
        await metaStore.setKv(_kvLastStateHash, ownStateHash);
        remoteStateUploaded = true;
      }

      // 9. Optional modules.
      String? aiHash;
      String? settingsHash;
      Map<String, String> bookMemoryHashes = const {};
      final localRawAfter = outcome.localDbChanged
          ? await SqliteSnapshotCodec.extractRawSnapshot(localDb)
          : localRawBefore;

      if (options.syncAiHistory) {
        try {
          final idToKey = <int, String>{
            for (final b in localRawAfter.books.values) b.localId: b.bookKey,
          };
          final keyToId = <String, int>{
            for (final b in localRawAfter.books.values) b.bookKey: b.localId,
          };
          aiHash = await SyncOptionalModules.syncAiHistory(
            client: client,
            metaStore: metaStore,
            localDeviceId: deviceId,
            remoteDeviceIds: remoteDeviceIds,
            localBookIdToKey: idToKey,
            bookKeyToLocalId: keyToId,
            readLocalHistory: _readLocalAiHistory,
            replaceLocalHistory: _replaceLocalAiHistory,
          );
        } catch (e, s) {
          AnxLog.warning('SyncV2: AI history sync failed (non-fatal): $e', s);
          await metaStore.appendLog(
            level: 'warning',
            summary: 'AI history sync skipped',
            details: e.toString(),
          );
        }
      }

      if (options.syncBookMemory) {
        try {
          bookMemoryHashes = await BookMemorySync.run(
            memory: bookMemory ?? BookMemory.instance,
            client: client,
            localDeviceId: deviceId,
            remoteHashes: remoteMemoryHashes,
            bookKeys: {
              for (final book in localRawAfter.books.values)
                if (!book.isDeleted && book.fileMd5 != null)
                  book.fileMd5!.trim().toLowerCase(),
            },
          );
        } catch (e, s) {
          AnxLog.warning('SyncV2: book memory sync failed (non-fatal): $e', s);
          await metaStore.appendLog(
            level: 'warning',
            summary: 'Book memory sync skipped',
            details: e.toString(),
          );
        }
      }

      if (options.syncGeneralSettings || options.syncAppearanceSettings) {
        try {
          settingsHash = await SyncOptionalModules.syncSettings(
            client: client,
            metaStore: metaStore,
            clock: clock,
            localDeviceId: deviceId,
            remoteDeviceIds: remoteDeviceIds,
            syncGeneral: options.syncGeneralSettings,
            syncApiKeys: options.syncAiApiKeys,
            syncAppearance: options.syncAppearanceSettings,
            readLocalPrefsBackup: _readLocalPrefsBackup,
            applyLocalPrefsEntries: _applyLocalPrefsEntries,
          );
          await metaStore.saveClock(clock);
        } catch (e, s) {
          AnxLog.warning('SyncV2: settings sync failed (non-fatal): $e', s);
          await metaStore.appendLog(
            level: 'warning',
            summary: 'Settings sync skipped',
            details: e.toString(),
          );
        }
      }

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
        bookMemoryHashes: bookMemoryHashes,
      );
      final stableManifest = jsonEncode(manifest.toJson()
        ..remove('updatedAtIso')
        ..remove('latestHlc'));
      if (stableManifest != await metaStore.getKv(_kvLastManifest)) {
        await client.writeBytesAtomic(
          'anx/sync_v2/devices/$deviceId/manifest.json',
          Uint8List.fromList(utf8.encode(jsonEncode(manifest.toJson()))),
        );
        await metaStore.setKv(_kvLastManifest, stableManifest);
      }

      // 10. Optional `anx-calibre-manager` bridge push to `/anx/database7.db`.
      var calibrePushed = false;
      if (options.enableCalibreBridge) {
        try {
          calibrePushed = await CalibreDbBridge.pushMergedSnapshotIfNeeded(
            client: client,
            metaStore: metaStore,
            localAfterMerge: localRawAfter,
            pullResult: bridgePull,
          );
        } catch (e, s) {
          AnxLog.warning('SyncV2: Calibre bridge push failed (non-fatal): $e', s);
          await metaStore.appendLog(
            level: 'warning',
            summary: 'Calibre bridge projection skipped',
            details: e.toString(),
          );
        }
      }

      await metaStore.setKv(_kvLastSyncIso, DateTime.now().toIso8601String());

      final summary =
          'Sync v2 OK (devices=${remoteDeviceIds.length}, books=${outcome.booksUpdatedCount}, notes=${outcome.notesUpdatedCount}, rt=${outcome.readingTimeCellsUpdated}, upload=$remoteStateUploaded, calibreIn=${bridgePull.importedCount}, calibreOut=$calibrePushed)';
      AnxLog.info(summary);
      await metaStore.appendLog(level: 'info', summary: summary);

      return SyncV2RunResult(
        success: true,
        deviceId: deviceId,
        localDbUpdated: outcome.localDbChanged,
        remoteStateUploaded: remoteStateUploaded,
        calibreBridgeImported: bridgePull.importedCount,
        calibreBridgePushed: calibrePushed,
        remoteDevicesSeen: remoteDeviceIds.length,
        booksMerged: outcome.booksUpdatedCount,
        notesMerged: outcome.notesUpdatedCount,
        readingTimeCellsUpdated: outcome.readingTimeCellsUpdated,
        progressNotices: outcome.progressNotices,
      );
    } catch (e, s) {
      AnxLog.severe('SyncV2: metadata sync failed: $e', s);
      await metaStore.appendLog(
        level: 'error',
        summary: 'Sync v2 failed',
        details: e.toString(),
      );
      return SyncV2RunResult(
        success: false,
        deviceId: deviceId,
        localDbUpdated: false,
        remoteStateUploaded: false,
        calibreBridgeImported: 0,
        calibreBridgePushed: false,
        remoteDevicesSeen: 0,
        booksMerged: 0,
        notesMerged: 0,
        readingTimeCellsUpdated: 0,
        progressNotices: const [],
        errorMessage: e.toString(),
      );
    }
  }

  Future<DeviceStateSnapshot?> _loadOrFetchRemoteDeviceState({
    required SyncClientBase client,
    required String otherDeviceId,
    required CachedRemoteDevice? cached,
    required HlcClock clock,
    required Map<String, Map<String, String>>? memoryHashes,
  }) async {
    final manifestPath = 'anx/sync_v2/devices/$otherDeviceId/manifest.json';
    final statePath = 'anx/sync_v2/devices/$otherDeviceId/state.json';

    DeviceManifest? manifest;
    try {
      final manifestBytes = await client.readBytes(manifestPath);
      if (manifestBytes != null && manifestBytes.isNotEmpty) {
        final decoded = jsonDecode(utf8.decode(manifestBytes));
        if (decoded is Map) {
          manifest = DeviceManifest.fromJson(
            decoded.map((k, v) => MapEntry(k.toString(), v)),
          );
          if (manifest.bookMemoryHashes.isNotEmpty) {
            memoryHashes?[otherDeviceId] = manifest.bookMemoryHashes;
          }
        }
      }
    } catch (e) {
      AnxLog.warning('SyncV2: failed to read manifest for $otherDeviceId: $e');
    }

    // Fast path: unchanged stateHash -> reuse cached parsed state without
    // re-downloading state.json!
    if (manifest != null &&
        cached != null &&
        manifest.stateHash.isNotEmpty &&
        cached.stateHash == manifest.stateHash &&
        cached.cachedStateJson != null) {
      try {
        final decoded = jsonDecode(cached.cachedStateJson!);
        if (decoded is Map) {
          final snap = DeviceStateSnapshot.fromJson(
            decoded.map((k, v) => MapEntry(k.toString(), v)),
          );
          clock.observe(snap.latestHlc);
          return snap;
        }
      } catch (_) {}
    }

    // Download fresh state.json
    Uint8List? stateBytes;
    try {
      stateBytes = await client.readBytes(statePath);
    } catch (e) {
      AnxLog.warning('SyncV2: failed to read state.json for $otherDeviceId: $e');
      return null;
    }
    if (stateBytes == null || stateBytes.isEmpty) {
      return null;
    }

    try {
      final rawStr = utf8.decode(stateBytes);
      final decoded = jsonDecode(rawStr);
      if (decoded is! Map) return null;
      final snap = DeviceStateSnapshot.fromJson(
        decoded.map((k, v) => MapEntry(k.toString(), v)),
      );
      clock.observe(snap.latestHlc);
      await metaStore.upsertRemoteDevice(
        CachedRemoteDevice(
          deviceId: otherDeviceId,
          deviceName: manifest?.deviceName ?? snap.deviceName,
          platform: manifest?.platform ?? 'unknown',
          lastSeenAt: manifest?.updatedAtIso ?? snap.generatedAtIso,
          stateHash: manifest?.stateHash ?? snap.computeSemanticHash(),
          aiHash: manifest?.aiHistoryHash,
          settingsHash: manifest?.settingsHash,
          cachedStateJson: rawStr,
        ),
      );
      return snap;
    } catch (e) {
      AnxLog.warning('SyncV2: corrupt state.json for $otherDeviceId: $e');
      return null;
    }
  }
}
