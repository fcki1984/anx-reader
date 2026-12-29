import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/service/sync/book_files.dart'
    show syncFileName, syncFilePath, matchesEditionDigest;
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_progress.dart';
import 'package:anx_reader/service/sync/v2/deletion_review.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/reading_time_checkpoint.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_book_change.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:uuid/uuid.dart';

class CloudSyncOptions {
  const CloudSyncOptions({
    this.syncBookBlobs = true,
    this.syncCovers = true,
    this.allowComicFiles = false,
    this.baseDirPath,
    this.progressSession,
    this.tryProgress = false,
  });

  final CloudProgressSession? progressSession;
  final bool tryProgress;
  final bool syncBookBlobs;
  final bool syncCovers;
  final bool allowComicFiles;

  /// Root documents directory holding `file/` and `cover/`. When omitted, blob
  /// sync uses the resolver supplied to [CloudSyncEngine].
  final String? baseDirPath;
}

class CloudSyncResult {
  const CloudSyncResult({
    required this.success,
    required this.localDbChanged,
    required this.remotePushed,
    required this.lastSeq,
    required this.booksMerged,
    required this.notesMerged,
    required this.readingTimeCellsUpdated,
    required this.progressNotices,
    required this.changes,
    this.progressOnly = false,
    this.booksUploaded = 0,
    this.booksDeduplicated = 0,
    this.coversDownloaded = 0,
    this.coversUploaded = 0,
    this.failedFiles = const {},
    this.errorMessage,
    this.failure,
    this.folderConflict,
  });

  final bool success;
  final bool localDbChanged;
  final bool remotePushed;
  final int lastSeq;
  final int booksMerged;
  final int notesMerged;
  final int readingTimeCellsUpdated;
  final List<ProgressJumpNotice> progressNotices;
  final List<SyncBookChange> changes;
  final bool progressOnly;
  final int booksUploaded;
  final int booksDeduplicated;
  final int coversDownloaded;
  final int coversUploaded;
  final Map<String, SyncFailure> failedFiles;
  final String? errorMessage;
  final SyncFailure? failure;
  final FolderNameTaken? folderConflict;
}

/// Incremental bi-directional Anx Cloud sync engine.
///
/// Replaces full-snapshot WebDAV syncing with sequence-cursor `pull?since=seq`
/// and delta-only `push` backed by `packages/anx_sync_core` CRDT merge rules.
class CloudSyncEngine {
  CloudSyncEngine({
    required this.metaStore,
    this.resolveBasePath,
  });

  final SyncMetaStore metaStore;
  final Future<String> Function(String relativePath)? resolveBasePath;

  static const kvLastSeq = 'cloud_last_seq';
  static const kvLibraryId = 'cloud_library_id';
  static const kvBookBlobs = 'cloud_book_blobs_v1';
  static const kvPushedOwnRt = 'cloud_pushed_own_rt_v1';
  static const kvPushedExtRt = 'cloud_pushed_ext_rt_v1';
  static const kvPushedCleared = 'cloud_pushed_cleared_v1';

  static const _uuid = Uuid();

  /// Loads the cached remote blob metadata (`bookKey -> CloudBookBlobInfo`).
  static Future<Map<String, CloudBookBlobInfo>> loadCachedBookBlobs(
    SyncMetaStore store,
  ) async {
    final raw = await store.getKv(kvBookBlobs);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final entry in decoded.entries)
          if (entry.value is Map)
            entry.key.toString(): CloudBookBlobInfo.fromJson(
              (entry.value as Map).map((k, v) => MapEntry(k.toString(), v)),
            ),
      };
    } catch (_) {
      return {};
    }
  }

  static Future<void> saveCachedBookBlobs(
    SyncMetaStore store,
    Map<String, CloudBookBlobInfo> blobs,
  ) async {
    await store.setKv(
      kvBookBlobs,
      jsonEncode({
        for (final e in blobs.entries) e.key: e.value.toJson(),
      }),
    );
  }

  /// Runs one incremental sync cycle (delta push + cursor pull + CRDT merge +
  /// atomic SQLite commit + optional cover/book blob dedup upload).
  Future<CloudSyncResult> runSync({
    required CloudSyncClient client,
    required Database localDb,
    CloudSyncOptions options = const CloudSyncOptions(),
  }) async {
    try {
      final binding = '${client.libraryId}/${client.generation}';
      final saved = await metaStore.getKv('cloud_binding');
      final previousId = await metaStore.getKv(kvLibraryId);
      if (client.libraryId.isEmpty ||
          client.generation.isEmpty ||
          (saved != null && saved != binding) ||
          (previousId != null && previousId != client.libraryId)) {
        throw StateError('Cloud library changed. Reconnect before syncing.');
      }
      // A replacement queue must never rebind an existing library file.
      final scope = CloudSyncClient.computeAccountScope(client.config);
      if (scope == null ||
          (metaStore.accountScope != null && metaStore.accountScope != scope)) {
        throw StateError('Cloud library and queue do not match.');
      }
      await localDb.transaction((txn) async {
        await txn.execute('CREATE TABLE IF NOT EXISTS anx_cloud_binding '
            '(id INTEGER PRIMARY KEY CHECK(id=1), scope TEXT NOT NULL)');
        await txn.rawInsert(
            'INSERT OR IGNORE INTO anx_cloud_binding VALUES (1, ?)', [scope]);
        if ((await txn.query('anx_cloud_binding')).single['scope'] != scope) {
          throw StateError('Cannot sync a database from another library');
        }
      });
      if (saved == null) await metaStore.setKv('cloud_binding', binding);
      // Pin local deviceId to the server-issued deviceId when available so
      // HLC nodeIds and reading-time counters match the server's device table.
      if (client.deviceId.trim().isNotEmpty) {
        final existingId = await metaStore.getKv('device_id');
        if (existingId != client.deviceId.trim()) {
          await metaStore.setKv('device_id', client.deviceId.trim());
        }
      }
      final deviceId = await metaStore.getOrCreateDeviceId();
      final deviceName = await metaStore.getOrCreateDeviceName();

      final restoreGen = await metaStore.restoreGeneration;
      // Retry at most twice if the user turns a page or edits a thought mid-sync.
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          // A peer may also have raced a follow-up push after the local
          // transaction committed. Recover its totals before every retry.
          await ReadingTimeCheckpoint.recover(
            localDb,
            metaStore,
            deviceId,
            restoreGen,
          );
          return await _runSyncOnce(
            client: client,
            localDb: localDb,
            deviceId: deviceId,
            deviceName: deviceName,
            restoreGen: restoreGen,
            options: options,
          );
        } on LibraryChangedDuringSync {
          if (attempt == 2) rethrow;
        } on ThoughtChangedDuringSync {
          if (attempt == 2) rethrow;
        }
      }
      throw const LibraryChangedDuringSync();
    } catch (error) {
      final failure = SyncFailure.classify(error);
      await metaStore.appendLog(
        level: 'error',
        summary: 'Cloud sync failed (${failure.name})',
        details: error.toString(),
      );
      return CloudSyncResult(
        success: false,
        localDbChanged: false,
        remotePushed: false,
        lastSeq: int.tryParse(await metaStore.getKv(kvLastSeq) ?? '') ?? 0,
        booksMerged: 0,
        notesMerged: 0,
        readingTimeCellsUpdated: 0,
        progressNotices: const [],
        changes: const [],
        errorMessage: error.toString(),
        failure: failure,
        folderConflict: error is DioException && error.response?.statusCode == 409
            ? FolderNameTaken.fromResponse(error.response?.data)
            : null,
      );
    }
  }

  Future<CloudSyncResult> _runSyncOnce({
    required CloudSyncClient client,
    required Database localDb,
    required String deviceId,
    required String deviceName,
    required String? restoreGen,
    required CloudSyncOptions options,
  }) async {
    final clock = await metaStore.loadClock();
    final lastSeq = int.tryParse(await metaStore.getKv(kvLastSeq) ?? '') ?? 0;
    final cachedLibId = await metaStore.getKv(kvLibraryId);
    if (client.libraryId.isNotEmpty &&
        cachedLibId != null &&
        cachedLibId.isNotEmpty &&
        cachedLibId != client.libraryId) {
      throw StateError('Cloud library changed. Reconnect before syncing.');
    }

    final session = options.progressSession;
    final root = options.baseDirPath;
    if (session != null && root != null) {
      if (options.tryProgress &&
          cachedLibId == client.libraryId &&
          await metaStore.getKv('library_restored') != '1') {
        final reply = await session.exchange(
            db: localDb,
            root: root,
            meta: metaStore,
            client: client,
            since: lastSeq,
            clock: clock);
        if (reply != null) {
          return CloudSyncResult(
            success: true,
            progressOnly: true,
            localDbChanged: reply.localDbChanged,
            remotePushed: reply.pushed,
            lastSeq: reply.seq,
            booksMerged: reply.changes.length,
            notesMerged: 0,
            readingTimeCellsUpdated: 0,
            progressNotices: reply.notices,
            changes: reply.changes,
          );
        }
      }
      await session.prepare(localDb, root);
    }

    // 1. Load previous baselines to compute minimal local push delta.
    final prevBooks = {
      for (final e in (await metaStore.loadEntityMeta('book')).entries)
        e.key: SyncBookRecord.fromJson(e.value),
    };
    final prevNotes = {
      for (final e in (await metaStore.loadEntityMeta('note')).entries)
        e.key: SyncNoteRecord.fromJson(e.value),
    };
    final prevGroups = {
      for (final e in (await metaStore.loadEntityMeta('group')).entries)
        e.key: SyncGroupRecord.fromJson(e.value),
    };
    final prevTags = {
      for (final e in (await metaStore.loadEntityMeta('tag')).entries)
        e.key: SyncTagRecord.fromJson(e.value),
    };
    final prevBookTags = {
      for (final e in (await metaStore.loadEntityMeta('book_tag')).entries)
        e.key: SyncBookTagRecord.fromJson(e.value),
    };
    final prevThemes = {
      for (final e in (await metaStore.loadEntityMeta('theme')).entries)
        e.key: SyncThemeRecord.fromJson(e.value),
    };
    final pushedOwnRt = await _loadIntMapKv(kvPushedOwnRt);
    final pushedExtRt = await _loadIntMapKv(kvPushedExtRt);
    final pushedCleared = await _loadNestedIntMapKv(kvPushedCleared);
    final knownBlobs = await loadCachedBookBlobs(metaStore);
    final restored = await metaStore.getKv('library_restored') == '1';

    // 2. Snapshot local SQLite and stamp dirty records with fresh HLCs.
    final rawBefore = await SqliteSnapshotCodec.extractRawSnapshot(
      localDb,
      computeMissingLocalMd5: true,
    );
    final localState = await SqliteSnapshotCodec.buildLocalDeviceSnapshot(
      deviceId: deviceId,
      deviceName: deviceName,
      raw: rawBefore,
      metaStore: metaStore,
      clock: clock,
    );

    // 3. Build minimal delta push payload (only records changed since last sync).
    // A replacement uses a new filename. Publish the binding and path in
    // the same transaction so a peer can never cache the old image under it.
    final replacements = <String, String>{};
    var newCoverUploads = 0;
    if (options.syncCovers &&
        (options.baseDirPath != null || resolveBasePath != null)) {
      for (final book in localState.books.values) {
        final prev = prevBooks[book.bookKey];
        if (book.isDeleted ||
            prev == null ||
            book.coverPath.isEmpty ||
            book.coverPath == prev.coverPath) {
          continue;
        }
        final path = syncFilePath(book.coverPath, 'cover');
        final file = File(await _resolveLocalFile(path, options.baseDirPath));
        if (await file.length() == 0) {
          throw FileSystemException('Empty replacement cover', path);
        }
        final digest = (await sha256.bind(file.openRead()).first).toString();
        final check = await client.checkBlobs(sha256s: [digest]);
        if (!check.presentSha256s.contains(digest)) {
          await client.uploadBlob(
              sha256Hex: digest,
              file: file,
              kind: 'cover',
              fileName: p.basename(path));
          newCoverUploads++;
        }
        replacements[book.bookKey] = digest;
      }
    }
    // A restore made against an old trash list and an intentional reimport
    // both activate an existing row. Only the latter has already seen the
    // permanent deletion and can present its matching local original.
    final reimports = <String, HlcTimestamp>{};
    for (final book in localState.books.values) {
      final previous = prevBooks[book.bookKey];
      if (book.isDeleted ||
          previous?.permanentlyDeleted != true ||
          (options.baseDirPath == null && resolveBasePath == null)) {
        continue;
      }
      final path = syncFilePath(book.filePath, 'file');
      final file = File(await _resolveLocalFile(path, options.baseDirPath));
      if (await file.exists() && await matchesEditionDigest(book.fileMd5, file)) {
        reimports[book.bookKey] = previous!.deleteHlc;
      }
    }
    final initialPush = _buildDeltaPush(
      reimportAfter: reimports,
      bookCoverSha256s: replacements,
      deviceId: deviceId,
      localState: localState,
      prevBooks: prevBooks,
      prevNotes: prevNotes,
      prevGroups: prevGroups,
      prevTags: prevTags,
      prevBookTags: prevBookTags,
      prevThemes: prevThemes,
      pushedOwnRt: pushedOwnRt,
      pushedExtRt: pushedExtRt,
      pushedCleared: pushedCleared,
    );

    var remotePushed = false;
    CloudPushResponse? initialPushRes;
    if (!initialPush.isEmpty) {
      initialPushRes = await client.push(initialPush);
      for (final entry in replacements.entries) {
        final prev = knownBlobs[entry.key];
        knownBlobs[entry.key] = CloudBookBlobInfo(
            bookKey: entry.key,
            fileSha256: prev?.fileSha256,
            coverSha256: entry.value,
            fileSizeBytes: prev?.fileSizeBytes,
            format: prev?.format);
      }
      await metaStore
          .rememberSharedBooks(initialPush.books.map((b) => b.bookKey));
      remotePushed = true;
    }

    // 4. Pull paginated deltas since `lastSeq`.
    // Fast path: if we already had a valid cursor (`lastSeq > 0`), pushed a
    // delta, and the server confirmed no other device wrote since `lastSeq`
    // (`prevSeq == lastSeq`) and no CRDT divergence occurred, advance directly
    // to `appliedSeq` without echoing our own push back over the wire.
    var cursor = lastSeq;
    var serverLibraryId = client.libraryId;
    final pulledBooks = <String, SyncBookRecord>{};
    final readingReceipts = <String, SyncBookRecord>{};
    var onlyTimeReceipts = true;
    for (final remote
        in initialPushRes?.mergedBooks ?? const <SyncBookRecord>[]) {
      final key = remote.bookKey;
      final base = initialPush.baseProgress[key];
      final pending = localState.books[key];
      // The server can supply a missing last-read time on a page turn.
      // Its receipt already carries the complete accepted record. Reuse it
      // only if every other field (including all three clocks) is identical.
      if (base != null &&
          pending != null &&
          _sameExceptReadingTimes(pending, remote)) {
        readingReceipts[key] = remote;
        pulledBooks[key] = remote;
        continue;
      }
      onlyTimeReceipts = false;
      if (pending != null && _correctedReadingTimes(pending, remote)) {
        // The server can clamp an offline device's fast clock. Keep this
        // receipt even when the pull cursor already covers that book.
        readingReceipts[key] = remote;
        pulledBooks[key] = remote;
      }
      if (base != null &&
          pending != null &&
          remote.progressHlc != pending.progressHlc &&
          remote.progressHlc > base) {
        // The server rejected a progress edit made against an old version.
        // Keep the local position for the undo notice, discarding only its
        // unconfirmed timestamp so the normal merge can adopt the receipt.
        localState.books[key] = pending.copyWith(progressHlc: base);
        pulledBooks[key] = remote;
      }
    }
    final pulledNotes = <String, SyncNoteRecord>{};
    // A discarded local deletion must never outrank the retained remote
    // folder. Keep the receipt even when the folder predates our pull cursor.
    final retainedGroups = {
      for (final g in initialPushRes?.retainedGroups ?? const <SyncGroupRecord>[])
        g.groupKey: g,
    };
    final pulledGroups = Map<String, SyncGroupRecord>.of(retainedGroups);
    final pulledTags = <String, SyncTagRecord>{};
    final pulledBookTags = <String, SyncBookTagRecord>{};
    final pulledThemes = <String, SyncThemeRecord>{};
    final pulledCounters = <ReadingTimeCounterRecord>[];
    final pulledCleared = <ReadingTimeClearedRecord>[];

    final sameLibrary = initialPushRes != null &&
        (cachedLibId == null ||
            cachedLibId.isEmpty ||
            initialPushRes.libraryId.isEmpty ||
            cachedLibId == initialPushRes.libraryId);
    final skipRedundantPull = initialPushRes != null &&
        lastSeq > 0 &&
        sameLibrary &&
        initialPushRes.prevSeq == lastSeq &&
        initialPush.groups.isEmpty &&
        onlyTimeReceipts &&
        initialPushRes.mergedNotes.isEmpty;

    if (skipRedundantPull) {
      cursor = initialPushRes.appliedSeq;
      if (initialPushRes.libraryId.isNotEmpty) {
        serverLibraryId = initialPushRes.libraryId;
      }
    } else {
      while (true) {
        final page = await client.pull(since: cursor, limit: 500);
        if (page.libraryId != client.libraryId || page.latestSeq < cursor) {
          throw StateError('Cloud library changed. Reconnect before syncing.');
        }
        serverLibraryId = page.libraryId;

        for (final b in page.books) {
          pulledBooks[b.bookKey] = b;
        }
        for (final e in page.bookBlobs.entries) {
          final prev = knownBlobs[e.key];
          knownBlobs[e.key] = CloudBookBlobInfo(
            bookKey: e.key,
            fileSha256: e.value.hasFile ? e.value.fileSha256 : prev?.fileSha256,
            coverSha256: e.value.coverSha256,
            fileSizeBytes: e.value.fileSizeBytes ?? prev?.fileSizeBytes,
            format: e.value.format ?? prev?.format,
          );
        }
        for (final n in page.notes) {
          pulledNotes[n.noteKey] = n;
        }
        for (final g in page.groups) {
          pulledGroups[g.groupKey] = g;
        }
        for (final t in page.tags) {
          pulledTags[t.tagKey] = t;
        }
        for (final bt in page.bookTags) {
          pulledBookTags[bt.key] = bt;
        }
        for (final th in page.themes) {
          pulledThemes[th.themeKey] = th;
        }
        pulledCounters.addAll(page.readingTimeCounters);
        pulledCleared.addAll(page.readingTimeCleared);

        cursor = page.nextSeq;
        if (!page.hasMore) break;
      }
    }

    await metaStore.rememberSharedBooks(pulledBooks.keys);
    // 5. Merge pulled deltas into localState via anx_sync_core CRDT rules.
    final storedCounters = await metaStore.loadAllReadingTimeCounters();
    final appliedTotals = await metaStore.loadAppliedReadingTotals();
    final storedCleared = await metaStore.loadReadingTimeCleared();

    final mergedOutcome = _mergePulledDeltas(
      localDeviceId: deviceId,
      clock: clock,
      localState: localState,
      storedCounters: storedCounters,
      storedCleared: storedCleared,
      currentAppliedTotals: appliedTotals,
      restoredReadingTotals: restored ? rawBefore.readingTotals : const {},
      pulledBooks: pulledBooks,
      readingReceipts: readingReceipts,
      pulledNotes: pulledNotes,
      pulledGroups: pulledGroups,
      retainedGroups: retainedGroups.keys.toSet(),
      pulledTags: pulledTags,
      pulledBookTags: pulledBookTags,
      pulledThemes: pulledThemes,
      pulledCounters: pulledCounters,
      pulledCleared: pulledCleared,
    );

    // Protect against unexpected mass deletions from non-explicit tombstones.
    final reviewed = await DeletionReview.check(
      metaStore,
      rawBefore,
      localState,
      mergedOutcome,
      clock,
    );

    // A reviewed book is neither a page turn nor a local edit. Publish it
    // before applying a deletion locally so a failed precondition leaves
    // the local copy intact and the next pull can generate a fresh review.
    if (reviewed != null && reviewed.isNotEmpty) {
      try {
        await client.push(CloudPushRequest(
          idempotencyKey: 'review_${deviceId}_${_uuid.v4()}',
          baseDelete: reviewed,
          books: [for (final key in reviewed.keys) mergedOutcome.books[key]!],
        ));
      } on CloudDeletionChanged {
        throw const LibraryChangedDuringSync();
      }
      remotePushed = true;
    }

    // 6. Apply merged state atomically to local app_database.db if needed.
    final handledDeletes = {
      ...await metaStore.handledTimeDeletes(),
      if (!restored) ...rawBefore.pendingTimeDeletes.keys,
    };
    var liveMoves = <String>{};
    if (mergedOutcome.localDbChanged) {
      liveMoves = await SqliteSnapshotCodec.applyMergedOutcomeToLocalDb(
        localDb,
        mergedOutcome,
        before: rawBefore,
        clock: clock,
        checkpoint: (txn) => ReadingTimeCheckpoint.record(
          txn,
          mergedOutcome,
          deviceId,
          restoreGen,
          handledDeletes,
        ),
      );
    }

    // 7. Persist updated sync metadata & reading time state.
    final finalBooks = Map<String, SyncBookRecord>.from(mergedOutcome.books);
    List<SyncBookChange> changes = const [];
    if (mergedOutcome.localDbChanged) {
      final rawAfter = await SqliteSnapshotCodec.extractRawSnapshot(localDb);
      final noticeSources = {
        for (final n in mergedOutcome.progressNotices)
          n.bookKey: n.sourceDeviceName,
      };
      changes = SyncBookChange.compare(
        rawBefore,
        rawAfter,
        localMoves: liveMoves,
        progressSource: (key) => noticeSources[key],
      );
      // Reflect any live reading progress that happened during the network call.
      for (final movedKey in liveMoves) {
        final afterRow = rawAfter.books[movedKey];
        final cur = finalBooks[movedKey];
        if (afterRow != null && cur != null) {
          finalBooks[movedKey] = cur.copyWith(
            lastReadPosition: afterRow.lastReadPosition,
            readingPercentage: afterRow.readingPercentage,
            lastReadAtIso: afterRow.lastReadAtIso,
            progressUpdateTimeIso: afterRow.updateTimeIso,
            progressHlc: clock.tick(),
          );
        }
      }
    }

    // Publish before advancing the local baselines. If the socket drops
    // after a page turn during the pull, the local edit must remain dirty
    // and be rediscovered by a cold snapshot.
    final postPush = _buildPostMergeDeltaPush(
      deviceId: deviceId,
      mergedBooks: finalBooks,
      progressBases: {
        for (final key in liveMoves)
          if ((pulledBooks[key] ?? localState.books[key]) case final book?)
            key: book.progressHlc,
      },
      mergedNotes: mergedOutcome.notes,
      pulledNotes: pulledNotes,
      liveMoves: liveMoves,
      restored: restored,
      extReading:
          mergedOutcome.readingTimeByDevice[externalBridgeDeviceId] ?? const {},
      prevExtReading: pushedExtRt,
    );
    if (!postPush.isEmpty) {
      final res = await client.push(postPush);
      for (final remote in res.mergedBooks) {
        final base = postPush.baseProgress[remote.bookKey];
        if (base != null &&
            _correctedReadingTimes(finalBooks[remote.bookKey]!, remote)) {
          // A live page turned while applying the pull. Re-read the current
          // row before using normalized times from this follow-up request.
          throw const LibraryChangedDuringSync();
        }
        if (base != null &&
            remote.progressHlc > base &&
            !remote.progressEquals(finalBooks[remote.bookKey]!)) {
          // A peer changed this very page after our pull. Re-merge from
          // the last confirmed cursor so both positions remain reviewable.
          throw const LibraryChangedDuringSync();
        }
      }
      await metaStore.rememberSharedBooks(postPush.books.map((b) => b.bookKey));
      remotePushed = true;
      if (res.prevSeq == cursor &&
          res.appliedSeq > cursor &&
          res.mergedBooks.isEmpty &&
          res.mergedNotes.isEmpty) {
        cursor = res.appliedSeq;
      }
    }

    await metaStore.replaceAllEntityMeta(
      books: finalBooks,
      notes: mergedOutcome.notes,
      groups: mergedOutcome.groups,
      tags: mergedOutcome.tags,
      bookTags: mergedOutcome.bookTags,
      themes: mergedOutcome.themes,
    );
    await metaStore.saveReadingTimeState(
      cleared: mergedOutcome.readingTimeCleared,
      handled: handledDeletes,
      countersByDevice: mergedOutcome.readingTimeByDevice,
      appliedTotals: mergedOutcome.mergedReadingTotals,
    );
    if (mergedOutcome.localDbChanged) {
      await ReadingTimeCheckpoint.finish(localDb);
    }
    if (restored) {
      await metaStore.setKv('library_restored', null);
    }
    await metaStore.saveClock(clock);
    if (serverLibraryId.isNotEmpty) {
      await metaStore.setKv(kvLibraryId, serverLibraryId);
    }
    await saveCachedBookBlobs(metaStore, knownBlobs);

    // Record pushed reading-time watermarks so subsequent syncs stay tiny.
    final nextOwnRt = Map<String, int>.from(
      mergedOutcome.readingTimeByDevice[deviceId] ?? const {},
    );
    final nextExtRt = Map<String, int>.from(
      mergedOutcome.readingTimeByDevice[externalBridgeDeviceId] ?? const {},
    );
    await _saveIntMapKv(kvPushedOwnRt, nextOwnRt);
    await _saveIntMapKv(kvPushedExtRt, nextExtRt);
    await _saveNestedIntMapKv(
        kvPushedCleared, mergedOutcome.readingTimeCleared);

    for (final notice in mergedOutcome.progressNotices) {
      if (!liveMoves.contains(notice.bookKey)) {
        await metaStore.saveProgressNotice(notice);
      }
    }

    // A restart before all receipts are durable must replay the pull,
    // including the file and cover bindings for newly discovered books.
    await metaStore.setKv(kvLastSeq, cursor.toString());
    if (reviewed != null) await DeletionReview.clear(metaStore);

    // 8. Sync covers & dedup-upload missing local book blobs (remote books stay
    // on-demand until opened or explicitly downloaded).
    var booksUploaded = 0;
    var booksDeduplicated = 0;
    var coversDownloaded = 0;
    var coversUploaded = 0;
    final failedFiles = <String, SyncFailure>{};

    if ((options.syncCovers || options.syncBookBlobs) &&
        (options.baseDirPath != null || resolveBasePath != null)) {
      final blobStats = await _syncBlobs(
        client: client,
        cursor: cursor,
        books: finalBooks,
        knownBlobs: knownBlobs,
        options: options,
      );
      booksUploaded = blobStats.booksUploaded;
      booksDeduplicated = blobStats.booksDeduplicated;
      coversDownloaded = blobStats.coversDownloaded;
      coversUploaded = blobStats.coversUploaded + newCoverUploads;
      failedFiles.addAll(blobStats.failedFiles);
      if (blobStats.blobsChanged) {
        await saveCachedBookBlobs(metaStore, knownBlobs);
        if (blobStats.cursor > cursor) {
          cursor = blobStats.cursor;
          await metaStore.setKv(kvLastSeq, cursor.toString());
        }
      }
    }

    await metaStore.appendLog(
      level: 'info',
      summary: 'Cloud sync completed (seq=$cursor)',
      details: 'books=${mergedOutcome.booksUpdatedCount}, '
          'notes=${mergedOutcome.notesUpdatedCount}, '
          'rt=${mergedOutcome.readingTimeCellsUpdated}, '
          'uploaded=$booksUploaded, dedup=$booksDeduplicated, '
          'coversDown=$coversDownloaded, coversUp=$coversUploaded',
    );

    return CloudSyncResult(
      success: failedFiles.isEmpty,
      localDbChanged: mergedOutcome.localDbChanged,
      remotePushed: remotePushed,
      lastSeq: cursor,
      booksMerged: mergedOutcome.booksUpdatedCount,
      notesMerged: mergedOutcome.notesUpdatedCount,
      readingTimeCellsUpdated: mergedOutcome.readingTimeCellsUpdated,
      progressNotices: mergedOutcome.progressNotices,
      changes: changes,
      booksUploaded: booksUploaded,
      booksDeduplicated: booksDeduplicated,
      coversDownloaded: coversDownloaded,
      coversUploaded: coversUploaded,
      failedFiles: failedFiles,
    );
  }

  CloudPushRequest _buildDeltaPush({
    required Map<String, HlcTimestamp> reimportAfter,
    required Map<String, String> bookCoverSha256s,
    required String deviceId,
    required DeviceStateSnapshot localState,
    required Map<String, SyncBookRecord> prevBooks,
    required Map<String, SyncNoteRecord> prevNotes,
    required Map<String, SyncGroupRecord> prevGroups,
    required Map<String, SyncTagRecord> prevTags,
    required Map<String, SyncBookTagRecord> prevBookTags,
    required Map<String, SyncThemeRecord> prevThemes,
    required Map<String, int> pushedOwnRt,
    required Map<String, int> pushedExtRt,
    required Map<String, Map<String, int>> pushedCleared,
  }) {
    final books = <SyncBookRecord>[];
    for (final e in localState.books.entries) {
      final prev = prevBooks[e.key];
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.metaHlc != prev.metaHlc ||
          e.value.progressHlc != prev.progressHlc ||
          e.value.deleteHlc != prev.deleteHlc) {
        books.add(e.value);
      }
    }

    final notes = <SyncNoteRecord>[];
    for (final e in localState.notes.entries) {
      final prev = prevNotes[e.key];
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.maxHlc != prev.maxHlc) {
        notes.add(e.value);
      }
    }

    final groups = <SyncGroupRecord>[];
    for (final e in localState.groups.entries) {
      if (e.key == 'group:root' &&
          e.value.manualOrder == null &&
          prevGroups[e.key] == null &&
          localState.books.isEmpty) {
        // Fresh empty install: don't push the boilerplate local Root row.
        continue;
      }
      final prev = prevGroups[e.key];
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.hlc != prev.hlc) {
        groups.add(e.value);
      }
    }

    final tags = <SyncTagRecord>[];
    for (final e in localState.tags.entries) {
      final prev = prevTags[e.key];
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.hlc != prev.hlc) {
        tags.add(e.value);
      }
    }

    final bookTags = <SyncBookTagRecord>[];
    for (final e in localState.bookTags.entries) {
      final prev = prevBookTags[e.key];
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.hlc != prev.hlc) {
        bookTags.add(e.value);
      }
    }

    final themes = <SyncThemeRecord>[];
    for (final e in localState.themes.entries) {
      final prev = prevThemes[e.key];
      // Both databases already contain these two themes at creation.
      final theme = e.value;
      if (prev == null &&
          !theme.isDeleted &&
          theme.backgroundImagePath.isEmpty &&
          const {('fffbfbf3', 'ff343434'), ('ff040404', 'fffeffeb')}
              .contains((theme.backgroundColor, theme.textColor))) continue;
      if (prev == null ||
          !e.value.contentEquals(prev) ||
          e.value.hlc != prev.hlc) {
        themes.add(e.value);
      }
    }

    final rtCounters = <ReadingTimeCounterRecord>[];
    for (final e in localState.ownReadingTime.entries) {
      if (e.value <= 0) continue;
      if (e.value > (pushedOwnRt[e.key] ?? 0)) {
        final parsed = SyncKeyBuilder.parseReadingTimeKey(e.key);
        if (parsed != null) {
          rtCounters.add(ReadingTimeCounterRecord(
            deviceId: deviceId,
            bookKey: parsed.$1,
            date: parsed.$2,
            seconds: e.value,
          ));
        }
      }
    }
    for (final e in localState.externalReadingTime.entries) {
      if (e.value <= 0) continue;
      if (e.value > (pushedExtRt[e.key] ?? 0)) {
        final parsed = SyncKeyBuilder.parseReadingTimeKey(e.key);
        if (parsed != null) {
          rtCounters.add(ReadingTimeCounterRecord(
            deviceId: externalBridgeDeviceId,
            bookKey: parsed.$1,
            date: parsed.$2,
            seconds: e.value,
          ));
        }
      }
    }

    final rtCleared = <ReadingTimeClearedRecord>[];
    for (final writer in localState.readingTimeCleared.entries) {
      for (final cell in writer.value.entries) {
        if (cell.value <= 0) continue;
        final prevVal = pushedCleared[writer.key]?[cell.key] ?? 0;
        if (cell.value > prevVal) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(cell.key);
          if (parsed != null) {
            rtCleared.add(ReadingTimeClearedRecord(
              writerDeviceId: writer.key,
              bookKey: parsed.$1,
              date: parsed.$2,
              clearedSeconds: cell.value,
            ));
          }
        }
      }
    }

    return CloudPushRequest(
      idempotencyKey: 'push_${deviceId}_${_uuid.v4()}',
      reimportAfter: reimportAfter,
      books: books,
      bookCoverSha256s: bookCoverSha256s,
      baseProgress: {
        for (final book in books)
          if (prevBooks[book.bookKey] case final prev?)
            if (prev.progressHlc != book.progressHlc)
              book.bookKey: prev.progressHlc,
      },
      notes: notes,
      groups: groups,
      targetCreated: {
        for (final book in books)
          if (book.groupKey != 'group:root' &&
              prevBooks[book.bookKey]?.metaHlc != book.metaHlc)
            if (localState.groups[book.groupKey]?.createTimeIso case final created?)
              book.bookKey: created,
      },
      // A replacement may occur between snapshots, without a separate
      // published deletion. Don't let it absorb another device's new members.
      replacedMembers: {
        for (final group in groups)
          if (!group.isDeleted &&
              group.differentCreation(prevGroups[group.groupKey]?.createTimeIso))
            group.groupKey: [
              for (final b in prevBooks.values)
                if (b.groupKey == group.groupKey) b.bookKey,
            ],
      },
      groupBases: {
        for (final group in groups)
          if (group.groupKey != 'group:root')
            group.groupKey: prevGroups[group.groupKey]?.isDeleted == false
                ? prevGroups[group.groupKey]
                : null,
      },
      newGroups: {
        for (final group in groups)
          if (!group.isDeleted && group.groupKey != 'group:root' &&
              prevGroups[group.groupKey]?.isDeleted != false)
            group.groupKey,
      },
      tags: tags,
      bookTags: bookTags,
      themes: themes,
      readingTimeCounters: rtCounters,
      readingTimeCleared: rtCleared,
    );
  }

  CloudPushRequest _buildPostMergeDeltaPush({
    required String deviceId,
    required Map<String, SyncBookRecord> mergedBooks,
    required Map<String, HlcTimestamp> progressBases,
    required Map<String, SyncNoteRecord> mergedNotes,
    required Map<String, SyncNoteRecord> pulledNotes,
    required Set<String> liveMoves,
    required bool restored,
    required Map<String, int> extReading,
    required Map<String, int> prevExtReading,
  }) {
    final books = <SyncBookRecord>[
      for (final key in liveMoves)
        if (mergedBooks[key] case final b?) b,
    ];
    final notes = <SyncNoteRecord>[];
    for (final e in pulledNotes.entries) {
      final merged = mergedNotes[e.key];
      if (merged != null && !merged.contentEquals(e.value)) {
        notes.add(merged);
      }
    }
    final rtCounters = <ReadingTimeCounterRecord>[];
    if (restored) {
      for (final e in extReading.entries) {
        if (e.value > (prevExtReading[e.key] ?? 0)) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(e.key);
          if (parsed != null) {
            rtCounters.add(ReadingTimeCounterRecord(
              deviceId: externalBridgeDeviceId,
              bookKey: parsed.$1,
              date: parsed.$2,
              seconds: e.value,
            ));
          }
        }
      }
    }
    return CloudPushRequest(
      idempotencyKey: 'post_${deviceId}_${_uuid.v4()}',
      books: books,
      baseProgress: progressBases,
      notes: notes,
      readingTimeCounters: rtCounters,
    );
  }

  // Filenames belong to a device. Different editions can arrive with the same
  // name (including Windows separators and case aliases). Never let a pull
  // point a new book at an existing original or another edition's cover.
  static void _assignLocalPaths(Map<String, SyncBookRecord> books,
      Map<String, SyncBookRecord> local, Iterable<String> incoming) {
    final owners = <String, String>{};
    String keyFor(String path) => path.replaceAll('\\', '/').toLowerCase();
    for (final entry in local.entries) {
      for (final path in [entry.value.filePath, entry.value.coverPath]) {
        if (path.isNotEmpty) owners.putIfAbsent(keyFor(path), () => entry.key);
      }
    }
    for (final key in incoming) {
      final book = books[key]!;
      final previous = local[key];
      String assign(String folder, String requested) {
        if (requested.isEmpty) return requested;
        final normalized = syncFilePath(requested, folder);
        final ext = p.posix.extension(normalized);
        if (folder == 'file' &&
            previous != null &&
            previous.filePath.isNotEmpty &&
            p.posix.extension(keyFor(previous.filePath)) == ext.toLowerCase() &&
            key.startsWith('md5:')) {
          requested = previous.filePath;
        }
        var result = requested;
        if (owners[keyFor(result)] != null && owners[keyFor(result)] != key) {
          if (folder == 'file' && !key.startsWith('md5:'))
            throw const FormatException('Ambiguous unverified book path');
          final id = sha256.convert(utf8.encode('$key/$normalized'));
          var suffix = 0;
          do {
            result = '$folder/$id-${suffix++}$ext';
          } while (
              owners[keyFor(result)] != null && owners[keyFor(result)] != key);
        }
        owners[keyFor(result)] = key;
        return result;
      }

      books[key] = book.copyWith(
          filePath: assign('file', book.filePath),
          coverPath: assign('cover', book.coverPath));
    }
  }

  static bool _sameExceptReadingTimes(
      SyncBookRecord sent, SyncBookRecord receipt) {
    Map<String, dynamic> fields(SyncBookRecord book) => book.toJson()
      ..remove('lastReadAtIso')
      ..remove('progressUpdateTimeIso');
    return mapEquals(fields(sent), fields(receipt));
  }

  static bool _correctedReadingTimes(
      SyncBookRecord sent, SyncBookRecord receipt) {
    final local = SyncBookRecord.absoluteTime(sent.lastReadAtIso);
    final server = SyncBookRecord.absoluteTime(receipt.lastReadAtIso);
    return (local != null && server != null && local.isAfter(server)) ||
        (sent.progressHlc == receipt.progressHlc &&
            sent.progressUpdateTimeIso != receipt.progressUpdateTimeIso);
  }

  SyncV2MergeOutcome _mergePulledDeltas({
    required String localDeviceId,
    required HlcClock clock,
    required DeviceStateSnapshot localState,
    required Map<String, Map<String, int>> storedCounters,
    required Map<String, Map<String, int>> storedCleared,
    required Map<String, int> currentAppliedTotals,
    required Map<String, int> restoredReadingTotals,
    required Map<String, SyncBookRecord> pulledBooks,
    required Map<String, SyncBookRecord> readingReceipts,
    required Map<String, SyncNoteRecord> pulledNotes,
    required Map<String, SyncGroupRecord> pulledGroups,
    required Set<String> retainedGroups,
    required Map<String, SyncTagRecord> pulledTags,
    required Map<String, SyncBookTagRecord> pulledBookTags,
    required Map<String, SyncThemeRecord> pulledThemes,
    required List<ReadingTimeCounterRecord> pulledCounters,
    required List<ReadingTimeClearedRecord> pulledCleared,
  }) {
    final books = Map<String, SyncBookRecord>.from(localState.books);
    final notes = Map<String, SyncNoteRecord>.from(localState.notes);
    final groups = Map<String, SyncGroupRecord>.from(localState.groups);
    final tags = Map<String, SyncTagRecord>.from(localState.tags);
    final bookTags = Map<String, SyncBookTagRecord>.from(localState.bookTags);
    final themes = Map<String, SyncThemeRecord>.from(localState.themes);

    final progressWinnerDevice = <String, String>{};
    var booksUpdated = 0;
    final touchedNotes = <String>{};

    // 1. Groups
    for (final e in pulledGroups.entries) {
      clock.observe(e.value.hlc);
      final cur = groups[e.key];
      // A discarded, unpublished tombstone can outlive the push that
      // discarded it. Its device clock does not belong to a later folder.
      groups[e.key] = cur == null ||
              retainedGroups.contains(e.key) ||
              cur.differentCreation(e.value.createTimeIso)
          ? e.value
          : SyncRecordMerger.mergeGroup(cur, e.value);
    }

    // 2. Books
    for (final e in pulledBooks.entries) {
      final inc = e.value;
      clock.observe(inc.maxHlc);
      final cur = books[e.key];
      if (cur == null) {
        books[e.key] = inc;
        booksUpdated++;
        continue;
      }
      // A receipt replaces only the times from this submitted snapshot.
      // Later remote changes still merge normally, and the SQLite transaction
      // checks for any simultaneous local visit before writing the result.
      final receipt = readingReceipts[e.key];
      final acknowledged = receipt == null
          ? cur
          : cur.copyWith(
              lastReadAtIso: receipt.lastReadAtIso,
              progressUpdateTimeIso: receipt.progressHlc == cur.progressHlc
                  ? receipt.progressUpdateTimeIso
                  : null,
            );
      final merged = SyncRecordMerger.mergeBook(acknowledged, inc);
      if (!merged.contentEquals(cur) ||
          merged.progressUpdateTimeIso != cur.progressUpdateTimeIso) {
        booksUpdated++;
      }
      if (inc.progressHlc > cur.progressHlc &&
          inc.progressHlc.nodeId != localDeviceId) {
        progressWinnerDevice[e.key] = inc.progressHlc.nodeId.isEmpty
            ? 'Anx Cloud'
            : inc.progressHlc.nodeId;
      }
      books[e.key] = merged;
    }

    _assignLocalPaths(books, localState.books, pulledBooks.keys);
    // 3. Notes
    for (final e in pulledNotes.entries) {
      final inc = e.value;
      clock.observe(inc.maxHlc);
      touchedNotes.add(e.key);
      final cur = notes[e.key];
      if (cur == null) {
        notes[e.key] = inc;
      } else {
        notes[e.key] = SyncRecordMerger.mergeNote(cur, inc);
      }
    }

    var notesUpdated = 0;
    for (final key in touchedNotes) {
      var current = notes[key]!;
      final history = current.versions;
      if (history != null && history.sources.isNotEmpty && history.pending) {
        final combined = history.combineAppends(clock);
        if (!identical(combined, history)) {
          current = notes[key] = current.withHistory(combined);
        }
      }
      if (localState.notes[key]?.contentEquals(current) != true) {
        notesUpdated++;
      }
    }

    // 4. Tags, BookTags, Themes
    for (final e in pulledTags.entries) {
      clock.observe(e.value.hlc);
      final cur = tags[e.key];
      tags[e.key] =
          cur == null ? e.value : SyncRecordMerger.mergeTag(cur, e.value);
    }
    for (final e in pulledBookTags.entries) {
      clock.observe(e.value.hlc);
      final cur = bookTags[e.key];
      bookTags[e.key] =
          cur == null ? e.value : SyncRecordMerger.mergeBookTag(cur, e.value);
    }
    for (final e in pulledThemes.entries) {
      clock.observe(e.value.hlc);
      final cur = themes[e.key];
      themes[e.key] =
          cur == null ? e.value : SyncRecordMerger.mergeTheme(cur, e.value);
    }

    // 5. Reading Time CRDT G-Counters + Cleared Watermarks
    final countersByDevice = <String, Map<String, int>>{
      for (final e in storedCounters.entries)
        e.key: Map<String, int>.from(e.value),
    };
    countersByDevice[localDeviceId] =
        Map<String, int>.from(localState.ownReadingTime);
    final extCounter = countersByDevice.putIfAbsent(
      externalBridgeDeviceId,
      () => <String, int>{},
    );
    for (final e in localState.externalReadingTime.entries) {
      extCounter[e.key] = max(extCounter[e.key] ?? 0, e.value);
    }
    for (final rec in pulledCounters) {
      final map = countersByDevice.putIfAbsent(rec.deviceId, () => {});
      map[rec.cellKey] = max(map[rec.cellKey] ?? 0, rec.seconds);
    }

    final cleared = <String, Map<String, int>>{};
    void mergeClearedMap(Map<String, Map<String, int>> src) {
      for (final writer in src.entries) {
        final marks = cleared.putIfAbsent(writer.key, () => {});
        for (final cell in writer.value.entries) {
          if (cell.value <= 0) continue;
          marks[cell.key] = max(marks[cell.key] ?? 0, cell.value);
        }
      }
    }

    mergeClearedMap(storedCleared);
    mergeClearedMap(localState.readingTimeCleared);
    for (final rec in pulledCleared) {
      if (rec.clearedSeconds <= 0) continue;
      final marks = cleared.putIfAbsent(rec.writerDeviceId, () => {});
      marks[rec.cellKey] = max(marks[rec.cellKey] ?? 0, rec.clearedSeconds);
    }

    final mergedTotals = SyncRecordMerger.computeReadingTotals(
      countersByDevice: countersByDevice,
      clearedByWriter: cleared,
    );

    // Handle restored library totals without double-counting.
    for (final entry in restoredReadingTotals.entries) {
      final missing = entry.value - (mergedTotals[entry.key] ?? 0);
      if (missing <= 0) continue;
      extCounter[entry.key] = (extCounter[entry.key] ?? 0) + missing;
      mergedTotals[entry.key] = entry.value;
    }

    var readingTimeCellsUpdated = 0;
    for (final e in mergedTotals.entries) {
      if ((currentAppliedTotals[e.key] ?? 0) != e.value) {
        readingTimeCellsUpdated++;
      }
    }
    // Also detect cells cleared down to 0 that previously had a non-zero total.
    for (final e in currentAppliedTotals.entries) {
      if (e.value > 0 && (mergedTotals[e.key] ?? 0) == 0) {
        mergedTotals[e.key] = 0;
        readingTimeCellsUpdated++;
      }
    }

    // 6. Progress jump notices when another device superseded distinct local pos.
    final notices = <ProgressJumpNotice>[];
    for (final e in progressWinnerDevice.entries) {
      final before = localState.books[e.key];
      final after = books[e.key];
      if (before == null || after == null || after.isDeleted) continue;
      if (before.lastReadPosition.isEmpty || after.lastReadPosition.isEmpty) {
        continue;
      }
      if (before.lastReadPosition == after.lastReadPosition) continue;
      notices.add(ProgressJumpNotice(
        bookKey: e.key,
        bookTitle: after.title,
        previousPosition: before.lastReadPosition,
        previousPercentage: before.readingPercentage,
        syncedPosition: after.lastReadPosition,
        syncedPercentage: after.readingPercentage,
        sourceDeviceName: e.value,
        recordedAtIso: DateTime.now().toIso8601String(),
      ));
    }

    final localDbChanged = booksUpdated > 0 ||
        notesUpdated > 0 ||
        readingTimeCellsUpdated > 0 ||
        !_mapContentEquals(
            localState.groups, groups, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.tags, tags, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.bookTags, bookTags, (a, b) => a.contentEquals(b)) ||
        !_mapContentEquals(
            localState.themes, themes, (a, b) => a.contentEquals(b));

    return SyncV2MergeOutcome(
      books: books,
      notes: notes,
      groups: groups,
      tags: tags,
      bookTags: bookTags,
      themes: themes,
      readingTimeByDevice: countersByDevice,
      readingTimeCleared: cleared,
      mergedReadingTotals: mergedTotals,
      progressNotices: notices,
      localDbChanged: localDbChanged,
      booksUpdatedCount: booksUpdated,
      notesUpdatedCount: notesUpdated,
      readingTimeCellsUpdated: readingTimeCellsUpdated,
    );
  }

  Future<String> _resolveLocalFile(String relativePath, String? baseDir) async {
    final norm = relativePath.replaceAll('\\', '/');
    if (resolveBasePath != null) return resolveBasePath!(norm);
    return p.join(baseDir!, norm);
  }

  Future<
      ({
        int booksUploaded,
        int booksDeduplicated,
        int coversDownloaded,
        int coversUploaded,
        bool blobsChanged,
        int cursor,
        Map<String, SyncFailure> failedFiles,
      })> _syncBlobs({
    required CloudSyncClient client,
    required int cursor,
    required Map<String, SyncBookRecord> books,
    required Map<String, CloudBookBlobInfo> knownBlobs,
    required CloudSyncOptions options,
  }) async {
    // A blob receipt can only acknowledge its own contiguous change.
    // Once a peer writes between two uploads, keep the gap for the next pull.
    void acknowledge(Map<String, dynamic> receipt) {
      if (receipt['prevSeq'] == cursor && receipt['appliedSeq'] == cursor + 1) {
        cursor++;
      }
    }

    var booksUploaded = 0;
    var booksDeduplicated = 0;
    var coversDownloaded = 0;
    var coversUploaded = 0;
    var blobsChanged = false;
    final failedFiles = <String, SyncFailure>{};

    // Collect local candidates missing a server-side SHA-256 binding.
    final pendingBookUploads =
        <(SyncBookRecord book, File file, String sha256, int size)>[];
    final pendingCoverUploads =
        <(SyncBookRecord book, File file, String sha256)>[];

    for (final book in books.values) {
      if (book.isDeleted) continue;
      final blob = knownBlobs[book.bookKey];

      // 1. Cover sync (auto-download missing local covers, upload local covers).
      if (options.syncCovers && book.coverPath.isNotEmpty) {
        final coverPath = await _resolveLocalFile(
            syncFilePath(book.coverPath, 'cover'), options.baseDirPath);
        final coverFile = File(coverPath);
        if (!await coverFile.exists()) {
          if (blob != null && blob.hasCover) {
            try {
              await client.downloadCover(
                bookKey: book.bookKey,
                destPath: coverPath,
                coverSha256: blob.coverSha256,
              );
              coversDownloaded++;
            } catch (e) {
              failedFiles[syncFileName(book.coverPath)] =
                  SyncFailure.classify(e);
              AnxLog.warning('Cover download failed (${book.bookKey}): $e');
            }
          }
        } else if (blob == null || !blob.hasCover) {
          try {
            if (await coverFile.length() > 0) {
              final digest =
                  (await sha256.bind(coverFile.openRead()).first).toString();
              pendingCoverUploads.add((book, coverFile, digest));
            }
          } catch (e) {
            failedFiles[syncFileName(book.coverPath)] = SyncFailure.classify(e);
          }
        }
      }

      // 2. Book file upload (dedup-checked; remote-only stays on-demand!).
      if (options.syncBookBlobs && book.filePath.isNotEmpty) {
        if (!options.allowComicFiles &&
            CloudSyncClient.isComicTransfer(book.filePath)) {
          continue;
        }
        if (blob != null && blob.hasFile) continue;
        final filePath = await _resolveLocalFile(
            syncFilePath(book.filePath, 'file'), options.baseDirPath);
        final file = File(filePath);
        if (!await file.exists()) continue;
        try {
          final size = await file.length();
          if (size <= 0 ||
              (book.fileMd5?.isNotEmpty == true &&
                  !await matchesEditionDigest(book.fileMd5, file))) {
            throw const FormatException('Local file does not match book');
          }
          final digest = (await sha256.bind(file.openRead()).first).toString();
          pendingBookUploads.add((book, file, digest, size));
        } catch (e) {
          failedFiles[syncFileName(book.filePath)] = SyncFailure.classify(e);
        }
      }
    }

    if (pendingBookUploads.isEmpty && pendingCoverUploads.isEmpty) {
      return (
        cursor: cursor,
        booksUploaded: 0,
        booksDeduplicated: 0,
        coversDownloaded: coversDownloaded,
        coversUploaded: 0,
        blobsChanged: blobsChanged,
        failedFiles: failedFiles,
      );
    }

    // Single batch dedup check for all pending books and covers.
    final check = await client.checkBlobs(
      sha256s: [
        for (final item in pendingBookUploads) item.$3,
        for (final item in pendingCoverUploads) item.$3,
      ],
    );

    final dedupBindBooks = <SyncBookRecord>[];
    final dedupFileShas = <String, String>{};
    final dedupCoverShas = <String, String>{};

    for (final item in pendingBookUploads) {
      final (book, file, digest, size) = item;
      if (check.presentSha256s.contains(digest)) {
        dedupBindBooks.add(book);
        dedupFileShas[book.bookKey] = digest;
        final prev = knownBlobs[book.bookKey];
        knownBlobs[book.bookKey] = CloudBookBlobInfo(
          bookKey: book.bookKey,
          fileSha256: digest,
          coverSha256: prev?.coverSha256,
          fileSizeBytes: size,
          format: prev?.format,
        );
        booksDeduplicated++;
        blobsChanged = true;
      } else {
        try {
          final receipt = await client.uploadBlob(
            sha256Hex: digest,
            file: file,
            kind: 'book',
            bookKey: book.bookKey,
            fileName: syncFileName(book.filePath),
          );
          acknowledge(receipt);
          final prev = knownBlobs[book.bookKey];
          knownBlobs[book.bookKey] = CloudBookBlobInfo(
            bookKey: book.bookKey,
            fileSha256: digest,
            coverSha256: prev?.coverSha256,
            fileSizeBytes: size,
            format: prev?.format,
          );
          booksUploaded++;
          blobsChanged = true;
        } catch (e) {
          failedFiles[syncFileName(book.filePath)] = SyncFailure.classify(e);
        }
      }
    }

    for (final item in pendingCoverUploads) {
      final (book, file, digest) = item;
      if (check.presentSha256s.contains(digest)) {
        if (!dedupBindBooks.any((b) => b.bookKey == book.bookKey)) {
          dedupBindBooks.add(book);
        }
        dedupCoverShas[book.bookKey] = digest;
        final prev = knownBlobs[book.bookKey];
        knownBlobs[book.bookKey] = CloudBookBlobInfo(
          bookKey: book.bookKey,
          fileSha256: prev?.fileSha256,
          coverSha256: digest,
          fileSizeBytes: prev?.fileSizeBytes,
          format: prev?.format,
        );
        blobsChanged = true;
      } else {
        try {
          final receipt = await client.uploadBlob(
            sha256Hex: digest,
            file: file,
            kind: 'cover',
            bookKey: book.bookKey,
            fileName: syncFileName(book.coverPath),
          );
          acknowledge(receipt);
          final prev = knownBlobs[book.bookKey];
          knownBlobs[book.bookKey] = CloudBookBlobInfo(
            bookKey: book.bookKey,
            fileSha256: prev?.fileSha256,
            coverSha256: digest,
            fileSizeBytes: prev?.fileSizeBytes,
            format: prev?.format,
          );
          coversUploaded++;
          blobsChanged = true;
        } catch (e) {
          failedFiles[syncFileName(book.coverPath)] = SyncFailure.classify(e);
          AnxLog.warning('Cover upload failed (${book.bookKey}): $e');
        }
      }
    }

    // Bind any 0-byte deduplicated blobs onto their book records in one push.
    if (dedupBindBooks.isNotEmpty) {
      final bound = await client.push(CloudPushRequest(
        idempotencyKey: 'dedup_${client.deviceId}_${_uuid.v4()}',
        books: dedupBindBooks,
        bookFileSha256s: dedupFileShas,
        bookCoverSha256s: dedupCoverShas,
      ));
      if (bound.prevSeq == cursor &&
          bound.appliedSeq > cursor &&
          bound.mergedBooks.isEmpty &&
          bound.mergedNotes.isEmpty) {
        cursor = bound.appliedSeq;
      }
    }

    return (
      cursor: cursor,
      booksUploaded: booksUploaded,
      booksDeduplicated: booksDeduplicated,
      coversDownloaded: coversDownloaded,
      coversUploaded: coversUploaded,
      blobsChanged: blobsChanged,
      failedFiles: failedFiles,
    );
  }

  Future<Map<String, int>> _loadIntMapKv(String key) async {
    final raw = await metaStore.getKv(key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.value is num) e.key.toString(): (e.value as num).toInt(),
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveIntMapKv(String key, Map<String, int> data) =>
      metaStore.setKv(key, jsonEncode(data));

  Future<Map<String, Map<String, int>>> _loadNestedIntMapKv(String key) async {
    final raw = await metaStore.getKv(key);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final out = <String, Map<String, int>>{};
      for (final e in decoded.entries) {
        if (e.value is Map) {
          out[e.key.toString()] = {
            for (final inner in (e.value as Map).entries)
              if (inner.value is num)
                inner.key.toString(): (inner.value as num).toInt(),
          };
        }
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveNestedIntMapKv(
    String key,
    Map<String, Map<String, int>> data,
  ) =>
      metaStore.setKv(key, jsonEncode(data));

  static bool _mapContentEquals<T>(
    Map<String, T> a,
    Map<String, T> b,
    bool Function(T, T) equals,
  ) {
    if (a.length != b.length) return false;
    for (final e in a.entries) {
      final other = b[e.key];
      if (other == null || !equals(e.value, other)) return false;
    }
    return true;
  }
}
