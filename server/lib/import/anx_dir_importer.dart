import 'dart:convert';
import 'dart:io';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/epub.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

import '../db/cloud_database.dart';
import '../services/shared_preferences.dart';
import 'legacy_archive.dart';
import 'legacy_modules.dart';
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

  final List<String> errors = [], warnings = [], extraBookKeys = [];
  final readingByKind = <String, int>{};
  int thoughtCount = 0, deletedChats = 0, clearedChats = 0, embeddedImages = 0;
  bool alreadyApplied = false, applied = false;
  String fingerprint = '';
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
        'fingerprint': fingerprint,
        'applied': applied,
        'alreadyApplied': alreadyApplied,
        'errors': errors,
        'warnings': warnings,
        'legacyExtraBookKeys': extraBookKeys,
        'thoughtCount': thoughtCount,
        'readingByKind': readingByKind,
        'deletedChats': deletedChats,
        'clearedChats': clearedChats,
        'embeddedImages': embeddedImages,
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
    String? expectedFingerprint,
    String? sourceLabel,
  }) async {
    if (File(rawSourceDir).existsSync()) {
      return withBackupDirectory(
          File(rawSourceDir),
          (dir) => importDirectory(dir.path,
              dryRun: dryRun,
              hardlink: false,
              expectedFingerprint: expectedFingerprint,
              sourceLabel: rawSourceDir));
    }
    final resolvedDir = _resolveSourceRoot(rawSourceDir);
    if (!Directory(resolvedDir).existsSync()) {
      throw FileSystemException(
          'Import source directory not found', resolvedDir);
    }

    // A read-only migration must not follow links to other libraries or to
    // unrelated files on the server. Check before opening even the manifests.
    final root = Directory(resolvedDir);
    if (FileSystemEntity.isLinkSync(root.path) ||
        await root
            .list(recursive: true, followLinks: false)
            .any((e) => e is Link)) {
      throw const FormatException(
          'Linked sources are not supported. Use a standalone copy.');
    }
    final report = ImportReport(
      sourcePath: sourceLabel ?? resolvedDir,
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

    final modules = LegacyModules(resolvedDir)..readDevices();
    final snapshots = modules.snapshots;
    report.retiredDevicesFound = modules.retired.length;
    report.syncV2DevicesFound =
        snapshots.where((s) => !modules.retired.contains(s.deviceId)).length;

    // 2. Merge Sync v2 snapshots via exact SyncV2Merger.
    final emptySeed = DeviceStateSnapshot(
      deviceId: '_cloud_importer',
      deviceName: 'Anx Cloud Importer',
      generatedAtIso: '1970-01-01T00:00:00.001Z',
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
    final bookIds = <int, String>{};
    final legacyDbFile = _firstExistingFile([
      p.join(resolvedDir, 'databases', 'app_database.db'),
      p.join(resolvedDir, 'database7.db'),
      p.join(resolvedDir, 'app_database.db'),
    ]);
    if (legacyDbFile != null) {
      report.legacyDbFound = true;
      try {
        await _mergeLegacySqliteReadOnly(
          legacyDbFile,
          bookKeyById: bookIds,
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
      } on Object {
        report.errors.add(
            'Cannot read legacy SQLite snapshot: ${p.basename(legacyDbFile.path)}');
      }
    }
    modules.readLocal(bookIds);
    report.errors.addAll(modules.errors);
    report.warnings.addAll(modules.warnings);
    final history = modules.history;
    final preferencesByGroup = modules.preferences;
    SharedPreferences.materializeBackup(preferencesByGroup);
    if (legacyDbFile == null &&
        snapshots.isEmpty &&
        !history.hasHistory &&
        modules.reading.isEmpty &&
        preferencesByGroup.isEmpty) {
      report.errors.add('No supported source data found');
    }
    report.thoughtCount =
        notes.values.where((n) => !n.isDeleted && n.isThought).length;
    report.deletedChats = history.deleted;
    report.clearedChats = history.cleared;
    report.embeddedImages = history.images;
    if (history.missingImages > 0) {
      report.warnings.add(
          'Missing chat images: ${history.missingImages}. Kept the transcript with attachment placeholders.');
    }
    if (history.rows.values
        .any((row) => (row['attachmentHashes'] as Map?)?.isNotEmpty == true)) {
      report.warnings.add(
          'Some message attachments were retained only on the original device. Check the original history before retiring it.');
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
    report.aiSessionsImported = history.rows.length;
    for (final e in modules.reading.entries) {
      report.readingByKind[e.key] = e.value.length;
      report.readingDataImported += e.value.length;
    }
    report.preferencesImported = preferencesByGroup.length;

    // Compare file identities in preview as well as on apply. Keep the
    // old stable book key, including TXT source identities, across platforms.
    final bookShaByKey = <String, String>{}, coverShaByKey = <String, String>{};
    final rawTexts = <String, (StoredBlob, String)>{};
    final media = <(File, StoredBlob)>[];
    final assetRows = <(String, String, String)>[];
    final files = <String, String>{};
    Future<StoredBlob> plan(File f, String kind) async {
      final blob =
          await blobStore.ingestLocalFile(f, kind: kind, inspectOnly: true);
      files[p.relative(f.path, from: resolvedDir)] = blob.sha256;
      media.add((f, blob));
      return blob;
    }

    final activeFiles = <String, Set<String>>{};
    final catalogueOnly = <String, String>{};
    for (final book in books.values.where((b) => !b.isDeleted)) {
      final path = _resolveMediaFile(fileDir, book.filePath)?.path;
      if (path != null && book.fileMd5?.isNotEmpty == true) {
        (activeFiles[path] ??= <String>{}).add(book.fileMd5!.toLowerCase());
      }
    }
    final usedPaths = <String, String>{};
    String portable(String path, String kind, String sha) {
      final name = p.posix.basename(path.replaceAll('\\', '/'));
      final clean = name
          .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
          .replaceAll(RegExp(r'[. ]+$'), '');
      final key = '$kind/${clean.toLowerCase()}';
      final collision = usedPaths.putIfAbsent(key, () => sha) != sha;
      if (collision ||
          clean.isEmpty ||
          utf8.encode(clean).length > 200 ||
          RegExp(r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
                  caseSensitive: false)
              .hasMatch(clean)) {
        final ext = p.posix.extension(clean);
        return '$kind/$sha${RegExp(r'^\.[a-zA-Z0-9]{1,8}$').hasMatch(ext) ? ext : ''}';
      }
      return '$kind/$clean';
    }

    for (final book in books.values.toList()
      ..sort((a, b) => a.bookKey.compareTo(b.bookKey))) {
      var file = _resolveMediaFile(fileDir, book.filePath);
      if (file != null &&
          book.isDeleted &&
          book.fileMd5?.isNotEmpty == true &&
          activeFiles.containsKey(file.path)) {
        // Old tombstones can keep the basename of a later edition. Never
        // bind the newer bytes to the deleted edition when restoring it.
        final digest = (await md5.bind(file.openRead()).first).toString();
        if (digest != book.fileMd5!.toLowerCase() &&
            activeFiles[file.path]!.contains(digest)) {
          report.warnings.add(
              'Deleted edition kept without reused original: ${book.bookKey}');
          file = null;
        }
      }
      final cover = _resolveMediaFile(coverDir, book.coverPath);
      var record = book;
      if (file != null) {
        final plain = file.path.toLowerCase().endsWith('.txt');
        final blob = await plan(file, plain ? 'source' : 'book');
        final expected = book.fileMd5?.trim().toLowerCase();
        if (blob.sizeBytes == 0 ||
            expected != null &&
                expected.isNotEmpty &&
                blob.md5 != expected &&
                !matchesTextSource(file, expected)) {
          report.errors.add(
              'Original does not match ${book.bookKey}: ${p.basename(file.path)}');
        }
        if (plain) {
          try {
            readableBookText(await file.readAsBytes());
          } on FormatException {
            report.errors.add('Unreadable TXT: ${book.bookKey}');
          }
          rawTexts[book.bookKey] = (blob, p.basename(file.path));
          record = record.copyWith(fileMd5: blob.md5);
        }
        bookShaByKey[book.bookKey] = blob.sha256;
        record = record.copyWith(
            filePath: portable(book.filePath, 'file', blob.sha256));
        report.bookBlobsIngested++;
      } else if (!book.isDeleted) {
        report.missingBookFiles.add('${book.title} (${book.filePath})');
        // Frozen clients could sync comic metadata without transferring
        // the archive. Keep the exact, known-to-be-absent identity.
        if (book.filePath.toLowerCase().endsWith('.cbz') &&
            RegExp(r'^md5:[a-f0-9]{32}$').hasMatch(book.bookKey) &&
            book.bookKey == 'md5:${book.fileMd5}') {
          catalogueOnly[book.bookKey] = book.fileMd5!;
        }
      }
      if (cover != null) {
        final blob = await plan(cover, 'cover');
        coverShaByKey[book.bookKey] = blob.sha256;
        record = record.copyWith(
            coverPath: portable(book.coverPath, 'cover', blob.sha256));
        report.coverBlobsIngested++;
      } else if (!book.isDeleted && book.coverPath.isNotEmpty) {
        report.missingCoverFiles.add('${book.title} (${book.coverPath})');
      }
      if (file == null || cover == null) {
        final id = sha256.convert(utf8.encode(book.bookKey)).toString();
        record = record.copyWith(
          filePath: file == null
              ? portable(book.filePath, 'file', id)
              : record.filePath,
          coverPath: cover == null && book.coverPath.isNotEmpty
              ? portable(book.coverPath, 'cover', id)
              : record.coverPath,
        );
      }
      books[book.bookKey] = record;
    }
    for (final (kind, dir) in [('font', fontDir), ('bgimg', bgimgDir)]) {
      if (dir == null) continue;
      for (final f in dir.listSync(followLinks: false).whereType<File>()) {
        final name = p.basename(f.path);
        if (name.startsWith('.') || name.endsWith('.part')) continue;
        final blob = await plan(f, kind);
        assetRows.add((kind, name, blob.sha256));
        if (kind == 'font') {
          report.fontBlobsIngested++;
        } else {
          report.bgimgBlobsIngested++;
        }
      }
    }
    if (rawTexts.isNotEmpty) {
      report.warnings.add(
          '${rawTexts.length} TXT originals will be preserved and converted to EPUB for reading.');
    }
    if (report.missingBookFiles.isNotEmpty)
      report.warnings
          .add('Missing originals will not be available for download.');
    if (report.missingCoverFiles.isNotEmpty)
      report.warnings.add('Missing covers will not be restored.');
    report.fingerprint = sha256
        .convert(utf8.encode(jsonEncode([
          'legacy-v2',
          for (final name in files.keys.toList()..sort()) [name, files[name]],
          for (final s in snapshots) s.computeSemanticHash(),
          if (legacyDbFile != null)
            (await sha256.bind(legacyDbFile.openRead()).first).toString(),
          history.bundle(0),
          for (final e in modules.reading.entries) [e.key, e.value],
          preferencesByGroup,
          report.missingBookFiles,
          report.missingCoverFiles,
        ])))
        .toString();
    if (expectedFingerprint != null &&
        expectedFingerprint != report.fingerprint)
      report.errors.add('Source changed. Preview again.');
    if (db.getMeta('legacy_import') == report.fingerprint) {
      report.alreadyApplied = true;
      return report;
    }
    if (!_emptyTarget())
      report.errors.add(
          'Destination contains data. Use a fresh library for this one-time migration.');
    if (dryRun || report.errors.isNotEmpty) return report;
    final ingestedBlobs = <StoredBlob>[];
    for (final (file, expected) in media) {
      final copied = await blobStore.ingestLocalFile(file,
          kind: expected.kind, hardlink: hardlink);
      final actual = File(blobStore.absolutePath(copied.relPath));
      if (copied.sha256 != expected.sha256 ||
          (await sha256.bind(actual.openRead()).first).toString() !=
              expected.sha256) {
        throw const FormatException('File changed during import');
      }
      ingestedBlobs.add(copied);
    }

    for (final entry in rawTexts.entries) {
      final (original, name) = entry.value;
      final bytes =
          await File(blobStore.absolutePath(original.relPath)).readAsBytes();
      if (sha256.convert(bytes).toString() != original.sha256) {
        throw const FormatException('TXT changed during migration');
      }
      final epub =
          await convertBookText(bytes, name, Directory(blobStore.tmpRoot));
      try {
        final converted = await blobStore.ingestLocalFile(epub, kind: 'book');
        ingestedBlobs.add(converted);
        bookShaByKey[entry.key] = converted.sha256;
        books[entry.key] = books[entry.key]!.copyWith(
          filePath:
              portable('${converted.sha256}.epub', 'file', converted.sha256),
        );
      } finally {
        if (await epub.exists()) await epub.delete();
      }
    }

    // 5. Commit all imported records atomically into CloudDatabase.
    await db.writeTxn(() {
      if (db.getMeta('legacy_import') == report.fingerprint) {
        report.alreadyApplied = true;
        return;
      }
      if (!_emptyTarget())
        throw StateError('Destination changed during import');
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
      for (final entry in rawTexts.entries) {
        final (original, name) = entry.value;
        db.db.execute(
            'INSERT INTO book_sources(book_key,sha256,filename) VALUES(?,?,?)',
            [entry.key, original.sha256, name]);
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
      if (history.hasHistory) {
        db.putAiHistoryBundleInTxn(
            bundle: history.bundle(db.historyRevision, importing: true),
            sourceDevice: source);
      }
      for (final group in modules.reading.entries) {
        db.putReadingDataRecordsInTxn(
            kind: group.key,
            incomingRecords: {
              for (final e in group.value.entries) e.key: e.value.toJson(),
            },
            sourceDevice: source);
      }
      for (final entry in preferencesByGroup.entries) {
        db.upsertPreferenceInTxn(
          prefGroup: entry.key,
          payload: entry.value,
          hlc: db.nextServerHlc(nodeId: source),
          sourceDevice: source,
        );
      }
      if (catalogueOnly.isNotEmpty) {
        db.setMeta('catalogue_only', jsonEncode(catalogueOnly));
      }
      db.setMeta('legacy_import', report.fingerprint);
    });
    report.applied = !report.alreadyApplied;
    return report;
  }

  bool _emptyTarget() =>
      db.getMeta('legacy_import').isEmpty &&
      db.latestSeq == 0 &&
      [
        'books',
        'notes',
        'ai_sessions',
        'reading_data_items',
        'assets_registry'
      ].every((table) => db.db.select('SELECT 1 FROM $table LIMIT 1').isEmpty);

  Future<void> _mergeLegacySqliteReadOnly(
    File dbFile, {
    required Map<int, String> bookKeyById,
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
  }) async {
    if (['-wal', '-journal'].any((suffix) {
      final f = File('${dbFile.path}$suffix');
      return f.existsSync() && f.lengthSync() != 0;
    })) {
      report.errors
          .add('SQLite has pending writes. Use a consistent snapshot.');
      return;
    }
    final uri =
        dbFile.absolute.uri.replace(queryParameters: {'immutable': '1'});
    final legacy =
        sqlite3.open(uri.toString(), uri: true, mode: OpenMode.readOnly);
    try {
      final tableNames = {
        for (final r in legacy
            .select("SELECT name FROM sqlite_master WHERE type='table'"))
          r['name'] as String,
      };
      if (!tableNames.contains('tb_books') ||
          legacy.select('PRAGMA quick_check').single.values.first != 'ok')
        throw const FormatException();
      final seedClock = HlcClock(nodeId: '_legacy_db', nowMs: () => 1);
      final existingV2 = books.keys.toSet();

      // 1. Groups
      final groupKeyById = <int, String>{0: 'group:root'};
      if (tableNames.contains('tb_groups')) {
        final rawGroups = legacy.select('SELECT * FROM tb_groups');
        // Resolve parents iteratively
        final remaining = List<Row>.from(rawGroups);
        while (remaining.isNotEmpty) {
          final size = remaining.length;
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
          if (remaining.length == size) {
            report.errors.add('Orphan or circular folders');
            break;
          }
        }
      }

      // 2. Books
      if (tableNames.contains('tb_books')) {
        for (final r in legacy.select('SELECT * FROM tb_books')) {
          final id = (r['id'] as num).toInt();
          final filePath = r['file_path']?.toString() ?? '';
          final title = r['title']?.toString() ?? '';
          var fileMd5 =
              r.keys.contains('file_md5') ? r['file_md5']?.toString() : null;
          if (fileMd5 == null || fileMd5.trim().isEmpty) {
            final mediaFile = _resolveMediaFile(fileDir, filePath);
            if (mediaFile != null) {
              fileMd5 = (await md5.bind(mediaFile.openRead()).first).toString();
            }
          }
          final bKey = SyncKeyBuilder.bookKey(
            fileMd5: fileMd5,
            filePath: filePath,
            title: title,
          );
          bookKeyById[id] = bKey;

          if (!books.containsKey(bKey)) {
            final updateIso =
                r['update_time']?.toString() ?? '1970-01-01T00:00:00.001Z';
            final createIso = r['create_time']?.toString() ?? updateIso;
            final hlc =
                seedClock.seedFromDateTime(DateTime.tryParse(updateIso));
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
            if (hasSyncV2) {
              report.legacyExtraBooks++;
              report.extraBookKeys.add(bKey);
            }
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
        final sql = tableNames.contains('tb_thought_conflicts')
            ? 'SELECT n.*,c.versions AS conflict FROM tb_notes n LEFT JOIN tb_thought_conflicts c ON c.note_id=n.id AND c.book_id=n.book_id AND c.type=n.type'
            : 'SELECT * FROM tb_notes';
        for (final r in legacy.select(sql)) {
          final bookId = (r['book_id'] as num?)?.toInt();
          final bKey = bookId == null ? null : bookKeyById[bookId];
          if (bKey == null) {
            report.errors.add('Orphan note ${r["id"]}');
            continue;
          }
          final type = r['type']?.toString() ?? 'highlight';
          final cfi = r['cfi']?.toString() ?? '';
          final content = r['content']?.toString() ?? '';
          final createIso = r['create_time']?.toString();
          final updateIso = r['update_time']?.toString() ??
              createIso ??
              '1970-01-01T00:00:00.001Z';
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
            versions: r.keys.contains('conflict') && r['conflict'] != null
                ? ThoughtVersions.fromJson(jsonDecode(r['conflict'] as String))
                : r.keys.contains('excerpt_sources_json') &&
                        r['excerpt_sources_json'] != null
                    ? ThoughtVersions.initial(hlc, readerNote)
                        .withSources(r['excerpt_sources_json'] as String)
                    : null,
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

      // Never re-add a legacy aggregate for a v2 book, even if its time was cleared.
      if (tableNames.contains('tb_reading_time')) {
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
          if (bKey == null ||
              existingV2.contains(bKey) ||
              date == null ||
              date.isEmpty ||
              total <= 0) {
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

  static String _resolveSourceRoot(String rawDir) {
    final normalized = p.normalize(p.absolute(rawDir));
    if (Directory(p.join(normalized, 'sync_v2')).existsSync() ||
        File(p.join(normalized, 'database7.db')).existsSync() ||
        File(p.join(normalized, 'databases', 'app_database.db')).existsSync() ||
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
    if (base.isEmpty ||
        base == '.' ||
        base == '..' ||
        base == '/' ||
        Platform.isWindows && base.contains(':')) return null;
    final direct = File(p.join(dir.path, base));
    if (direct.existsSync()) return direct;
    return null;
  }
}
