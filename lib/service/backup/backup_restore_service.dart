import 'dart:io';

import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

class BackupRestoreException implements Exception {
  const BackupRestoreException(this.message);
  final String message;

  @override
  String toString() => 'BackupRestoreException: $message';
}

typedef BackupCopyFileHook = void Function(File source, File destination);

/// Safely extracts [zipFilePath] into [destinationPath], rejecting Zip Slip
/// traversal entries (`..`, absolute paths, or entries escaping destination).
Future<void> extractZipSafely({
  required String zipFilePath,
  required String destinationPath,
}) async {
  final destDir = Directory(destinationPath);
  if (!await destDir.exists()) {
    await destDir.create(recursive: true);
  }
  final canonicalDest = p.canonicalize(destDir.path);

  final input = InputFileStream(zipFilePath);
  try {
    final archive = ZipDecoder().decodeStream(input);
    try {
      for (final file in archive) {
        final rawName = file.name.replaceAll('\\', '/');
        if (rawName.isEmpty || rawName.startsWith('/')) {
          throw BackupRestoreException(
            'Refusing unsafe zip entry path: ${file.name}',
          );
        }
        final targetPath = p.normalize(p.join(canonicalDest, rawName));
        if (targetPath != canonicalDest &&
            !p.isWithin(canonicalDest, targetPath)) {
          throw BackupRestoreException(
            'Refusing zip slip entry escaping destination: ${file.name}',
          );
        }

        if (file.isFile) {
          final outFile = File(targetPath);
          outFile.parent.createSync(recursive: true);
          final outStream = OutputFileStream(outFile.path);
          try {
            file.writeContent(outStream);
          } finally {
            outStream.closeSync();
          }
        } else {
          Directory(targetPath).createSync(recursive: true);
        }
      }
    } finally {
      archive.clearSync();
    }
  } finally {
    await input.close();
  }
}

/// Atomic, reversible backup restore engine.
///
/// Guarantees:
/// 1. Validates extracted backup + SQLite DB BEFORE touching any live folder.
/// 2. Copies files into same-volume staging directories FIRST so copy/disk-full
///    failures never destroy the existing library.
/// 3. Awaits DB close and strips stale WAL/SHM before rename-swapping live dirs.
/// 4. Awaits DB reopen + verification; on ANY error during swap or reopen,
///    rolls back every swapped directory to the original library and reopens it.
class BackupRestoreService {
  static const List<String> documentSubdirs = [
    'file',
    'cover',
    'font',
    'bgimg',
  ];

  static Future<void> restoreFromExtractedDir({
    required Directory extractedDir,
    required Directory documentsDir,
    required Directory databasesDir,
    required Future<void> Function() closeDatabase,
    required Future<void> Function() openAndVerifyDatabase,
    Future<DatabaseValidationResult> Function(String dbPath)? validateDatabase,
    Future<void> Function()? beforeSwap,
    Future<void> Function()? afterRollback,
    Future<void> Function(String extractedPath)? restorePrefs,
    BackupCopyFileHook? copyFile,
  }) async {
    final extractedDbDir = Directory(p.join(extractedDir.path, 'databases'));
    final extractedDbFile =
        File(p.join(extractedDbDir.path, 'app_database.db'));

    if (!extractedDbFile.existsSync()) {
      throw const BackupRestoreException(
        'Backup archive does not contain databases/app_database.db',
      );
    }

    // 1. Validate backup SQLite database before modifying any live state.
    final validator = validateDatabase ??
        (String dbPath) => DatabaseSyncManager.validateDatabaseFile(
              dbPath,
              requireNonEmptyBooks: false,
            );
    final validation = await validator(extractedDbFile.path);
    if (!validation.isValid) {
      throw BackupRestoreException(
        'Backup database validation failed: ${validation.error}',
      );
    }

    final runToken = DateTime.now().microsecondsSinceEpoch.toString();
    final copyFn = copyFile ?? _defaultCopyFile;

    // 2. Build same-volume staging specs for every directory present in backup.
    final specs = <_DirSwapSpec>[];
    if (!documentsDir.existsSync()) {
      documentsDir.createSync(recursive: true);
    }
    if (!databasesDir.parent.existsSync()) {
      databasesDir.parent.createSync(recursive: true);
    }

    for (final name in documentSubdirs) {
      final src = Directory(p.join(extractedDir.path, name));
      if (!src.existsSync()) continue;
      final target = Directory(p.join(documentsDir.path, name));
      specs.add(_DirSwapSpec(
        label: name,
        source: src,
        target: target,
        staging: Directory(
          p.join(documentsDir.path, '.anx_restore_stage_${runToken}_$name'),
        ),
        backup: Directory(
          p.join(documentsDir.path, '.anx_restore_bak_${runToken}_$name'),
        ),
        stripWalFiles: false,
      ));
    }

    specs.add(_DirSwapSpec(
      label: 'databases',
      source: extractedDbDir,
      target: databasesDir,
      staging: Directory(
        p.join(
          databasesDir.parent.path,
          '.anx_restore_stage_${runToken}_databases',
        ),
      ),
      backup: Directory(
        p.join(
          databasesDir.parent.path,
          '.anx_restore_bak_${runToken}_databases',
        ),
      ),
      stripWalFiles: true,
    ));

    // 3. Stage all files onto target volumes before touching live directories.
    try {
      for (final spec in specs) {
        _copyDirectoryRecursive(
          spec.source,
          spec.staging,
          copyFn,
          stripWalFiles: spec.stripWalFiles,
        );
      }
      final stagedDb = p.join(specs.last.staging.path, 'app_database.db');
      await DatabaseSyncManager.replayBackupWal(extractedDbFile.path, stagedDb);
      final staged = await validator(stagedDb);
      if (!staged.isValid) {
        throw BackupRestoreException('Invalid staged library: ${staged.error}');
      }
    } catch (e) {
      _cleanupDirectories(specs.map((s) => s.staging));
      rethrow;
    }

    // 4. Close live database, clean WAL/SHM, rename-swap all dirs, verify DB.
    final swapped = <_SwappedRecord>[];
    bool dbClosed = false;
    try {
      await closeDatabase();
      dbClosed = true;

      final liveDbPath = p.join(databasesDir.path, 'app_database.db');
      DatabaseSyncManager.checkClosedDatabase(liveDbPath);
      final targetMeta = File(p.join(databasesDir.path, 'sync_meta.db'));
      DatabaseSyncManager.checkClosedDatabase(targetMeta.path);
      if (targetMeta.existsSync()) {
        copyFn(
            targetMeta, File(p.join(specs.last.staging.path, 'sync_meta.db')));
      }

      // Invalidate id-based grants before a new database can become visible,
      // including when the app is interrupted immediately after the swap.
      await beforeSwap?.call();
      for (final spec in specs) {
        bool hadOriginal = false;
        if (spec.target.existsSync()) {
          spec.target.renameSync(spec.backup.path);
          hadOriginal = true;
        }
        try {
          spec.staging.renameSync(spec.target.path);
        } catch (_) {
          // Restore this single target immediately if moving staging in failed.
          if (hadOriginal &&
              spec.backup.existsSync() &&
              !spec.target.existsSync()) {
            spec.backup.renameSync(spec.target.path);
          }
          rethrow;
        }
        swapped.add(_SwappedRecord(spec: spec, hadOriginal: hadOriginal));
      }

      await openAndVerifyDatabase();
    } catch (e, s) {
      AnxLog.severe(
        'BackupRestoreService: restore failed during swap/open, rolling back: $e\n$s',
      );
      try {
        await closeDatabase();
      } catch (_) {}

      // Roll back in reverse order so the original library is restored intact.
      var rolledBack = true;
      for (final record in swapped.reversed) {
        try {
          if (record.spec.target.existsSync()) {
            record.spec.target.deleteSync(recursive: true);
          }
          if (record.hadOriginal) {
            record.spec.backup.renameSync(record.spec.target.path);
          }
        } catch (rollbackErr) {
          rolledBack = false;
          AnxLog.severe(
            'BackupRestoreService: rollback error for ${record.spec.label}: $rollbackErr',
          );
        }
      }

      _cleanupDirectories(specs.map((s) => s.staging));

      if (dbClosed) {
        try {
          await openAndVerifyDatabase();
          if (rolledBack) await afterRollback?.call();
        } catch (reopenErr) {
          AnxLog.severe(
            'BackupRestoreService: failed to reopen original DB after rollback: $reopenErr',
          );
        }
      }
      rethrow;
    }

    // 5. Swap & DB verification succeeded — restore preferences & remove backups.
    if (restorePrefs != null) {
      await restorePrefs(extractedDir.path);
    }
    _cleanupDirectories(specs.map((s) => s.backup));
    _cleanupDirectories(specs.map((s) => s.staging));
  }

  static void _defaultCopyFile(File source, File destination) {
    source.copySync(destination.path);
  }

  static void _copyDirectoryRecursive(
    Directory source,
    Directory destination,
    BackupCopyFileHook copyFn, {
    required bool stripWalFiles,
  }) {
    if (!source.existsSync()) return;
    if (destination.existsSync()) {
      destination.deleteSync(recursive: true);
    }
    destination.createSync(recursive: true);

    for (final entity in source.listSync(recursive: false)) {
      final baseName = p.basename(entity.path);
      if (stripWalFiles &&
          (baseName.startsWith('sync_meta.db') ||
              baseName.endsWith('-wal') ||
              baseName.endsWith('-shm'))) {
        continue;
      }
      final newPath = p.join(destination.path, baseName);
      if (entity is File) {
        copyFn(entity, File(newPath));
      } else if (entity is Directory) {
        _copyDirectoryRecursive(
          entity,
          Directory(newPath),
          copyFn,
          stripWalFiles: stripWalFiles,
        );
      }
    }
  }

  static void _cleanupDirectories(Iterable<Directory> dirs) {
    for (final dir in dirs) {
      try {
        if (dir.existsSync()) {
          dir.deleteSync(recursive: true);
        }
      } catch (_) {}
    }
  }
}

class _DirSwapSpec {
  const _DirSwapSpec({
    required this.label,
    required this.source,
    required this.target,
    required this.staging,
    required this.backup,
    required this.stripWalFiles,
  });

  final String label;
  final Directory source;
  final Directory target;
  final Directory staging;
  final Directory backup;
  final bool stripWalFiles;
}

class _SwappedRecord {
  const _SwappedRecord({
    required this.spec,
    required this.hadOriginal,
  });

  final _DirSwapSpec spec;
  final bool hadOriginal;
}
