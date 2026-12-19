import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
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

      final (remoteRaw, nativeSeconds, projectedNotes, projectedDeletes) =
          await _extractFromFile(tempPath);
      RawSqliteSnapshot? baseRaw;
      if (savedBaseJson != null) {
        try {
          baseRaw = RawSqliteSnapshot.fromJson(
            (jsonDecode(savedBaseJson) as Map)
                .map((k, v) => MapEntry(k.toString(), v)),
          );
        } catch (_) {
          baseRaw = null;
        }
      }

      final (deltaSnapshot, importedCount) = buildDeltaSnapshot(
        remoteRaw: remoteRaw,
        projectedNotes: projectedNotes,
        projectedDeletes: projectedDeletes,
        nativeSeconds: nativeSeconds ?? previousNative,
        baseRaw: baseRaw,
        clock: clock,
      );

      return CalibreBridgePullResult(
        deltaSnapshot: deltaSnapshot,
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
          progressHlc: s,
          isDeleted: r.isDeleted,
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
          progressHlc: r.lastReadPosition.isNotEmpty ? s : HlcTimestamp.zero,
          isDeleted: r.isDeleted,
          deleteHlc: s,
        );
        importedCount++;
      } else {
        final metaChanged = !r.metaEquals(b);
        final progressChanged = !r.progressEquals(b);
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
            deleteHlc: deleteChanged ? freshExternalTick() : HlcTimestamp.zero,
          );
          importedCount++;
        }
      }
    }

    // ---- 2. Notes ----
    // The compatibility mirror cannot express causal versions. Re-importing
    // its visible copy as another writer would revive resolved thoughts.
    for (final entry in remoteRaw.notes.entries) {
      if (entry.value.type.startsWith(BookNote.thoughtPrefix)) continue;
      final key = entry.key;
      final r = entry.value;
      if (projectedNotes?[key] == _noteHash(r)) continue;
      final b = baseRaw?.notes[key];
      if (baseRaw == null) {
        final s = stampForBootstrap(r.updateTimeIso);
        notes[key] = SyncNoteRecord(
          noteKey: key,
          bookKey: r.bookKey,
          cfi: r.cfi,
          type: r.type,
          content: r.content,
          chapter: r.chapter,
          color: r.color,
          styleHlc: s,
          readerNote: r.readerNote,
          readerNoteHlc: (r.readerNote != null && r.readerNote!.isNotEmpty)
              ? s
              : HlcTimestamp.zero,
          createTimeIso: r.createTimeIso,
          updateTimeIso: r.updateTimeIso,
          isDeleted: false,
          deleteHlc: s,
        );
        importedCount++;
      } else if (b == null) {
        final s = freshExternalTick();
        notes[key] = SyncNoteRecord(
          noteKey: key,
          bookKey: r.bookKey,
          cfi: r.cfi,
          type: r.type,
          content: r.content,
          chapter: r.chapter,
          color: r.color,
          styleHlc: s,
          readerNote: r.readerNote,
          readerNoteHlc: (r.readerNote != null && r.readerNote!.isNotEmpty)
              ? s
              : HlcTimestamp.zero,
          createTimeIso: r.createTimeIso,
          updateTimeIso: r.updateTimeIso,
          isDeleted: false,
          deleteHlc: s,
        );
        importedCount++;
      } else {
        final styleChanged = !r.styleEquals(b);
        final readerChanged = !r.readerNoteEquals(b);
        if (styleChanged || readerChanged) {
          notes[key] = SyncNoteRecord(
            noteKey: key,
            bookKey: r.bookKey,
            cfi: r.cfi,
            type: r.type,
            content: r.content,
            chapter: r.chapter,
            color: r.color,
            styleHlc: styleChanged ? freshExternalTick() : HlcTimestamp.zero,
            readerNote: r.readerNote,
            readerNoteHlc:
                readerChanged ? freshExternalTick() : HlcTimestamp.zero,
            createTimeIso: r.createTimeIso,
            updateTimeIso: r.updateTimeIso,
            isDeleted: false,
            deleteHlc: HlcTimestamp.zero,
          );
          importedCount++;
        }
      }
    }
    if (baseRaw != null) {
      for (final entry in baseRaw.notes.entries) {
        if (entry.value.type.startsWith(BookNote.thoughtPrefix)) continue;
        if (remoteRaw.notes.containsKey(entry.key)) continue;
        if (projectedNotes != null && !projectedNotes.containsKey(entry.key))
          continue;
        final b = entry.value;
        notes[entry.key] = SyncNoteRecord(
          noteKey: b.noteKey,
          bookKey: b.bookKey,
          cfi: b.cfi,
          type: b.type,
          content: b.content,
          chapter: b.chapter,
          color: b.color,
          styleHlc: HlcTimestamp.zero,
          readerNote: b.readerNote,
          readerNoteHlc: HlcTimestamp.zero,
          createTimeIso: b.createTimeIso,
          updateTimeIso: DateTime.now().toIso8601String(),
          isDeleted: true,
          deleteHlc: freshExternalTick(),
        );
        importedCount++;
      }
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
  /// ONLY if its semantic contents differ from [remoteBeforePush], never
  /// popping up a conflict dialog. Returns `true` if remote DB was updated.
  static Future<bool> pushMergedSnapshotIfNeeded({
    required SyncClientBase client,
    required SyncMetaStore metaStore,
    required RawSqliteSnapshot localAfterMerge,
    required CalibreBridgePullResult pullResult,
    bool reportConflict = false,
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

    if (pullResult.remoteExists && localSemanticHash == remoteSemanticHash) {
      // Remote database7.db already matches our merged view -> just refresh base.
      await _persistBaseline(
        metaStore: metaStore,
        sha: pullResult.remoteSha256,
        raw: localAfterMerge,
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
    RemoteTransferMetadata? remoteMeta,
    int? fileSize,
  }) async {
    if (sha != null) {
      await metaStore.setKv(_kvBaseSha, sha);
    }
    await metaStore.setKv(_kvBaseJson, jsonEncode(raw.toJson()));
    if (remoteMeta != null) {
      final normEtag = SyncClientBase.normalizeEtag(remoteMeta.eTag);
      if (normEtag != null) {
        final sig =
            '$normEtag|${fileSize ?? ''}|${remoteMeta.mTime?.millisecondsSinceEpoch ?? ''}';
        await metaStore.setKv(_kvRemoteSig, sig);
      }
    }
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
                'readerNote': n.readerNote,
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
          'CREATE TABLE anx_v2_projection(seconds TEXT, notes TEXT, deletions TEXT)');
      await db.insert('anx_v2_projection', {
        'seconds': jsonEncode(native),
        'deletions': jsonEncode(
            {for (final e in raw.books.entries) e.key: e.value.isDeleted}),
        'notes': jsonEncode(
            {for (final e in raw.notes.entries) e.key: _noteHash(e.value)}),
      });
    } finally {
      await db.close();
    }
  }

  static Future<
      (
        RawSqliteSnapshot,
        Map<String, int>?,
        Map<String, String>?,
        Map<String, bool>?
      )> _extractFromFile(String path) async {
    final db = await _openMirror(path, readOnly: true);
    try {
      final raw = await SqliteSnapshotCodec.extractRawSnapshot(db);
      if ((await db.rawQuery(
              "SELECT 1 FROM sqlite_master WHERE type='table' AND name='anx_v2_projection'"))
          .isEmpty) {
        return (raw, null, null, null);
      }
      final row = (await db.query('anx_v2_projection')).single;
      return (
        raw,
        Map<String, int>.from(jsonDecode(row['seconds'] as String)),
        Map<String, String>.from(jsonDecode(row['notes'] as String)),
        row['deletions'] == null
            ? null
            : Map<String, bool>.from(jsonDecode(row['deletions'] as String))
      );
    } finally {
      await db.close();
    }
  }
}
