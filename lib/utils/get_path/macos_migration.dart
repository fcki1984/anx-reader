import 'dart:io';

import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Callback for migration progress updates
typedef MigrationProgressCallback = void Function(
    String currentItem, int progress, int total);

typedef MigrationCopyFileHook = Future<void> Function(
    File source, File destination);

const String macosMigrationCompleteMarker = '.anx_migration_complete';
const String macosMigrationStagingDirName = '.anx_migration_staging';
const List<String> macosMigrationDataFolders = [
  'file',
  'cover',
  'font',
  'bgimg',
  'databases',
];

/// Result of migration check
class MigrationCheckResult {
  final bool needsMigration;
  final String? oldPath;
  final String? newPath;

  MigrationCheckResult({
    required this.needsMigration,
    this.oldPath,
    this.newPath,
  });
}

/// Checks if macOS data migration is needed.
Future<MigrationCheckResult> checkMigrationNeeded() async {
  if (!AnxPlatform.isMacOS) {
    return MigrationCheckResult(needsMigration: false);
  }

  try {
    final oldPath = (await getApplicationDocumentsDirectory()).path;
    final newPath = (await getApplicationSupportDirectory()).path;
    return checkMigrationNeededForPaths(oldPath: oldPath, newPath: newPath);
  } catch (e) {
    AnxLog.severe('Migration check failed: $e');
    return MigrationCheckResult(needsMigration: false);
  }
}

/// Pure path-based check so macOS migration state transitions can be tested
/// deterministically on any host OS.
MigrationCheckResult checkMigrationNeededForPaths({
  required String oldPath,
  required String newPath,
}) {
  bool oldHasData = false;
  for (final folder in macosMigrationDataFolders) {
    final oldDir = Directory(p.join(oldPath, folder));
    if (oldDir.existsSync() && oldDir.listSync().isNotEmpty) {
      oldHasData = true;
      break;
    }
  }

  final oldLogFile = File(p.join(oldPath, 'anx_reader.log'));
  if (oldLogFile.existsSync()) {
    oldHasData = true;
  }

  if (!oldHasData) {
    return MigrationCheckResult(needsMigration: false);
  }

  // Completed migrations write an explicit marker file only after all folders
  // and SQLite verification have succeeded.
  final markerFile = File(p.join(newPath, macosMigrationCompleteMarker));
  if (markerFile.existsSync()) {
    AnxLog.info('Migration: completion marker exists, skipping migration');
    return MigrationCheckResult(needsMigration: false);
  }

  // Backward compatibility for users migrated by older builds (or with an
  // already-populated Application Support DB): only treat newPath as already
  // migrated when either oldPath had no DB, or newPath already contains a
  // non-empty app_database.db. A partially copied newPath (e.g. file/ copied
  // but databases/app_database.db missing) MUST NOT skip migration!
  final oldDbFile = File(p.join(oldPath, 'databases', 'app_database.db'));
  final newDbFile = File(p.join(newPath, 'databases', 'app_database.db'));
  final newHasDb = newDbFile.existsSync() && newDbFile.lengthSync() >= 1024;

  if (oldDbFile.existsSync() && !newHasDb) {
    AnxLog.info(
      'Migration: old DB exists while new DB is missing/incomplete; migration required',
    );
    return MigrationCheckResult(
      needsMigration: true,
      oldPath: oldPath,
      newPath: newPath,
    );
  }

  if (newHasDb) {
    AnxLog.info(
      'Migration: new path already has a valid-sized database, skipping migration',
    );
    return MigrationCheckResult(needsMigration: false);
  }

  return MigrationCheckResult(
    needsMigration: true,
    oldPath: oldPath,
    newPath: newPath,
  );
}

/// Performs atomic, staging-verified data migration from Documents to
/// Application Support. Leaves [oldPath] untouched and cleans up any partial
/// state on failure so the app can safely continue using [oldPath].
Future<bool> performMigration({
  required String oldPath,
  required String newPath,
  MigrationProgressCallback? onProgress,
  MigrationCopyFileHook? copyFile,
  Future<DatabaseValidationResult> Function(String dbPath)? validateDatabase,
}) async {
  const int totalItems = 6; // 5 folders + 1 log file
  final copyFn = copyFile ?? _defaultCopyFile;
  final newRoot = Directory(newPath);
  if (!newRoot.existsSync()) {
    await newRoot.create(recursive: true);
  }

  final stagingDir = Directory(p.join(newPath, macosMigrationStagingDirName));
  final copiedFolders = <String>[];
  bool copiedLog = false;
  final runToken = DateTime.now().microsecondsSinceEpoch.toString();

  // Phase 1: Stage ALL folders & log into $newPath/.anx_migration_staging
  // before touching any final directory under $newPath.
  try {
    if (stagingDir.existsSync()) {
      await stagingDir.delete(recursive: true);
    }
    await stagingDir.create(recursive: true);

    for (int i = 0; i < macosMigrationDataFolders.length; i++) {
      final folder = macosMigrationDataFolders[i];
      onProgress?.call(folder, i + 1, totalItems);

      final oldDir = Directory(p.join(oldPath, folder));
      if (!oldDir.existsSync()) {
        continue;
      }

      final stagedFolder = Directory(p.join(stagingDir.path, folder));
      await stagedFolder.create(recursive: true);
      await _copyDirectory(
        oldDir,
        stagedFolder,
        copyFn,
        stripWalFiles: folder == 'databases',
      );
      copiedFolders.add(folder);
      AnxLog.info('Migration: Staged $folder successfully');
    }

    onProgress?.call('anx_reader.log', 6, totalItems);
    final oldLogFile = File(p.join(oldPath, 'anx_reader.log'));
    if (oldLogFile.existsSync()) {
      await copyFn(
        oldLogFile,
        File(p.join(stagingDir.path, 'anx_reader.log')),
      );
      copiedLog = true;
      AnxLog.info('Migration: Staged log file successfully');
    }

    // Phase 2: Validate staged SQLite database (when source DB exists) BEFORE
    // promoting anything into final $newPath locations.
    final oldDbFile = File(p.join(oldPath, 'databases', 'app_database.db'));
    if (oldDbFile.existsSync()) {
      final stagedDbFile =
          File(p.join(stagingDir.path, 'databases', 'app_database.db'));
      if (!stagedDbFile.existsSync()) {
        throw StateError('Staged app_database.db missing after copy');
      }
      final validator = validateDatabase ??
          (String dbPath) => DatabaseSyncManager.validateDatabaseFile(
                dbPath,
                requireNonEmptyBooks: false,
              );
      final validation = await validator(stagedDbFile.path);
      if (!validation.isValid) {
        throw StateError(
          'Staged database validation failed: ${validation.error}',
        );
      }
    }
  } catch (e) {
    AnxLog.severe('Migration staging/validation failed: $e');
    await _safeDeleteDir(stagingDir);
    return false;
  }

  // Phase 3: Promote staged directories into final $newPath with rollback.
  final promoted = <_PromotedFolder>[];
  File? logBackup;
  bool promotedLog = false;
  try {
    for (final folder in copiedFolders) {
      final staged = Directory(p.join(stagingDir.path, folder));
      final target = Directory(p.join(newPath, folder));
      final backup =
          Directory(p.join(newPath, '.anx_migration_bak_${runToken}_$folder'));

      bool hadPrevious = false;
      if (target.existsSync()) {
        await target.rename(backup.path);
        hadPrevious = true;
      }
      try {
        await staged.rename(target.path);
      } catch (_) {
        if (hadPrevious && backup.existsSync() && !target.existsSync()) {
          await backup.rename(target.path);
        }
        rethrow;
      }
      promoted.add(_PromotedFolder(
        target: target,
        backup: backup,
        hadPrevious: hadPrevious,
      ));
    }

    if (copiedLog) {
      final stagedLog = File(p.join(stagingDir.path, 'anx_reader.log'));
      final targetLog = File(p.join(newPath, 'anx_reader.log'));
      if (targetLog.existsSync()) {
        logBackup = File(p.join(newPath, '.anx_migration_bak_${runToken}.log'));
        await targetLog.rename(logBackup.path);
      }
      await stagedLog.rename(targetLog.path);
      promotedLog = true;
    }

    // Write explicit completion marker before removing old data.
    final markerFile = File(p.join(newPath, macosMigrationCompleteMarker));
    await markerFile.writeAsString(
      DateTime.now().toIso8601String(),
      flush: true,
    );
  } catch (e) {
    AnxLog.severe('Migration promotion failed, rolling back target: $e');
    for (final item in promoted.reversed) {
      try {
        await _safeDeleteDir(item.target);
        if (item.hadPrevious && item.backup.existsSync()) {
          await item.backup.rename(item.target.path);
        }
      } catch (_) {}
    }
    if (promotedLog) {
      final targetLog = File(p.join(newPath, 'anx_reader.log'));
      try {
        if (targetLog.existsSync()) await targetLog.delete();
        if (logBackup != null && logBackup.existsSync()) {
          await logBackup.rename(targetLog.path);
        }
      } catch (_) {}
    }
    await _safeDeleteDir(stagingDir);
    return false;
  }

  // Phase 4: Promotion & marker succeeded — clean up staging, target backups,
  // and old source directories.
  await _safeDeleteDir(stagingDir);
  for (final item in promoted) {
    await _safeDeleteDir(item.backup);
  }
  if (logBackup != null && logBackup.existsSync()) {
    try {
      await logBackup.delete();
    } catch (_) {}
  }

  AnxLog.info('Migration: All data verified & promoted, cleaning old data...');
  for (final folder in copiedFolders) {
    await _safeDeleteDir(Directory(p.join(oldPath, folder)));
  }
  final oldLogFile = File(p.join(oldPath, 'anx_reader.log'));
  if (oldLogFile.existsSync()) {
    try {
      await oldLogFile.delete();
    } catch (_) {}
  }

  AnxLog.info('Migration: Completed successfully');
  return true;
}

Future<void> _defaultCopyFile(File source, File destination) async {
  await source.copy(destination.path);
}

Future<void> _safeDeleteDir(Directory dir) async {
  try {
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
  } catch (_) {}
}

/// Recursively copies a directory.
Future<void> _copyDirectory(
  Directory source,
  Directory destination,
  MigrationCopyFileHook copyFn, {
  required bool stripWalFiles,
}) async {
  await for (final entity in source.list(recursive: false)) {
    final name = p.basename(entity.path);
    if (stripWalFiles && (name.endsWith('-wal') || name.endsWith('-shm'))) {
      continue;
    }
    final newPath = p.join(destination.path, name);
    if (entity is File) {
      await copyFn(entity, File(newPath));
    } else if (entity is Directory) {
      final newDir = Directory(newPath);
      await newDir.create(recursive: true);
      await _copyDirectory(
        entity,
        newDir,
        copyFn,
        stripWalFiles: stripWalFiles,
      );
    }
  }
}

class _PromotedFolder {
  const _PromotedFolder({
    required this.target,
    required this.backup,
    required this.hadPrevious,
  });

  final Directory target;
  final Directory backup;
  final bool hadPrevious;
}
