import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/note_excerpts.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class CalibreBridgePullResult {
  const CalibreBridgePullResult({
    this.deltaSnapshot,
    this.remoteRawSnapshot,
    this.remoteSha256,
    this.remoteRawEtag,
    this.remoteExists = false,
    this.importedCount = 0,
    this.refreshNotes = false,
  });

  /// Synthetic remote device snapshot representing ONLY external changes made
  /// directly on `/anx/database7.db` (e.g. `anx-calibre-manager` Calibre push
  /// or KOReader progress sync).
  final DeviceStateSnapshot? deltaSnapshot;

  /// Full raw snapshot currently present in `/anx/database7.db`.
  final RawSqliteSnapshot? remoteRawSnapshot;

  final String? remoteSha256;
  final String? remoteRawEtag;
  final bool remoteExists;
  final int importedCount;
  final bool refreshNotes;
}

/// Silent 3-way bridge between Sync v2 and `/anx/database7.db` for seamless
/// interoperability with `ptbsare/anx-calibre-manager` (Calibre push, web
/// library stats, and KOReader sync) with ZERO conflict popups.
class CalibreDbBridge {
  static const String _kvBaseSha = 'calibre_bridge_base_sha256';
  static const String _kvBaseJson = 'calibre_bridge_base_raw_json';
  static const String _kvRemoteSig = 'calibre_bridge_last_remote_sig';

  static String get remoteDbPath => 'anx/database$currentDbVersion.db';

  /// Pulls `/anx/database7.db` (skipping download when remote props & baseline
  /// confirm no external write occurred) and produces a deterministic 3-way
  /// delta snapshot against the last bridged baseline.
  static Future<CalibreBridgePullResult> pullExternalDelta({
    required SyncClientBase client,
    required SyncMetaStore metaStore,
    required HlcClock clock,
    bool forceRead = false,
    Map<String, int>? previousNative,
    DeviceStateSnapshot? localState,
    Iterable<DeviceStateSnapshot> peers = const [],
  }) async {
    final remoteProps = await client.readProps(remoteDbPath);
    if (remoteProps == null) {
      return const CalibreBridgePullResult(remoteExists: false);
    }

    final normEtag = SyncClientBase.normalizeEtag(remoteProps.eTag);
    final currentSig =
        '${normEtag ?? ''}|${remoteProps.size ?? ''}|${remoteProps.mTime?.millisecondsSinceEpoch ?? ''}';
    final savedSig = await metaStore.getKv(_kvRemoteSig);
    final savedBaseJson = await metaStore.getKv(_kvBaseJson);

    if (!forceRead &&
        normEtag != null &&
        savedSig == currentSig &&
        savedBaseJson != null) {
      RawSqliteSnapshot? cachedRemote;
      try {
        cachedRemote = RawSqliteSnapshot.fromJson(
          (jsonDecode(savedBaseJson) as Map)
              .map((k, v) => MapEntry(k.toString(), v)),
        );
      } catch (_) {}
      return CalibreBridgePullResult(
        remoteExists: true,
        remoteRawSnapshot: cachedRemote,
        remoteSha256: await metaStore.getKv(_kvBaseSha),
        remoteRawEtag: remoteProps.eTag,
      );
    }

    final tempDir = await getAnxTempDir();
    final tempPath = p.join(
      tempDir.path,
      'calibre_bridge_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    try {
      await client.downloadFile(remoteDbPath, tempPath);
      final file = File(tempPath);
      if (!file.existsSync() || file.lengthSync() < 1024) {
        return CalibreBridgePullResult(
          remoteExists: true,
          remoteRawEtag: remoteProps.eTag,
        );
      }

      final bytes = await file.readAsBytes();
      final remoteSha = sha256.convert(bytes).toString();
      final savedSha = await metaStore.getKv(_kvBaseSha);
      if (!forceRead && savedSha == remoteSha && savedBaseJson != null) {
        await metaStore.setKv(_kvRemoteSig, currentSig);
        RawSqliteSnapshot? cachedRemote;
        try {
          cachedRemote = RawSqliteSnapshot.fromJson(
            (jsonDecode(savedBaseJson) as Map)
                .map((k, v) => MapEntry(k.toString(), v)),
          );
        } catch (_) {}
        return CalibreBridgePullResult(
          remoteExists: true,
          remoteRawSnapshot: cachedRemote,
          remoteSha256: remoteSha,
          remoteRawEtag: remoteProps.eTag,
        );
      }

      final validation = await DatabaseSyncManager.validateDatabaseFile(
        tempPath,
        detached: true,
        requireNonEmptyBooks: false,
      );
      if (!validation.isValid) {
        AnxLog.warning(
          'CalibreDbBridge: skipping invalid remote database7.db (${validation.error})',
        );
        return CalibreBridgePullResult(
          remoteExists: true,
          remoteRawEtag: remoteProps.eTag,
        );
      }

      final (remoteRaw, projection, columns) = await _extractFromFile(tempPath);
      Map<String, T>? projected<T>(String column) {
        final data = projection?[column] as String?;
        return data == null ? null : Map<String, T>.from(jsonDecode(data));
      }

      RawSqliteSnapshot? baseRaw;
      var revisions = const <String, List<String>>{};
      if (savedBaseJson != null) {
        try {
          final saved = jsonDecode(savedBaseJson) as Map<String, dynamic>;
          baseRaw = RawSqliteSnapshot.fromJson(saved);
          if (saved['noteRevisions'] case Map<String, dynamic> prior) {
            revisions = prior.map((k, v) => MapEntry(k, List<String>.from(v)));
          }
        } catch (_) {
          baseRaw = null;
        }
      }

      final projectedNotes = projected<String>('notes');
      final projectedDetails = projected<String>('note_details');
      final (deltaSnapshot, importedCount) = buildDeltaSnapshot(
        remoteRaw: remoteRaw,
        projectedNotes: projectedNotes,
        projectedDetails: projectedDetails,
        projectedProgress: projected<String>('progress'),
        projectedDeletes: projected<bool>('deletions'),
        nativeSeconds: projected<int>('seconds') ?? previousNative,
        hasReferences: columns.contains('reference_json'),
        hasSources: columns.contains('excerpt_sources_json'),
        noteRevisions: revisions,
        keptNotes: await DeletionReview.keptMirrorNotes(metaStore, remoteSha),
        localState: localState,
        peers: peers,
        baseRaw: baseRaw,
        clock: clock,
      );

      return CalibreBridgePullResult(
        deltaSnapshot: deltaSnapshot,
        // A retry can find the edited text already committed locally while the
        // raw mirror still has offsets for the old text. Refresh it once.
        refreshNotes: deltaSnapshot?.notes.isNotEmpty == true ||
            remoteRaw.notes.entries.any((entry) {
              final before = baseRaw?.notes[entry.key];
              return before != null &&
                  !entry.value.type.startsWith(BookNote.thoughtPrefix) &&
                  (!entry.value.readerNoteEquals(before) ||
                      !entry.value.styleEquals(before) ||
                      entry.value.excerptSourcesJson !=
                          before.excerptSourcesJson) &&
                  (projectedNotes?[entry.key] != _noteHash(entry.value) ||
                      projectedDetails != null &&
                          projectedDetails[entry.key] !=
                              _noteDetailsHash(entry.value));
            }),
        remoteRawSnapshot: remoteRaw,
        remoteSha256: remoteSha,
        remoteRawEtag: remoteProps.eTag,
        remoteExists: true,
        importedCount: importedCount,
      );
    } finally {
      final f = File(tempPath);
      if (f.existsSync()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  /// Legacy mirrors lack a breakdown. Only subtract already-published
  /// contributions, never seconds newly read since this device's last sync.
  static Map<String, int> nativeTotals(Map<String, Map<String, int>> counters,
      [Iterable<DeviceStateSnapshot> peers = const []]) {
    final native = <String, int>{};
    for (final device in counters.entries) {
      if (device.key == externalBridgeDeviceId) continue;
      for (final cell in device.value.entries) {
        native[cell.key] = (native[cell.key] ?? 0) + cell.value;
      }
    }
    for (final peer in peers) {
      for (final cell in peer.ownReadingTime.entries) {
        final increase = cell.value - (counters[peer.deviceId]?[cell.key] ?? 0);
        if (increase > 0) native[cell.key] = (native[cell.key] ?? 0) + increase;
      }
    }
    return native;
  }

  /// Pure 3-way diff between [remoteRaw] (`anx/database7.db`) and [baseRaw]
  /// (last bridged baseline), emitting a synthetic [DeviceStateSnapshot] that
  /// merges seamlessly through [SyncV2Merger].
  static (DeviceStateSnapshot?, int) buildDeltaSnapshot({
    required RawSqliteSnapshot remoteRaw,
    Map<String, int>? nativeSeconds,
    Map<String, String>? projectedNotes,
    Map<String, String>? projectedDetails,
    Map<String, String>? projectedProgress,
    bool hasReferences = true,
    bool hasSources = true,
    Map<String, List<String>> noteRevisions = const {},
    Set<String> keptNotes = const {},
    DeviceStateSnapshot? localState,
    Iterable<DeviceStateSnapshot> peers = const [],
    Map<String, bool>? projectedDeletes,
    required RawSqliteSnapshot? baseRaw,
    required HlcClock clock,
  }) {
    final books = <String, SyncBookRecord>{};
    final notes = <String, SyncNoteRecord>{};
    final groups = <String, SyncGroupRecord>{};
    final tags = <String, SyncTagRecord>{};
    final bookTags = <String, SyncBookTagRecord>{};
    final themes = <String, SyncThemeRecord>{};
    final extReading = <String, int>{};

    var importedCount = 0;

    HlcTimestamp stampForBootstrap(String? iso) {
      final dt = iso == null ? null : DateTime.tryParse(iso);
      return HlcTimestamp(
        wallTimeMs: dt?.millisecondsSinceEpoch ?? 1,
        counter: 0,
        nodeId: externalBridgeDeviceId,
      );
    }

    HlcTimestamp freshExternalTick() {
      final ticked = clock.tick();
      return HlcTimestamp(
        wallTimeMs: ticked.wallTimeMs,
        counter: ticked.counter,
        nodeId: externalBridgeDeviceId,
      );
    }

    // ---- 1. Books ----
    for (final entry in remoteRaw.books.entries) {
      final key = entry.key;
      final r = entry.value;
      final b = baseRaw?.books[key];
      var native = localState?.books[key];
      for (final peer in peers) {
        final other = peer.books[key];
        if (other != null &&
            (native == null || other.progressHlc > native.progressHlc)) {
          native = other;
        }
      }
      final acceptProgress =
          _acceptProgress(r, b, native, projectedProgress?[key]);

      if (baseRaw == null) {
        // First time observing remote database7.db: seed from historical time
        // so existing local newer progress still wins naturally.
        final s = stampForBootstrap(r.updateTimeIso);
        books[key] = SyncBookRecord(
          bookKey: key,
          fileMd5: r.fileMd5,
          title: r.title,
          author: r.author,
          description: r.description,
          coverPath: r.coverPath,
          filePath: r.filePath,
          rating: r.rating,
          groupKey: r.groupKey,
          createTimeIso: r.createTimeIso,
          metaHlc: s,
          lastReadPosition: r.lastReadPosition,
          readingPercentage: r.readingPercentage,
          progressUpdateTimeIso: r.updateTimeIso,
          progressHlc: !acceptProgress
              ? HlcTimestamp.zero
              : native == null
                  ? s
                  : freshExternalTick(),
          isDeleted: r.isDeleted,
          deletedAtMs: r.deletedAtMs,
          deleteHlc: s,
        );
        importedCount++;
      } else if (b == null) {
        // Newly pushed book from Calibre / anx-calibre-manager!
        final s = freshExternalTick();
        books[key] = SyncBookRecord(
          bookKey: key,
          fileMd5: r.fileMd5,
          title: r.title,
          author: r.author,
          description: r.description,
          coverPath: r.coverPath,
          filePath: r.filePath,
          rating: r.rating,
          groupKey: r.groupKey,
          createTimeIso: r.createTimeIso,
          metaHlc: s,
          lastReadPosition: r.lastReadPosition,
          readingPercentage: r.readingPercentage,
          progressUpdateTimeIso: r.updateTimeIso,
          progressHlc: acceptProgress && r.lastReadPosition.isNotEmpty
              ? s
              : HlcTimestamp.zero,
          isDeleted: r.isDeleted,
          deletedAtMs: r.deletedAtMs,
          deleteHlc: s,
        );
        importedCount++;
      } else {
        final metaChanged = !r.metaEquals(b);
        final progressChanged = acceptProgress && !r.progressEquals(b);
        // The native snapshot already carries the user's explicit deletion.
        // Do not turn its mirror into a newer, unconfirmed external change.
        final deleteChanged =
            r.isDeleted != b.isDeleted && projectedDeletes?[key] != r.isDeleted;
        if (metaChanged || progressChanged || deleteChanged) {
          books[key] = SyncBookRecord(
            bookKey: key,
            fileMd5: r.fileMd5,
            title: r.title,
            author: r.author,
            description: r.description,
            coverPath: r.coverPath,
            filePath: r.filePath,
            rating: r.rating,
            groupKey: r.groupKey,
            createTimeIso: r.createTimeIso,
            metaHlc: metaChanged ? freshExternalTick() : HlcTimestamp.zero,
            lastReadPosition: r.lastReadPosition,
            readingPercentage: r.readingPercentage,
            progressUpdateTimeIso: r.updateTimeIso,
            progressHlc:
                progressChanged ? freshExternalTick() : HlcTimestamp.zero,
            isDeleted: r.isDeleted,
            deletedAtMs: r.deletedAtMs,
            deleteHlc: deleteChanged ? freshExternalTick() : HlcTimestamp.zero,
          );
          importedCount++;
        }
      }
    }

    // ---- 2. Notes ----
    // A mirror can show only one revision. Never acknowledge hidden concurrent
    // edits, or treat a discussion post as a new writer on its own projection.
    (RawNoteRow?, List<String>) projectedNote(String key) {
      final baseline = baseRaw?.notes[key];
      final saved = noteRevisions[key];
      bool matches(RawNoteRow row) =>
          projectedNotes?[key] == _noteHash(row) &&
          (projectedDetails == null ||
              projectedDetails[key] == _noteDetailsHash(row));
      if (baseline != null &&
          saved != null &&
          (projectedNotes == null || matches(baseline))) {
        return (baseline, saved);
      }
      // A peer may have replaced our baseline before the external edit.
      // Compare against the actual projection, including its source IDs.
      for (final state in [if (localState != null) localState, ...peers]) {
        final note = state.notes[key];
        if (note == null || note.isDeleted) continue;
        final row = RawNoteRow.fromJson({
          ...note.toJson(),
          'excerptSourcesJson': note.excerptSourcesJson,
        });
        if (matches(row) ||
            projectedNotes == null &&
                baseline != null &&
                row.readerNoteEquals(baseline) &&
                row.excerptSourcesJson == baseline.excerptSourcesJson) {
          return (
            projectedNotes == null ? baseline : row,
            _visibleRevisions(note)
          );
        }
      }
      return (baseline, const []);
    }

    ThoughtVersions externalEdit(
            List<String> seen, HlcTimestamp stamp, String? text,
            [String? sources]) =>
        ThoughtVersions.fromJson({
          'heads': {stamp.encode(): text},
          'seen': seen,
        }).withSources(sources);

    for (final entry in remoteRaw.notes.entries) {
      final key = entry.key;
      final r = entry.value;
      if (r.type.startsWith(BookNote.thoughtPrefix)) continue;
      final matchesOriginal = projectedNotes?[key] == _noteHash(r);
      // Most projected notes have not changed. Avoid materializing their
      // version histories just to compare a fully matching fingerprint.
      if (matchesOriginal &&
          projectedDetails != null &&
          projectedDetails[key] == _noteDetailsHash(r)) {
        continue;
      }
      final native = localState?.notes[key];
      final (b, seen) = projectedNote(key);
      final referenceChanged = hasReferences &&
          r.referenceJson != b?.referenceJson &&
          (native == null || r.referenceJson != native.referenceJson);
      final sourcesChanged =
          hasSources && r.excerptSourcesJson != b?.excerptSourcesJson;
      if (matchesOriginal &&
          projectedDetails == null &&
          (b == null || !referenceChanged && !sourcesChanged)) {
        continue;
      }

      final styleChanged = (b == null ||
              r.content != b.content ||
              r.chapter != b.chapter ||
              r.color != b.color ||
              r.type != b.type) &&
          (native == null ||
              r.content != native.content ||
              r.chapter != native.chapter ||
              r.color != native.color ||
              r.type != native.type);
      final readerChanged =
          b == null || !r.readerNoteEquals(b) || sourcesChanged;
      if (!styleChanged && !readerChanged && !referenceChanged) continue;

      final stamp = baseRaw == null && b == null
          ? stampForBootstrap(r.updateTimeIso)
          : freshExternalTick();
      // A legacy editor can duplicate a paragraph while its original offsets
      // still validate. Do not assign a post ID to an ambiguous copy.
      final sources = b != null &&
              !r.readerNoteEquals(b) &&
              r.excerptSourcesJson != null &&
              r.excerptSourcesJson == b.excerptSourcesJson
          ? NoteExcerpts.reanchor(
              b.readerNote, b.excerptSourcesJson, r.readerNote)
          : r.excerptSourcesJson;
      final editText = readerChanged &&
          r.type != 'bookmark' &&
          (native == null ||
              native.isDeleted ||
              (native.readerNote ?? '') != (r.readerNote ?? '') ||
              hasSources && native.excerptSourcesJson != sources);
      var note = SyncNoteRecord(
        noteKey: key,
        bookKey: r.bookKey,
        cfi: r.cfi,
        type: r.type,
        content: r.content,
        chapter: r.chapter,
        color: r.color,
        styleHlc: styleChanged ? stamp : HlcTimestamp.zero,
        referenceJson: r.referenceJson,
        referenceHlc: referenceChanged ? stamp : HlcTimestamp.zero,
        readerNote: r.readerNote,
        readerNoteHlc: HlcTimestamp.zero,
        createTimeIso: r.createTimeIso,
        updateTimeIso: r.updateTimeIso,
        isDeleted: false,
        deleteHlc: b == null && (native == null || native.isDeleted)
            ? stamp
            : HlcTimestamp.zero,
      );
      if (editText) {
        note = note.withHistory(
            externalEdit(seen, stamp, r.readerNote ?? '', sources));
      } else if (b != null && !styleChanged && !referenceChanged) {
        // A previous attempt already committed this edit to SQLite. Retry
        // the failed upload without manufacturing another text revision.
        continue;
      }
      notes[key] = note;
      importedCount++;
    }
    // A missing note is a deletion only if it was in the actual projection.
    // Older unprojected files can use the device's last successful baseline.
    final previousKeys =
        projectedNotes?.keys ?? baseRaw?.notes.keys ?? const <String>[];
    for (final key in previousKeys) {
      if (remoteRaw.notes.containsKey(key) ||
          keptNotes.contains(key) ||
          localState?.notes[key]?.isDeleted == true) {
        continue;
      }
      final (b, seen) = projectedNote(key);
      if (b == null ||
          b.type.startsWith(BookNote.thoughtPrefix) ||
          !remoteRaw.books.containsKey(b.bookKey)) {
        continue;
      }
      final stamp = freshExternalTick();
      final deleted = SyncNoteRecord(
        noteKey: key,
        bookKey: b.bookKey,
        cfi: b.cfi,
        type: b.type,
        content: b.content,
        chapter: b.chapter,
        color: b.color,
        styleHlc: HlcTimestamp.zero,
        readerNoteHlc: HlcTimestamp.zero,
        createTimeIso: b.createTimeIso,
        updateTimeIso: DateTime.now().toIso8601String(),
        isDeleted: true,
        deleteHlc: stamp,
      );
      notes[key] = deleted.tracksText
          ? deleted.withHistory(externalEdit(seen, stamp, null))
          : deleted;
      importedCount++;
    }

    // ---- 3. Groups / Tags / BookTags / Themes ----
    for (final entry in remoteRaw.groups.entries) {
      final b = baseRaw?.groups[entry.key];
      if (baseRaw == null || b == null || !entry.value.contentEquals(b)) {
        final g = entry.value;
        groups[entry.key] = SyncGroupRecord(
          groupKey: g.groupKey,
          manualOrder: g.manualOrder ?? b?.manualOrder,
          name: g.name,
          parentKey: g.parentKey,
          isDeleted: g.isDeleted,
          createTimeIso: g.createTimeIso,
          updateTimeIso: g.updateTimeIso,
          hlc: baseRaw == null
              ? stampForBootstrap(g.updateTimeIso)
              : freshExternalTick(),
        );
      }
    }
    for (final entry in remoteRaw.tags.entries) {
      final b = baseRaw?.tags[entry.key];
      if (baseRaw == null || b == null || !entry.value.contentEquals(b)) {
        final t = entry.value;
        tags[entry.key] = SyncTagRecord(
          tagKey: t.tagKey,
          name: t.name,
          colorValue: t.colorValue,
          isDeleted: false,
          hlc: baseRaw == null ? stampForBootstrap(null) : freshExternalTick(),
        );
      }
    }
    for (final entry in remoteRaw.bookTags.entries) {
      if (baseRaw == null || !baseRaw.bookTags.containsKey(entry.key)) {
        final bt = entry.value;
        bookTags[entry.key] = SyncBookTagRecord(
          key: bt.key,
          bookKey: bt.bookKey,
          tagKey: bt.tagKey,
          isDeleted: false,
          hlc: baseRaw == null ? stampForBootstrap(null) : freshExternalTick(),
        );
      }
    }
    for (final entry in remoteRaw.themes.entries) {
      if (baseRaw == null || !baseRaw.themes.containsKey(entry.key)) {
        final th = entry.value;
        themes[entry.key] = SyncThemeRecord(
          themeKey: th.themeKey,
          backgroundColor: th.backgroundColor,
          textColor: th.textColor,
          backgroundImagePath: th.backgroundImagePath,
          isDeleted: false,
          hlc: baseRaw == null ? stampForBootstrap(null) : freshExternalTick(),
        );
      }
    }

    // ---- 4. External Reading Time (e.g. KOReader synced into anx-calibre-manager) ----
    for (final entry in remoteRaw.readingTotals.entries) {
      // database7.db mirrors the sum of all writers. Only the part not
      // contributed by v2 devices belongs to the external counter.
      final remoteTotal = entry.value - (nativeSeconds?[entry.key] ?? 0);
      if (remoteTotal <= 0) continue;
      if (baseRaw == null || nativeSeconds != null) {
        extReading[entry.key] = remoteTotal;
      } else {
        final baseTotal = baseRaw.readingTotals[entry.key] ?? 0;
        if (remoteTotal > baseTotal) {
          extReading[entry.key] = remoteTotal;
          importedCount++;
        }
      }
    }

    if (books.isEmpty &&
        notes.isEmpty &&
        groups.isEmpty &&
        tags.isEmpty &&
        bookTags.isEmpty &&
        themes.isEmpty &&
        extReading.isEmpty) {
      return (null, 0);
    }

    return (
      DeviceStateSnapshot(
        deviceId: externalBridgeDeviceId,
        deviceName: 'anx-calibre-manager',
        generatedAtIso: DateTime.now().toIso8601String(),
        latestHlc: clock.current,
        books: books,
        notes: notes,
        groups: groups,
        tags: tags,
        bookTags: bookTags,
        themes: themes,
        ownReadingTime: const {},
        externalReadingTime: extReading,
      ),
      importedCount,
    );
  }

  /// Projects the locally merged SQLite snapshot back to `/anx/database7.db`
  /// when its contents or projection fingerprints are stale.
  /// Returns `true` if the remote DB was updated.
  static Future<bool> pushMergedSnapshotIfNeeded({
    required SyncClientBase client,
    required SyncMetaStore metaStore,
    required RawSqliteSnapshot localAfterMerge,
    required CalibreBridgePullResult pullResult,
    bool reportConflict = false,
    Map<String, SyncNoteRecord> mergedNotes = const {},
  }) async {
    // Never overwrite a non-empty remote library with an empty local library.
    final activeLocalBooks =
        localAfterMerge.books.values.where((b) => !b.isDeleted).length;
    if (activeLocalBooks == 0) {
      return false;
    }

    final localSemanticHash = _rawSemanticHash(localAfterMerge);
    final remoteSemanticHash = pullResult.remoteRawSnapshot != null
        ? _rawSemanticHash(pullResult.remoteRawSnapshot!)
        : null;

    // After an external edit, refresh the projection fingerprints and remove
    // invalidated excerpt offsets that older editors leave in the raw table.
    if (pullResult.remoteExists &&
        localSemanticHash == remoteSemanticHash &&
        !pullResult.refreshNotes) {
      // Remote database7.db already matches our merged view -> just refresh base.
      await _persistBaseline(
        metaStore: metaStore,
        sha: pullResult.remoteSha256,
        raw: localAfterMerge,
        mergedNotes: mergedNotes,
      );
      return false;
    }

    final snapshotPath = await DBHelper.prepareUploadSnapshot();
    try {
      final counters = await metaStore.loadAllReadingTimeCounters();
      // Project the net total less the gross external counter. This can
      // be negative when the user has cleared imported seconds.
      final native = nativeTotals(counters);
      for (final writer in (await metaStore.loadReadingTimeCleared()).entries) {
        for (final cell in writer.value.entries) {
          final seen = counters[writer.key]?[cell.key] ?? 0;
          native[cell.key] =
              (native[cell.key] ?? 0) - cell.value.clamp(0, seen).toInt();
        }
      }
      await _writeProjection(snapshotPath, localAfterMerge, native);
      final bytes = await File(snapshotPath).readAsBytes();
      final uploadedSha = sha256.convert(bytes).toString();
      final rawEtag = pullResult.remoteRawEtag?.trim();

      RemoteTransferMetadata? meta;
      try {
        meta = await client.uploadFile(
          snapshotPath,
          remoteDbPath,
          replace: false,
          ifMatchEtag: (rawEtag != null && rawEtag.isNotEmpty) ? rawEtag : null,
          ifNoneMatchAny: !pullResult.remoteExists,
        );
      } on SyncPreconditionFailedException {
        if (reportConflict) rethrow;
        // anx-calibre-manager concurrently modified database7.db during our
        // sync -> skip silent push on this pass; next sync will absorb its
        // delta cleanly with zero data loss and zero popups!
        AnxLog.info(
          'CalibreDbBridge: remote database7.db changed concurrently (412); deferring mirror to next cycle',
        );
        return false;
      }

      await _persistBaseline(
        metaStore: metaStore,
        sha: uploadedSha,
        raw: localAfterMerge,
        mergedNotes: mergedNotes,
        remoteMeta: meta,
        fileSize: bytes.length,
      );
      return true;
    } finally {
      final f = File(snapshotPath);
      if (f.existsSync()) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  static Future<void> _persistBaseline({
    required SyncMetaStore metaStore,
    required String? sha,
    required RawSqliteSnapshot raw,
    required Map<String, SyncNoteRecord> mergedNotes,
    RemoteTransferMetadata? remoteMeta,
    int? fileSize,
  }) async {
    if (sha != null) {
      await metaStore.setKv(_kvBaseSha, sha);
    }
    // The local baseline alone remembers which visible revisions an external
    // editor could have observed. Never write device IDs to database7.db.
    await metaStore.setKv(
        _kvBaseJson,
        jsonEncode({
          ...raw.toJson(),
          'noteRevisions': {
            for (final n in mergedNotes.values)
              if (n.tracksText &&
                  !n.isThought &&
                  raw.notes.containsKey(n.noteKey))
                n.noteKey: _visibleRevisions(n),
          },
        }));
    if (remoteMeta != null) {
      final normEtag = SyncClientBase.normalizeEtag(remoteMeta.eTag);
      if (normEtag != null) {
        final sig =
            '$normEtag|${fileSize ?? ''}|${remoteMeta.mTime?.millisecondsSinceEpoch ?? ''}';
        await metaStore.setKv(_kvRemoteSig, sig);
      }
    }
    // A peer may have repaired the mirror before our retry. In that case
    // the baseline advances without a new upload from this device.
    await DeletionReview.mirrorPublished(metaStore);
  }

  static String _rawSemanticHash(RawSqliteSnapshot snap) {
    final canonical = {
      'books': _sorted(
          snap.books,
          (b) => {
                'fileMd5': b.fileMd5,
                'title': b.title,
                'author': b.author,
                'description': b.description,
                'coverPath': b.coverPath,
                'filePath': b.filePath,
                'rating': b.rating,
                'groupKey': b.groupKey,
                'lastReadPosition': b.lastReadPosition,
                'readingPercentage': b.readingPercentage,
                'isDeleted': b.isDeleted,
              }),
      'notes': _sorted(
          snap.notes,
          (n) => {
                'bookKey': n.bookKey,
                'cfi': n.cfi,
                'type': n.type,
                'content': n.content,
                'chapter': n.chapter,
                'color': n.color,
                'readerNote': n.readerNote ?? '',
                'referenceJson': n.referenceJson,
                'excerptSourcesJson': n.excerptSourcesJson,
              }),
      'groups': _sorted(
          snap.groups,
          (g) => {
                'name': g.name,
                'parentKey': g.parentKey,
                'isDeleted': g.isDeleted,
              }),
      'tags': _sorted(
          snap.tags,
          (t) => {
                'name': t.name,
                'colorValue': t.colorValue,
              }),
      'bookTags': snap.bookTags.keys.toList()..sort(),
      'themes': snap.themes.keys.toList()..sort(),
      'readingTotals': {
        for (final k in (snap.readingTotals.keys.toList()..sort()))
          k: snap.readingTotals[k],
      },
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  static Map<String, dynamic> _sorted<T>(
    Map<String, T> input,
    Map<String, dynamic> Function(T) mapper,
  ) {
    final keys = input.keys.toList()..sort();
    return {for (final k in keys) k: mapper(input[k] as T)};
  }

  static List<String> _visibleRevisions(SyncNoteRecord note) {
    final history = note.history;
    final visible = history.identity(history.primary);
    return [
      for (final stamp in history.heads.keys)
        if (history.identity(stamp) == visible) stamp.encode(),
    ];
  }

  static bool _acceptProgress(RawBookRow incoming, RawBookRow? before,
      SyncBookRecord? native, String? projected) {
    if (native == null) return true;
    if (projected == _progressHash(incoming)) return false;
    bool sameAsNative(RawBookRow row) =>
        row.lastReadPosition == native.lastReadPosition &&
        (row.readingPercentage - native.readingPercentage).abs() < 1e-6;
    if (sameAsNative(incoming)) return false;
    // Keep an explicit reread even if the percentage decreased. A mirror read
    // happened after the local edit, but the external reading action may not.
    final outside = DateTime.tryParse(incoming.updateTimeIso);
    final inside = DateTime.tryParse(native.progressUpdateTimeIso);
    if (before == null || !sameAsNative(before)) {
      return outside != null && (inside == null || outside.isAfter(inside));
    }
    // Some writers change only the CFI and leave update_time untouched.
    return outside == null || inside == null || !outside.isBefore(inside);
  }

  static String _progressHash(RawBookRow row) => sha256
      .convert(utf8.encode(jsonEncode(
          [row.lastReadPosition, row.readingPercentage, row.updateTimeIso])))
      .toString();

  static String? _noteDetailsHash(RawNoteRow n) {
    if (n.referenceJson == null && n.excerptSourcesJson == null) return null;
    return sha256
        .convert(
            utf8.encode(jsonEncode([n.referenceJson, n.excerptSourcesJson])))
        .toString();
  }

  // Keep the original fingerprint readable by 2.0.11 and earlier peers.
  static String _noteHash(RawNoteRow n) => sha256
      .convert(utf8.encode(jsonEncode(
          [n.type, n.content, n.chapter, n.color, n.readerNote ?? ''])))
      .toString();

  static Future<Database> _openMirror(String path, {required bool readOnly}) {
    if (AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS) {
      sqfliteFfiInit();
      return databaseFactoryFfi.openDatabase(path,
          options:
              OpenDatabaseOptions(readOnly: readOnly, singleInstance: false));
    }
    return openDatabase(path, readOnly: readOnly, singleInstance: false);
  }

  // This table exists only on the detached compatibility copy. No device ID
  // or revision history is needed to distinguish a projection from an edit.
  static Future<void> _writeProjection(
      String path, RawSqliteSnapshot raw, Map<String, int> native) async {
    final db = await _openMirror(path, readOnly: false);
    try {
      final copied = await SqliteSnapshotCodec.extractRawSnapshot(db);
      if (_rawSemanticHash(copied) != _rawSemanticHash(raw)) {
        throw StateError('Library changed while creating mirror');
      }
      await db.execute('DROP TABLE IF EXISTS anx_v2_projection');
      await db.execute(
          'CREATE TABLE anx_v2_projection(seconds TEXT, notes TEXT, deletions TEXT, note_details TEXT, progress TEXT)');
      await db.insert('anx_v2_projection', {
        'seconds': jsonEncode(native),
        'deletions': jsonEncode(
            {for (final e in raw.books.entries) e.key: e.value.isDeleted}),
        'notes': jsonEncode(
            {for (final e in raw.notes.entries) e.key: _noteHash(e.value)}),
        'note_details': jsonEncode({
          for (final e in raw.notes.entries)
            if (_noteDetailsHash(e.value) case final digest?) e.key: digest
        }),
        'progress': jsonEncode(
            {for (final e in raw.books.entries) e.key: _progressHash(e.value)}),
      });
    } finally {
      await db.close();
    }
  }

  static Future<(RawSqliteSnapshot, Map<String, Object?>?, Set<String>)>
      _extractFromFile(String path) async {
    final db = await _openMirror(path, readOnly: true);
    try {
      final raw = await SqliteSnapshotCodec.extractRawSnapshot(db);
      final columns = (await db.rawQuery('PRAGMA table_info(tb_notes)'))
          .map((column) => column['name'] as String)
          .toSet();
      final hasProjection = (await db.rawQuery(
              "SELECT 1 FROM sqlite_master WHERE type='table' AND name='anx_v2_projection'"))
          .isNotEmpty;
      final row =
          hasProjection ? (await db.query('anx_v2_projection')).single : null;
      return (raw, row, columns);
    } finally {
      await db.close();
    }
  }
}
