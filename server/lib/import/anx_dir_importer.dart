import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../storage/blob_store.dart';

class ImportReport {
  ImportReport({
    required this.sourcePath,
    required this.dryRun,
    required this.hardlink,
    this.syncV2DevicesFound = 0,
    this.retiredDevicesFound = 0,
    this.legacyDbFound = false,
    this.legacyExtraBooks = 0,
    this.totalBooks = 0,
    this.activeBooks = 0,
    this.booksByFormat = const {},
    this.totalNotes = 0,
    this.conflictNotes = 0,
    this.totalGroups = 0,
    this.totalTags = 0,
    this.totalThemes = 0,
    this.totalReadingSeconds = 0,
    this.bookBlobsIngested = 0,
    this.coverBlobsIngested = 0,
    this.fontBlobsIngested = 0,
    this.bgimgBlobsIngested = 0,
    this.aiSessionsImported = 0,
    this.readingDataImported = 0,
    this.preferencesImported = 0,
    this.missingBookFiles = const [],
    this.missingCoverFiles = const [],
  });

  final String sourcePath;
  final bool dryRun;
  final bool hardlink;
  int syncV2DevicesFound;
  int retiredDevicesFound;
  bool legacyDbFound;
  int legacyExtraBooks;
  int totalBooks;
  int activeBooks;
  Map<String, int> booksByFormat;
  int totalNotes;
  int conflictNotes;
  int totalGroups;
  int totalTags;
  int totalThemes;
  int totalReadingSeconds;
  int bookBlobsIngested;
  int coverBlobsIngested;
  int fontBlobsIngested;
  int bgimgBlobsIngested;
  int aiSessionsImported;
  int readingDataImported;
  int preferencesImported;
  List<String> missingBookFiles;
  List<String> missingCoverFiles;

  Map<String, dynamic> toJson() => {
        'sourcePath': sourcePath,
        'dryRun': dryRun,
        'hardlink': hardlink,
        'syncV2DevicesFound': syncV2DevicesFound,
        'retiredDevicesFound': retiredDevicesFound,
        'legacyDbFound': legacyDbFound,
        'legacyExtraBooks': legacyExtraBooks,
        'totalBooks': totalBooks,
        'activeBooks': activeBooks,
        'booksByFormat': booksByFormat,
        'totalNotes': totalNotes,
        'conflictNotes': conflictNotes,
        'totalGroups': totalGroups,
        'totalTags': totalTags,
        'totalThemes': totalThemes,
        'totalReadingSeconds': totalReadingSeconds,
        'bookBlobsIngested': bookBlobsIngested,
        'coverBlobsIngested': coverBlobsIngested,
        'fontBlobsIngested': fontBlobsIngested,
        'bgimgBlobsIngested': bgimgBlobsIngested,
        'aiSessionsImported': aiSessionsImported,
        'readingDataImported': readingDataImported,
        'preferencesImported': preferencesImported,
        'missingBookFiles': missingBookFiles,
        'missingCoverFiles': missingCoverFiles,
      };
}

/// Strictly read-only, zero-upload local importer for:
/// 1. VPS `/webdav/<user>/anx/` directories (including `anx-calibre-manager`
///    `database7.db`, `sync_v2/devices/*`, `sync_v2/retired/*`, `data/*`).
/// 2. Local client backup directories (`app_database.db` + `file/` + `cover/`).
class AnxDirImporter {
  AnxDirImporter({required this.db, required this.blobStore});

  final CloudDatabase db;
  final BlobStore blobStore;

  Future<ImportReport> importDirectory(
    String rawSourceDir, {
    bool dryRun = false,
    bool hardlink = false,
  }) async {
    final resolvedDir = _resolveSourceRoot(rawSourceDir);
    if (!Directory(resolvedDir).existsSync()) {
      throw FileSystemException('Import source directory not found', resolvedDir);
    }

    final report = ImportReport(
      sourcePath: resolvedDir,
      dryRun: dryRun,
      hardlink: hardlink,
      booksByFormat: {},
      missingBookFiles: [],
      missingCoverFiles: [],
    );

    // Locate media directories (supports both `anx/data/file` and local `file`).
    final fileDir = _firstExistingDir([
      p.join(resolvedDir, 'data', 'file'),
      p.join(resolvedDir, 'file'),
    ]);
    final coverDir = _firstExistingDir([
      p.join(resolvedDir, 'data', 'cover'),
      p.join(resolvedDir, 'cover'),
    ]);
    final fontDir = _firstExistingDir([
      p.join(resolvedDir, 'data', 'font'),
      p.join(resolvedDir, 'font'),
    ]);
    final bgimgDir = _firstExistingDir([
      p.join(resolvedDir, 'data', 'bgimg'),
      p.join(resolvedDir, 'bgimg'),
    ]);

    // 1. Collect all Sync v2 device snapshots (active + retired).
    final snapshots = <DeviceStateSnapshot>[];
    final aiSessions = <String, Map<String, dynamic>>{};
    final readingDataItems = <String, Map<String, dynamic>>{};
    final preferencesByGroup = <String, Map<String, dynamic>>{};

    final syncV2Dir = Directory(p.join(resolvedDir, 'sync_v2'));
    final devicesDir = Directory(p.join(syncV2Dir.path, 'devices'));
    final retiredIds = <String>{};

    if (devicesDir.existsSync()) {
      final retiredIndex = File(p.join(devicesDir.path, 'retired.json'));
      if (retiredIndex.existsSync()) {
        try {
          final parsed = jsonDecode(retiredIndex.readAsStringSync());
          final entries = parsed is Map ? (parsed['entries'] ?? parsed) : null;
          if (entries is Map) {
            for (final entry in entries.entries) {
              final val = entry.value;
              if (val is Map) {
                final manifest = DeviceManifest.fromJson(
                  val.map((k, v) => MapEntry(k.toString(), v)),
                );
                retiredIds.add(manifest.deviceId);
                final archiveFile = File(p.join(
                  syncV2Dir.path,
                  'retired',
                  '${manifest.deviceId}-${manifest.stateHash}.json',
                ));
                if (archiveFile.existsSync()) {
                  final snap = DeviceStateSnapshot.fromJson(
                    jsonDecode(archiveFile.readAsStringSync())
                        as Map<String, dynamic>,
                  );
                  snapshots.add(snap);
                  report.retiredDevicesFound++;
                }
              }
            }
          }
        } catch (_) {}
      }

      for (final entity in devicesDir.listSync()) {
        if (entity is! Directory) continue;
        final deviceId = p.basename(entity.path);
        if (retiredIds.contains(deviceId)) continue;
        final stateFile = File(p.join(entity.path, 'state.json'));
        if (stateFile.existsSync()) {
          try {
            final snap = DeviceStateSnapshot.fromJson(
              jsonDecode(stateFile.readAsStringSync()) as Map<String, dynamic>,
            );
            snapshots.add(snap);
            report.syncV2DevicesFound++;
          } catch (_) {}
        }

        // Optional modules per device: ai_history.json, reading-*.json, preferences-*.json, settings.json
        for (final f in entity.listSync().whereType<File>()) {
          final name = p.basename(f.path);
          if (name == 'ai_history.json') {
            _collectAiHistory(f, aiSessions);
          } else if (name.startsWith('reading-') && name.endsWith('.json')) {
            final kind = name.substring('reading-'.length, name.length - 5);
            _collectReadingData(f, kind, readingDataItems);
          } else if (name.startsWith('preferences-') && name.endsWith('.json')) {
            final group = name.substring('preferences-'.length, name.length - 5);
            _collectPreferences(f, group, preferencesByGroup);
          } else if (name == 'settings.json') {
            _collectPreferences(f, 'legacy_settings', preferencesByGroup);
          }
        }
      }
    }

    // 2. Merge Sync v2 snapshots via exact SyncV2Merger.
    final emptySeed = DeviceStateSnapshot(
      deviceId: '_cloud_importer',
      deviceName: 'Anx Cloud Importer',
      generatedAtIso: DateTime.now().toUtc().toIso8601String(),
      latestHlc: HlcTimestamp.zero,
      books: const {},
      notes: const {},
      groups: const {},
      tags: const {},
      bookTags: const {},
      themes: const {},
      ownReadingTime: const {},
    );

    final merged = SyncV2Merger.merge(
      localDeviceId: '_cloud_importer',
      clock: HlcClock(nodeId: '_cloud_importer'),
      localState: emptySeed,
      knownReadingCountersByDevice: const {},
      remoteStates: snapshots,
    );

    final books = Map<String, SyncBookRecord>.from(merged.books);
    final notes = Map<String, SyncNoteRecord>.from(merged.notes);
    final groups = Map<String, SyncGroupRecord>.from(merged.groups);
    final tags = Map<String, SyncTagRecord>.from(merged.tags);
    final bookTags = Map<String, SyncBookTagRecord>.from(merged.bookTags);
    final themes = Map<String, SyncThemeRecord>.from(merged.themes);
    final countersByDevice = <String, Map<String, int>>{
      for (final e in merged.readingTimeByDevice.entries)
        e.key: Map<String, int>.from(e.value),
    };
    final clearedByWriter = <String, Map<String, int>>{
      for (final e in merged.readingTimeCleared.entries)
        e.key: Map<String, int>.from(e.value),
    };

    // 3. Also inspect legacy SQLite (`database7.db` or `app_database.db`) read-only.
    final legacyDbFile = _firstExistingFile([
      p.join(resolvedDir, 'database7.db'),
      p.join(resolvedDir, 'app_database.db'),
    ]);
    if (legacyDbFile != null) {
      report.legacyDbFound = true;
      _mergeLegacySqliteReadOnly(
        legacyDbFile,
        fileDir: fileDir,
        hasSyncV2: snapshots.isNotEmpty,
        books: books,
        notes: notes,
        groups: groups,
        tags: tags,
        bookTags: bookTags,
        themes: themes,
        countersByDevice: countersByDevice,
        report: report,
      );
    }

    // Compute stats for report before writing.
    report.totalBooks = books.length;
    report.activeBooks = books.values.where((b) => !b.isDeleted).length;
    for (final b in books.values) {
      if (b.isDeleted) continue;
      final fmt = CloudDatabase.inferFormat(b.filePath);
      report.booksByFormat[fmt] = (report.booksByFormat[fmt] ?? 0) + 1;
    }
    report.totalNotes = notes.values.where((n) => !n.isDeleted).length;
    report.conflictNotes = notes.values
        .where((n) => !n.isDeleted && n.versions?.pending == true)
        .length;
    report.totalGroups = groups.values.where((g) => !g.isDeleted).length;
    report.totalTags = tags.values.where((t) => !t.isDeleted).length;
    report.totalThemes = themes.values.where((t) => !t.isDeleted).length;
    final netTotals = SyncRecordMerger.computeReadingTotals(
      countersByDevice: countersByDevice,
      clearedByWriter: clearedByWriter,
    );
    report.totalReadingSeconds =
        netTotals.values.fold<int>(0, (sum, sec) => sum + sec);
    report.aiSessionsImported = aiSessions.length;
    report.readingDataImported = readingDataItems.length;
    report.preferencesImported = preferencesByGroup.length;

    // 4. Match and ingest media files (book files, covers, fonts, bgimgs).
    final bookShaByKey = <String, String>{};
    final coverShaByKey = <String, String>{};
    final ingestedBlobs = <StoredBlob>[];
    final assetRows = <(String kind, String name, String sha256)>[];

    for (final book in books.values) {
      final bookFile = _resolveMediaFile(fileDir, book.filePath);
      if (bookFile != null) {
        if (dryRun) {
          report.bookBlobsIngested++;
        } else {
          final blob = await blobStore.ingestLocalFile(
            bookFile,
            kind: 'book',
            hardlink: hardlink,
          );
          ingestedBlobs.add(blob);
          bookShaByKey[book.bookKey] = blob.sha256;
          report.bookBlobsIngested++;
        }
      } else if (!book.isDeleted && book.filePath.isNotEmpty) {
        report.missingBookFiles.add('${book.title} (${book.filePath})');
      }

      final coverFile = _resolveMediaFile(coverDir, book.coverPath);
      if (coverFile != null) {
        if (dryRun) {
          report.coverBlobsIngested++;
        } else {
          final blob = await blobStore.ingestLocalFile(
            coverFile,
            kind: 'cover',
            hardlink: hardlink,
          );
          ingestedBlobs.add(blob);
          coverShaByKey[book.bookKey] = blob.sha256;
          report.coverBlobsIngested++;
        }
      } else if (!book.isDeleted && book.coverPath.isNotEmpty) {
        report.missingCoverFiles.add('${book.title} (${book.coverPath})');
      }
    }

    if (fontDir != null) {
      for (final f in fontDir.listSync().whereType<File>()) {
        final name = p.basename(f.path);
        if (name.startsWith('.')) continue;
        if (dryRun) {
          report.fontBlobsIngested++;
        } else {
          final blob = await blobStore.ingestLocalFile(
            f,
            kind: 'font',
            hardlink: hardlink,
          );
          ingestedBlobs.add(blob);
          assetRows.add(('font', name, blob.sha256));
          report.fontBlobsIngested++;
        }
      }
    }

    if (bgimgDir != null) {
      for (final f in bgimgDir.listSync().whereType<File>()) {
        final name = p.basename(f.path);
        if (name.startsWith('.')) continue;
        if (dryRun) {
          report.bgimgBlobsIngested++;
        } else {
          final blob = await blobStore.ingestLocalFile(
            f,
            kind: 'bgimg',
            hardlink: hardlink,
          );
          ingestedBlobs.add(blob);
          assetRows.add(('bgimg', name, blob.sha256));
          report.bgimgBlobsIngested++;
        }
      }
    }

    if (dryRun) return report;

    // 5. Commit all imported records atomically into CloudDatabase.
    await db.writeTxn(() {
      const source = '_vps_import';
      for (final blob in ingestedBlobs) {
        db.registerBlob(blob);
      }
      for (final (kind, name, sha) in assetRows) {
        db.db.execute(
          '''
          INSERT OR REPLACE INTO assets_registry(kind, name, blob_sha256, created_at_ms)
          VALUES (?, ?, ?, ?)
          ''',
          [kind, name, sha, DateTime.now().millisecondsSinceEpoch],
        );
      }
      for (final g in groups.values) {
        db.upsertMergedGroupInTxn(g, sourceDevice: source);
      }
      for (final t in tags.values) {
        db.upsertMergedTagInTxn(t, sourceDevice: source);
      }
      for (final th in themes.values) {
        db.upsertMergedThemeInTxn(th, sourceDevice: source);
      }
      for (final b in books.values) {
        db.upsertMergedBookInTxn(
          b,
          sourceDevice: source,
          fileSha256: bookShaByKey[b.bookKey],
          coverSha256: coverShaByKey[b.bookKey],
        );
      }
      for (final bt in bookTags.values) {
        db.upsertMergedBookTagInTxn(bt, sourceDevice: source);
      }
      for (final n in notes.values) {
        db.upsertMergedNoteInTxn(n, sourceDevice: source);
      }
      for (final dev in countersByDevice.entries) {
        for (final cell in dev.value.entries) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(cell.key);
          if (parsed == null || cell.value <= 0) continue;
          db.upsertReadingCounterInTxn(
            ReadingTimeCounterRecord(
              deviceId: dev.key,
              bookKey: parsed.$1,
              date: parsed.$2,
              seconds: cell.value,
            ),
            sourceDevice: source,
          );
        }
      }
      for (final writer in clearedByWriter.entries) {
        for (final cell in writer.value.entries) {
          final parsed = SyncKeyBuilder.parseReadingTimeKey(cell.key);
          if (parsed == null || cell.value <= 0) continue;
          db.upsertReadingClearedInTxn(
            ReadingTimeClearedRecord(
              writerDeviceId: writer.key,
              bookKey: parsed.$1,
              date: parsed.$2,
              clearedSeconds: cell.value,
            ),
            sourceDevice: source,
          );
        }
      }
      for (final entry in aiSessions.entries) {
        final payload = entry.value;
        final hlc = db.nextServerHlc(nodeId: source);
        db.db.execute(
          '''
          INSERT OR REPLACE INTO ai_sessions
            (session_id, book_key, title, pinned, archived, payload_json, hlc, is_deleted, server_seq)
          VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?)
          ''',
          [
            entry.key,
            payload['bookKey']?.toString(),
            payload['title']?.toString() ?? '',
            payload['pinned'] == true ? 1 : 0,
            payload['archived'] == true ? 1 : 0,
            jsonEncode(payload),
            hlc.encode(),
            db.latestSeq + 1,
          ],
        );
      }
      for (final entry in readingDataItems.entries) {
        final sep = entry.key.indexOf('::');
        final kind = entry.key.substring(0, sep);
        final itemKey = entry.key.substring(sep + 2);
        final hlc = db.nextServerHlc(nodeId: source);
        db.db.execute(
          '''
          INSERT OR REPLACE INTO reading_data_items
            (kind, item_key, payload_json, hlc, is_deleted, server_seq)
          VALUES (?, ?, ?, ?, 0, ?)
          ''',
          [kind, itemKey, jsonEncode(entry.value), hlc.encode(), db.latestSeq + 1],
        );
      }
      for (final entry in preferencesByGroup.entries) {
        db.upsertPreferenceInTxn(
          prefGroup: entry.key,
          payload: entry.value,
          hlc: db.nextServerHlc(nodeId: source),
          sourceDevice: source,
        );
      }
    });

    return report;
  }

  void _mergeLegacySqliteReadOnly(
    File dbFile, {
    required Directory? fileDir,
    required bool hasSyncV2,
    required Map<String, SyncBookRecord> books,
    required Map<String, SyncNoteRecord> notes,
    required Map<String, SyncGroupRecord> groups,
    required Map<String, SyncTagRecord> tags,
    required Map<String, SyncBookTagRecord> bookTags,
    required Map<String, SyncThemeRecord> themes,
    required Map<String, Map<String, int>> countersByDevice,
    required ImportReport report,
  }) {
    final legacy = sqlite3.open(dbFile.path, mode: OpenMode.readOnly);
    try {
      final tableNames = {
        for (final r in legacy
            .select("SELECT name FROM sqlite_master WHERE type='table'"))
          r['name'] as String,
      };
      final seedClock = HlcClock(nodeId: '_legacy_db');

      // 1. Groups
      final groupKeyById = <int, String>{0: 'group:root'};
      if (tableNames.contains('tb_groups')) {
        final rawGroups = legacy.select('SELECT * FROM tb_groups');
        // Resolve parents iteratively
        final remaining = List<Row>.from(rawGroups);
        for (var pass = 0; pass < 8 && remaining.isNotEmpty; pass++) {
          remaining.removeWhere((r) {
            final id = (r['id'] as num?)?.toInt() ?? 0;
            final parentId = (r['parent_id'] as num?)?.toInt();
            if (id == 0) {
              groupKeyById[0] = 'group:root';
              return true;
            }
            if (parentId != null && !groupKeyById.containsKey(parentId)) {
              return false;
            }
            final parentKey = parentId == null ? null : groupKeyById[parentId];
            final name = r['name']?.toString() ?? '';
            final gKey = SyncKeyBuilder.groupKey(
              id: id,
              name: name,
              parentKey: parentKey,
            );
            groupKeyById[id] = gKey;
            groups.putIfAbsent(
              gKey,
              () => SyncGroupRecord(
                groupKey: gKey,
                name: name,
                parentKey: parentKey,
                manualOrder: r.keys.contains('manual_order')
                    ? r['manual_order']?.toString()
                    : null,
                isDeleted: ((r['is_deleted'] as num?)?.toInt() ?? 0) != 0,
                createTimeIso: r['create_time']?.toString(),
                updateTimeIso: r['update_time']?.toString(),
                hlc: seedClock.seedFromDateTime(
                  DateTime.tryParse(r['update_time']?.toString() ?? ''),
                ),
              ),
            );
            return true;
          });
        }
      }

      // 2. Books
      final bookKeyById = <int, String>{};
      if (tableNames.contains('tb_books')) {
        for (final r in legacy.select('SELECT * FROM tb_books')) {
          final id = (r['id'] as num).toInt();
          final filePath = r['file_path']?.toString() ?? '';
          final title = r['title']?.toString() ?? '';
          var fileMd5 = r.keys.contains('file_md5')
              ? r['file_md5']?.toString()
              : null;
          if (fileMd5 == null || fileMd5.trim().isEmpty) {
            final mediaFile = _resolveMediaFile(fileDir, filePath);
            if (mediaFile != null) {
              fileMd5 = md5.convert(mediaFile.readAsBytesSync()).toString();
            }
          }
          final bKey = SyncKeyBuilder.bookKey(
            fileMd5: fileMd5,
            filePath: filePath,
            title: title,
          );
          bookKeyById[id] = bKey;

          if (!books.containsKey(bKey)) {
            final updateIso = r['update_time']?.toString() ??
                DateTime.now().toUtc().toIso8601String();
            final createIso = r['create_time']?.toString() ?? updateIso;
            final hlc = seedClock.seedFromDateTime(DateTime.tryParse(updateIso));
            final gId = r.keys.contains('group_id')
                ? ((r['group_id'] as num?)?.toInt() ?? 0)
                : 0;
            final deleted = ((r['is_deleted'] as num?)?.toInt() ?? 0) != 0;
            books[bKey] = SyncBookRecord(
              bookKey: bKey,
              fileMd5: fileMd5,
              title: title,
              author: r['author']?.toString() ?? '',
              description: r['description']?.toString(),
              coverPath: r['cover_path']?.toString() ?? '',
              filePath: filePath,
              rating: r.keys.contains('rating')
                  ? ((r['rating'] as num?)?.toDouble() ?? 0.0)
                  : 0.0,
              groupKey: groupKeyById[gId] ?? 'group:root',
              createTimeIso: createIso,
              metaHlc: hlc,
              lastReadPosition: r['last_read_position']?.toString() ?? '',
              readingPercentage:
                  (r['reading_percentage'] as num?)?.toDouble() ?? 0.0,
              progressUpdateTimeIso: updateIso,
              progressHlc: hlc,
              isDeleted: deleted,
              deleteHlc: hlc,
              deletedAtMs: r.keys.contains('deleted_at_ms')
                  ? (r['deleted_at_ms'] as num?)?.toInt()
                  : null,
            );
            if (hasSyncV2) report.legacyExtraBooks++;
          }
        }
      }

      // 3. Tags & BookTags (encoded as sentinel rows in tb_styles)
      final tagKeyById = <int, String>{};
      if (tableNames.contains('tb_styles')) {
        for (final r in legacy.select(
            'SELECT * FROM tb_styles WHERE ABS(font_size - 1.0) < 0.0001 AND font_family IS NOT NULL')) {
          final id = (r['id'] as num).toInt();
          final name = r['font_family']?.toString() ?? '';
          if (name.isEmpty) continue;
          final tKey = SyncKeyBuilder.tagKey(name);
          tagKeyById[id] = tKey;
          tags.putIfAbsent(
            tKey,
            () => SyncTagRecord(
              tagKey: tKey,
              name: name,
              colorValue: (r['line_height'] as num?)?.toInt(),
              isDeleted: false,
              hlc: seedClock.tick(),
            ),
          );
        }
        for (final r in legacy.select(
            'SELECT * FROM tb_styles WHERE ABS(font_size - 2.0) < 0.0001')) {
          final bookId = (r['line_height'] as num?)?.toInt();
          final tagId = (r['letter_spacing'] as num?)?.toInt();
          final bKey = bookId == null ? null : bookKeyById[bookId];
          final tKey = tagId == null ? null : tagKeyById[tagId];
          if (bKey == null || tKey == null) continue;
          final relKey = SyncKeyBuilder.bookTagKey(bKey, tKey);
          bookTags.putIfAbsent(
            relKey,
            () => SyncBookTagRecord(
              key: relKey,
              bookKey: bKey,
              tagKey: tKey,
              isDeleted: false,
              hlc: seedClock.tick(),
            ),
          );
        }
      }

      // 4. Themes
      if (tableNames.contains('tb_themes')) {
        for (final r in legacy.select('SELECT * FROM tb_themes')) {
          final bg = r['background_color']?.toString() ?? '';
          final fg = r['text_color']?.toString() ?? '';
          final img = r['background_image_path']?.toString() ?? '';
          final thKey = SyncKeyBuilder.themeKey(
            backgroundColor: bg,
            textColor: fg,
            backgroundImagePath: img,
          );
          themes.putIfAbsent(
            thKey,
            () => SyncThemeRecord(
              themeKey: thKey,
              backgroundColor: bg,
              textColor: fg,
              backgroundImagePath: img,
              isDeleted: false,
              hlc: seedClock.tick(),
            ),
          );
        }
      }

      // 5. Notes
      if (tableNames.contains('tb_notes')) {
        for (final r in legacy.select('SELECT * FROM tb_notes')) {
          final bookId = (r['book_id'] as num?)?.toInt();
          final bKey = bookId == null ? null : bookKeyById[bookId];
          if (bKey == null) continue;
          final type = r['type']?.toString() ?? 'highlight';
          final cfi = r['cfi']?.toString() ?? '';
          final content = r['content']?.toString() ?? '';
          final createIso = r['create_time']?.toString();
          final updateIso = r['update_time']?.toString() ??
              createIso ??
              DateTime.now().toUtc().toIso8601String();
          final nKey = SyncKeyBuilder.noteKey(
            bookKey: bKey,
            type: type,
            cfi: cfi,
            createTimeIso: createIso,
            content: content,
          );
          if (notes.containsKey(nKey)) continue;
          final hlc = seedClock.seedFromDateTime(DateTime.tryParse(updateIso));
          final readerNote = r.keys.contains('reader_note')
              ? r['reader_note']?.toString()
              : null;
          notes[nKey] = SyncNoteRecord(
            noteKey: nKey,
            bookKey: bKey,
            cfi: cfi,
            type: type,
            content: content,
            chapter: r['chapter']?.toString() ?? '',
            color: r['color']?.toString() ?? '',
            styleHlc: hlc,
            readerNote: readerNote,
            readerNoteHlc: hlc,
            createTimeIso: createIso,
            updateTimeIso: updateIso,
            isDeleted: false,
            deleteHlc: HlcTimestamp.zero,
            referenceJson: r.keys.contains('reference_json')
                ? r['reference_json']?.toString()
                : null,
            referenceHlc: hlc,
          );
        }
      }

      // 6. Reading time (only bootstrap when sync_v2 didn't already carry counters)
      if (!hasSyncV2 && tableNames.contains('tb_reading_time')) {
        final ext = countersByDevice.putIfAbsent(
          externalBridgeDeviceId,
          () => <String, int>{},
        );
        for (final r in legacy.select(
            'SELECT book_id, date, SUM(reading_time) AS total FROM tb_reading_time GROUP BY book_id, date')) {
          final bookId = (r['book_id'] as num?)?.toInt();
          final bKey = bookId == null ? null : bookKeyById[bookId];
          final date = r['date']?.toString();
          final total = (r['total'] as num?)?.toInt() ?? 0;
          if (bKey == null || date == null || date.isEmpty || total <= 0) {
            continue;
          }
          final cell = SyncKeyBuilder.readingTimeKey(bKey, date);
          ext[cell] = (ext[cell] ?? 0) > total ? ext[cell]! : total;
        }
      }
    } finally {
      legacy.dispose();
    }
  }

  static void _collectAiHistory(
    File file,
    Map<String, Map<String, dynamic>> target,
  ) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      final entries = decoded is Map
          ? (decoded['entries'] ?? decoded['sessions'] ?? decoded['history'])
          : decoded;
      if (entries is List) {
        for (final item in entries) {
          if (item is Map) {
            final map = item.map((k, v) => MapEntry(k.toString(), v));
            final id = map['id']?.toString() ?? map['sessionId']?.toString();
            if (id != null && id.isNotEmpty) {
              target[id] = map;
            }
          }
        }
      } else if (entries is Map) {
        for (final e in entries.entries) {
          if (e.value is Map) {
            target[e.key.toString()] =
                (e.value as Map).map((k, v) => MapEntry(k.toString(), v));
          }
        }
      }
    } catch (_) {}
  }

  static void _collectReadingData(
    File file,
    String kind,
    Map<String, Map<String, dynamic>> target,
  ) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map) {
        final map = decoded.map((k, v) => MapEntry(k.toString(), v));
        final items = map['items'] ?? map['entries'] ?? map;
        if (items is Map) {
          for (final e in items.entries) {
            if (e.value is Map) {
              target['$kind::${e.key}'] =
                  (e.value as Map).map((k, v) => MapEntry(k.toString(), v));
            }
          }
        }
      }
    } catch (_) {}
  }

  static void _collectPreferences(
    File file,
    String group,
    Map<String, Map<String, dynamic>> target,
  ) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is Map) {
        target[group] = decoded.map((k, v) => MapEntry(k.toString(), v));
      }
    } catch (_) {}
  }

  static String _resolveSourceRoot(String rawDir) {
    final normalized = p.normalize(rawDir);
    if (Directory(p.join(normalized, 'sync_v2')).existsSync() ||
        File(p.join(normalized, 'database7.db')).existsSync() ||
        File(p.join(normalized, 'app_database.db')).existsSync()) {
      return normalized;
    }
    final nestedAnx = p.join(normalized, 'anx');
    if (Directory(nestedAnx).existsSync()) {
      return nestedAnx;
    }
    return normalized;
  }

  static Directory? _firstExistingDir(List<String> paths) {
    for (final path in paths) {
      final d = Directory(path);
      if (d.existsSync()) return d;
    }
    return null;
  }

  static File? _firstExistingFile(List<String> paths) {
    for (final path in paths) {
      final f = File(path);
      if (f.existsSync()) return f;
    }
    return null;
  }

  static File? _resolveMediaFile(Directory? dir, String storedPath) {
    if (dir == null || storedPath.trim().isEmpty) return null;
    final clean = storedPath.replaceAll('\\', '/');
    final base = p.posix.basename(clean);
    if (base.isEmpty || base == '.' || base == '/') return null;
    final direct = File(p.join(dir.path, base));
    if (direct.existsSync()) return direct;
    return null;
  }
}
