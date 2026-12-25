import 'dart:io' as io;
import 'package:anx_reader/service/backup/backup_file_summary.dart';
import 'package:anx_reader/service/backup/local_translations.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:path/path.dart';
import 'package:anx_reader/utils/task_page.dart';
import 'package:flutter/material.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
// import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Database safe sync manager
/// Provides safe database download, validation and recovery mechanisms
class DatabaseSyncManager {
  static const String _tempDbPrefix = 'temp_database_';
  static const String _backupDbPrefix = 'backup_database_';
  static const int _maxBackupCount = 3;

  /// Safe database download
  ///
  /// Process:
  /// 1. Download to cache temp file
  /// 2. Validate database integrity
  /// 3. Backup current database
  /// 4. Atomic replace database
  /// 5. Validate replacement result
  static Future<DatabaseSyncResult> safeDownloadDatabase({
    required SyncClientBase client,
    required String remoteDbFileName,
    bool Function()? isCurrent,
    void Function(int received, int total)? onProgress,
  }) async {
    final databasesPath = await getAnxDataBasesPath();
    final cacheDir = AnxPlatform.isOhos
        ? '${await getAnxDataBasesPath()}/cache'
        : (await getAnxCacheDir()).path;
    final localDbPath = join(databasesPath, 'app_database.db');

    // Generate temp file name (use timestamp to ensure uniqueness)
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final tempDbName = '$_tempDbPrefix$timestamp.db';
    final tempDbPath = join(cacheDir, tempDbName);

    try {
      AnxLog.info('DatabaseSync: Starting safe database download');
      AnxLog.info('DatabaseSync: Remote file: $remoteDbFileName');
      AnxLog.info('DatabaseSync: Temp file: $tempDbPath');

      // Step 1: Download to temp file and capture the exact GET response metadata
      final transferMetadata = await client.downloadFile(
        'anx/$remoteDbFileName',
        tempDbPath,
        onProgress: onProgress,
      );

      AnxLog.info('DatabaseSync: Download completed, starting validation');

      // Step 2: Validate downloaded database
      final validationResult =
          await validateDatabaseFile(tempDbPath, detached: true);
      if (!validationResult.isValid) {
        await _cleanupTempFile(tempDbPath);
        return DatabaseSyncResult.failure(
          'Database validation failed: ${validationResult.error}',
          DatabaseSyncFailureType.validationFailed,
        );
      }

      AnxLog.info(
          'DatabaseSync: Validation passed, proceeding with atomic replacement');

      // Step 3: Backup current database to cache (if present)
      if (isCurrent?.call() == false) {
        throw StateError('WebDAV session changed');
      }
      final backupPath = await _createBackup(localDbPath);
      if (backupPath != null) {
        AnxLog.info('DatabaseSync: Created backup');
      }

      // Step 4 & 5: Stage on same volume, atomically swap, reopen & verify,
      // automatically rolling back on ANY copy/rename/reopen/validation failure.
      final replaceResult = await replaceDatabaseSafely(
        sourceDbPath: tempDbPath,
        localDbPath: localDbPath,
        isCurrent: isCurrent,
        remapLocalTranslations: true,
        backupPath: backupPath,
        requireNonEmptyBooks: true,
        transferMetadata: transferMetadata,
      );
      if (!replaceResult.isSuccess) {
        await _cleanupTempFile(tempDbPath);
        return replaceResult;
      }

      // Step 6: Cleanup and maintain backups
      await _cleanupOldBackups();
      await _cleanupTempFile(tempDbPath);

      AnxLog.info(
          'DatabaseSync: Safe database download completed successfully');
      return DatabaseSyncResult.success(
        'Database synchronized successfully',
        transferMetadata: transferMetadata,
      );
    } catch (e) {
      AnxLog.severe('DatabaseSync: Error during safe download: $e');
      await _cleanupTempFile(tempDbPath);

      return DatabaseSyncResult.failure(
        'Database sync failed: $e',
        DatabaseSyncFailureType.downloadFailed,
      );
    }
  }

  /// Validate database integrity.
  static Future<DatabaseValidationResult> validateDatabaseFile(
    String dbPath, {
    bool detached = false,
    bool requireNonEmptyBooks = true,
  }) async {
    try {
      // Check if file exists and is not empty
      final dbFile = io.File(dbPath);
      if (!dbFile.existsSync()) {
        return DatabaseValidationResult.invalid('Database file does not exist');
      }

      final fileSize = dbFile.lengthSync();
      if (fileSize < 1024) {
        // Database file should be at least 1KB
        return DatabaseValidationResult.invalid(
            'Database file too small: ${fileSize}B');
      }

      // First, ensure the database is converted from WAL mode to DELETE mode
      // This is necessary because downloaded databases may be in WAL mode
      // and SQLite can't open them properly without the WAL files
      if (detached && !AnxPlatform.isOhos) {
        await DBHelper.fixDatabaseHeader(dbPath);
      }

      // Initialize FFI for desktop / iOS platforms matching DBHelper.initDB()
      Database? db;
      try {
        if (AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS) {
          sqfliteFfiInit();
          db = await databaseFactoryFfi.openDatabase(
            dbPath,
            options: OpenDatabaseOptions(
              readOnly: true,
              singleInstance: false,
            ),
          );
        } else {
          // Android / macOS / OHOS
          db = await openDatabase(
            dbPath,
            readOnly: true,
            singleInstance: false,
          );
        }

        // Basic integrity check
        final integrityResult = await db.rawQuery('PRAGMA integrity_check');
        if (integrityResult.isEmpty ||
            integrityResult.first.values.first != 'ok') {
          return DatabaseValidationResult.invalid(
              'Database integrity check failed');
        }

        // Check if required tables exist
        final tables = await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND name IN ('tb_books', 'tb_themes', 'tb_styles','tb_notes','tb_reading_time')");

        if (tables.length < 5) {
          return DatabaseValidationResult.invalid('Missing required tables');
        }

        // Check if tb_books table is empty
        final bookCount =
            await db.rawQuery('SELECT COUNT(*) as count FROM tb_books');
        final count = bookCount.first['count'] as int;

        if (requireNonEmptyBooks && count == 0) {
          return DatabaseValidationResult.invalid('Books table is empty');
        }

        // Check database version
        final versionResult = await db.rawQuery('PRAGMA user_version');
        final dbVersion = versionResult.first.values.first as int;

        if (dbVersion > currentDbVersion) {
          return DatabaseValidationResult.invalid(
              'Database version ($dbVersion) is newer than current version ($currentDbVersion)');
        }

        AnxLog.info(
            'DatabaseSync: Validation passed - $count books found, version $dbVersion');
        return DatabaseValidationResult.valid();
      } finally {
        await db?.close();
      }
    } catch (e) {
      return DatabaseValidationResult.invalid('Database validation error: $e');
    }
  }

  static Future<RestoreDiff> compareBackup(Database live, String path,
      {bool full = false}) async {
    if (!await io.File(path).exists()) {
      throw const FormatException('Missing backup');
    }
    final before = await SqliteSnapshotCodec.extractRawSnapshot(live);
    final desktop =
        AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS;
    final db = desktop
        ? await databaseFactoryFfi.openDatabase(path,
            options: OpenDatabaseOptions(singleInstance: false, readOnly: true))
        : await openDatabase(path, singleInstance: false, readOnly: true);
    try {
      final files =
          full ? io.File(path).parent.parent : await getAnxDocumentDir();
      return RestoreDiff(
          before,
          await SqliteSnapshotCodec.extractRawSnapshot(db),
          await BackupFileSummary.read(db, files));
    } finally {
      await db.close();
    }
  }

  static Future<bool> confirmRestore(BuildContext owner, String path,
      {bool full = false}) async {
    if (!owner.mounted || !taskPageVisible(owner)) return false;
    final diff =
        await compareBackup(await DBHelper().database, path, full: full);
    if (!owner.mounted || !taskPageVisible(owner)) return false;
    return await showDialog<bool>(
            context: owner,
            animationStyle: MediaQuery.disableAnimationsOf(owner)
                ? AnimationStyle.noAnimation
                : null,
            builder: (context) {
              final t = L10n.of(context);
              return AlertDialog(
                  title: Text(t.confirmRestore),
                  scrollable: true,
                  content: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(full ? t.restoreFullWarning : t.restoreWarning),
                        if (!full) Text(t.backupDatabaseOnly),
                        const SizedBox(height: 12),
                        Text(diff.files.describe(t)),
                        const Divider(height: 24),
                        Text(t.restoreDiff(diff.books, diff.notes),
                            style: Theme.of(context).textTheme.titleSmall),
                        for (final group in [
                          (t.restoreOnlyLocal, diff.localOnly),
                          (t.restoreOnlyBackup, diff.backupOnly),
                          (t.restoreModified, diff.changed)
                        ])
                          if (group.$2.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Text(group.$1,
                                style: Theme.of(context).textTheme.labelLarge),
                            Text(group.$2.join(' · ')),
                          ]
                      ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(context, false),
                        child: Text(t.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(context, true),
                        child: Text(t.restore))
                  ]);
            }) ==
        true;
  }

  /// Older full backups may contain committed pages only in the WAL.
  /// Replay it on the detached copy, never against the source or live file.
  static Future<void> replayBackupWal(String source, String stage) async {
    final wal = io.File('$source-wal');
    if (!await wal.exists() || await wal.length() == 0) return;
    if (await wal.length() < 32) {
      throw const FormatException('Truncated backup WAL');
    }
    await wal.copy('$stage-wal');
    final desktop =
        AnxPlatform.isWindows || AnxPlatform.isLinux || AnxPlatform.isIOS;
    try {
      final db = desktop
          ? await databaseFactoryFfi.openDatabase(stage,
              options: OpenDatabaseOptions(singleInstance: false))
          : await openDatabase(stage, singleInstance: false);
      try {
        final status =
            (await db.rawQuery('PRAGMA wal_checkpoint(TRUNCATE)')).single;
        if (status.values.any((v) => v != 0)) {
          throw StateError('Cannot checkpoint backup WAL');
        }
      } finally {
        await db.close();
      }
      checkClosedDatabase(stage);
    } finally {
      await DBHelper.cleanupWalFiles(stage);
    }
  }

  static void checkClosedDatabase(String path) {
    for (final suffix in ['-wal', '-journal']) {
      final pending = io.File(path + suffix);
      if (pending.existsSync() && pending.lengthSync() > 0) {
        throw StateError('Uncheckpointed database, refusing to replace it');
      }
    }
  }

  /// Stage [sourceDbPath] onto the same volume as [localDbPath], validate it,
  /// atomically swap via rename, reopen DB, and automatically roll back to the
  /// previous DB if ANY step (staging copy, rename, reopen, validation) fails.
  static Future<DatabaseSyncResult> replaceDatabaseSafely({
    required String sourceDbPath,
    required String localDbPath,
    bool remapLocalTranslations = false,
    bool Function()? isCurrent,
    String? backupPath,
    bool requireNonEmptyBooks = true,
    RemoteTransferMetadata? transferMetadata,
    Future<void> Function()? closeDatabase,
    Future<void> Function()? openDatabaseFn,
    Future<void> Function(String from, String to)? copyToStaging,
    Future<DatabaseValidationResult> Function(String path)? validateFn,
  }) async {
    final closeDb = closeDatabase ?? () => DBHelper.close();
    final openDb = openDatabaseFn ??
        () async {
          await DBHelper().initDB();
        };
    final validator = validateFn ??
        (String p) => validateDatabaseFile(
              p,
              requireNonEmptyBooks: requireNonEmptyBooks,
              detached: p != localDbPath,
            );
    final stageCopy = copyToStaging ??
        (String from, String to) async {
          await io.File(from).copy(to);
        };

    final token = DateTime.now().microsecondsSinceEpoch;
    final stagingPath = '$localDbPath.staging.$token';
    final prevPath = '$localDbPath.prev.$token';

    // Stage on the same filesystem BEFORE closing or touching localDbPath.
    try {
      final parentDir = io.File(localDbPath).parent;
      if (!parentDir.existsSync()) {
        parentDir.createSync(recursive: true);
      }
      await stageCopy(sourceDbPath, stagingPath);
      await replayBackupWal(sourceDbPath, stagingPath);
      final stagedValidation = await validator(stagingPath);
      if (!stagedValidation.isValid) {
        await _cleanupTempFile(stagingPath);
        return DatabaseSyncResult.failure(
          'Staged database validation failed: ${stagedValidation.error}',
          DatabaseSyncFailureType.validationFailed,
        );
      }
    } catch (e) {
      await _cleanupTempFile(stagingPath);
      return DatabaseSyncResult.failure(
        'Failed to stage database snapshot: $e',
        DatabaseSyncFailureType.replacementFailed,
      );
    }

    bool installed = false;
    bool movedLiveToPrev = false;
    bool dbClosed = false;
    LocalTranslations? translations;
    try {
      if (isCurrent?.call() == false) {
        throw StateError('WebDAV session changed');
      }
      if (remapLocalTranslations) {
        translations =
            await LocalTranslations.capture(await DBHelper().database);
      }
      await closeDb();
      dbClosed = true;
      checkClosedDatabase(localDbPath);
      await DBHelper.cleanupWalFiles(localDbPath);

      await translations?.detach();
      if (isCurrent?.call() == false) {
        throw StateError('WebDAV session changed');
      }
      final liveFile = io.File(localDbPath);
      if (liveFile.existsSync()) {
        await liveFile.rename(prevPath);
        movedLiveToPrev = true;
      }

      await io.File(stagingPath).rename(localDbPath);
      installed = true;
      await openDb();

      final finalValidation = await validator(localDbPath);
      if (!finalValidation.isValid) {
        throw StateError(
          'Final validation failed: ${finalValidation.error}',
        );
      }

      await translations?.remap(await DBHelper().database);
      if (isCurrent?.call() == false) {
        throw StateError('WebDAV session changed');
      }
      await _cleanupTempFile(prevPath);
      return DatabaseSyncResult.success(
        'Database replaced successfully',
        transferMetadata: transferMetadata,
      );
    } catch (e, s) {
      AnxLog.severe(
        'DatabaseSync: Replacement/reopen failed ($e), rolling back...\n$s',
      );
      var recovered = !movedLiveToPrev && !installed;
      try {
        if (installed) {
          await closeDb();
          await DBHelper.cleanupWalFiles(localDbPath);
          final live = io.File(localDbPath);
          if (live.existsSync()) await live.delete();
        }
        if (movedLiveToPrev) {
          await io.File(prevPath).rename(localDbPath);
          recovered = true;
        } else if (installed &&
            backupPath != null &&
            io.File(backupPath).existsSync()) {
          await io.File(backupPath).copy(localDbPath);
          recovered = true;
        }
        if (dbClosed && recovered) {
          await openDb();
          await translations?.undo();
        }
      } catch (rollbackErr) {
        recovered = false;
        AnxLog.severe(
            'DatabaseSync: rollback failed (${rollbackErr.runtimeType})');
      } finally {
        await _cleanupTempFile(stagingPath);
      }

      return DatabaseSyncResult.failure(
        recovered
            ? 'Database replacement failed, previous database retained'
            : 'Database replacement failed, verify local backup before retrying',
        DatabaseSyncFailureType.replacementFailed,
      );
    }
  }

  static Future<void> retainBeforeRestore() async {
    await _createBackup(join(await getAnxDataBasesPath(), 'app_database.db'));
  }

  /// Create database backup
  static Future<String?> _createBackup(String localDbPath) async {
    final localFile = io.File(localDbPath);
    if (!localFile.existsSync()) {
      return null;
    }
    final cacheDir = await getAnxCacheDir();
    final timestamp = DateTime.now().toIso8601String().replaceAll(':', '-');
    final backupName = '$_backupDbPrefix$timestamp.db';
    final backupPath = join(cacheDir.path, backupName);

    // The original must remain open and readable even if staging fails.
    final snapshot = await DBHelper.prepareUploadSnapshot();
    try {
      await io.File(snapshot).rename(backupPath);
    } finally {
      if (await io.File(snapshot).exists()) await io.File(snapshot).delete();
    }
    return backupPath;
  }

  /// Cleanup temp file
  static Future<void> _cleanupTempFile(String tempDbPath) async {
    try {
      final tempFile = io.File(tempDbPath);
      if (tempFile.existsSync()) {
        await tempFile.delete();
        AnxLog.info('DatabaseSync: Cleaned up temp file: $tempDbPath');
      }
    } catch (e) {
      AnxLog.warning('DatabaseSync: Failed to cleanup temp file: $e');
    }
  }

  // Keep each database and its SQLite sidecars as one recovery point.
  static Future<List<io.File>> _backupFiles() async {
    final cache = await getAnxCacheDir();
    return cache
        .listSync(followLinks: false)
        .whereType<io.File>()
        .where((file) {
      final name = basename(file.path);
      return name.startsWith(_backupDbPrefix) && name.endsWith('.db');
    }).toList();
  }

  /// Cleanup expired backup files
  static Future<void> _cleanupOldBackups() async {
    try {
      final backupFiles = await _backupFiles();

      // Sort by modification time, keep the latest ones
      backupFiles
          .sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));

      if (backupFiles.length > _maxBackupCount) {
        final filesToDelete = backupFiles.skip(_maxBackupCount);
        for (final file in filesToDelete) {
          await file.delete();
          await DBHelper.cleanupWalFiles(file.path);
          AnxLog.info('DatabaseSync: Cleaned up old backup: ${file.path}');
        }
      }
    } catch (e) {
      AnxLog.warning('DatabaseSync: Failed to cleanup old backups: $e');
    }
  }

  /// Show sync error dialog
  static Future<void> showSyncErrorDialog(DatabaseSyncResult result) async {
    final context = navigatorKey.currentContext;
    if (context == null) return;
    String title;
    String content;

    switch (result.failureType) {
      case DatabaseSyncFailureType.downloadFailed:
        title = L10n.of(context).downloadFailed;
        content = L10n.of(context).downloadFailedContent;
        break;
      case DatabaseSyncFailureType.validationFailed:
        title = L10n.of(context).syncValidationFailed;
        content = L10n.of(context).syncValidationFailedContent;
        break;
      case DatabaseSyncFailureType.replacementFailed:
        title = L10n.of(context).replacementFailed;
        content = L10n.of(context).replacementFailedContent;
        break;
      default:
        title = L10n.of(context).syncUnknownError;
        content = result.message;
    }

    await showDialog<void>(
      context: context,
      animationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : null,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Row(
          children: [
            const Icon(Icons.error, color: Colors.red),
            const SizedBox(width: 8),
            Expanded(child: Text(title)),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(content),
            const SizedBox(height: 12),
            Text(
              'Details: ${result.message}',
              style: const TextStyle(fontSize: 12, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }

  /// Get available backup files
  static Future<List<String>> getAvailableBackups() async {
    try {
      final backupFiles =
          (await _backupFiles()).map((file) => file.path).toList();

      backupFiles.sort((a, b) => b.compareTo(a));
      return backupFiles;
    } catch (e) {
      AnxLog.warning('DatabaseSync: Failed to get available backups: $e');
      rethrow;
    }
  }
}

/// Database validation result
class DatabaseValidationResult {
  final bool isValid;
  final String? error;

  const DatabaseValidationResult._(this.isValid, this.error);

  factory DatabaseValidationResult.valid() =>
      const DatabaseValidationResult._(true, null);
  factory DatabaseValidationResult.invalid(String error) =>
      DatabaseValidationResult._(false, error);
}

/// Database sync result
class DatabaseSyncResult {
  final bool isSuccess;
  final String message;
  final DatabaseSyncFailureType? failureType;
  final RemoteTransferMetadata? transferMetadata;

  const DatabaseSyncResult._(
    this.isSuccess,
    this.message,
    this.failureType, {
    this.transferMetadata,
  });

  factory DatabaseSyncResult.success(
    String message, {
    RemoteTransferMetadata? transferMetadata,
  }) =>
      DatabaseSyncResult._(
        true,
        message,
        null,
        transferMetadata: transferMetadata,
      );

  factory DatabaseSyncResult.failure(
          String message, DatabaseSyncFailureType type) =>
      DatabaseSyncResult._(false, message, type);
}

///  Database sync failure types
enum DatabaseSyncFailureType {
  downloadFailed,
  validationFailed,
  replacementFailed,
}

class RestoreDiff {
  final BackupFileSummary files;

  RestoreDiff(RawSqliteSnapshot live, RawSqliteSnapshot backup, this.files) {
    final a = {
      for (final b in live.books.values)
        if (!b.isDeleted) b.bookKey: b.title
    };
    final b = {
      for (final item in backup.books.values)
        if (!item.isDeleted) item.bookKey: item.title
    };
    final an = {
      for (final n in live.notes.values)
        if (a.containsKey(n.bookKey)) n.noteKey: n
    };
    final bn = {
      for (final n in backup.notes.values)
        if (b.containsKey(n.bookKey)) n.noteKey: n
    };
    books = '${a.length} → ${b.length}';
    notes = '${an.length} → ${bn.length}';
    localOnly = [
      for (final key in a.keys)
        if (!b.containsKey(key)) a[key]!
    ];
    backupOnly = [
      for (final key in b.keys)
        if (!a.containsKey(key)) b[key]!
    ];
    final affected = <String>{};
    for (final key in {...an.keys, ...bn.keys}) {
      final x = an[key], y = bn[key];
      if (x != null &&
          y != null &&
          x.readerNoteEquals(y) &&
          x.styleEquals(y) &&
          x.referenceJson == y.referenceJson &&
          x.conflict == y.conflict) {
        continue;
      }
      final book = (x ?? y!).bookKey;
      if (a.containsKey(book) && b.containsKey(book)) affected.add(book);
    }
    changed = [for (final key in affected) a[key]!];
  }
  late final String books, notes;
  late final List<String> localOnly, backupOnly, changed;
}
