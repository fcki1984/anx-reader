import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/database_sync_manager.dart';
import 'package:anx_reader/utils/get_path/book_storage.dart';
import 'package:anx_reader/utils/get_path/macos_migration.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

const _pendingKey = 'pendingStorageMove';

Future<String> getDefaultStoragePath() async =>
    (await getApplicationSupportDirectory()).path;

MigrationCheckResult? pendingStorageMove() {
  final paths = Prefs().prefs.getStringList(_pendingKey);
  if (paths == null || paths.length != 2) return null;
  return MigrationCheckResult(
      needsMigration: true, oldPath: paths.first, newPath: paths.last);
}

Future<bool> scheduleStorageMove(String source, String destination) =>
    Prefs().prefs.setStringList(_pendingKey, [source, destination]);

Future<bool> cancelStorageMove() => Prefs().prefs.remove(_pendingKey);

bool _managed(String name) =>
    macosMigrationDataFolders.contains(name) ||
    const {'.trash', 'anx_reader.log', 'ai_history_images', 'ai_history.json'}
        .contains(name) ||
    (name.startsWith('ai_history_review.') && name.endsWith('.json'));

typedef _Entry = ({FileSystemEntity entity, FileStat stat});
typedef MoveEstimate = ({int bytes, int? free});

Future<List<_Entry>> _inventory(String source) async {
  final entries = <_Entry>[];
  Future<void> add(FileSystemEntity entity) async {
    if (entity is Link) throw const FileSystemException('Linked storage');
    final stat = await entity.stat();
    if (stat.type != FileSystemEntityType.file &&
        stat.type != FileSystemEntityType.directory) {
      throw const FileSystemException('Unavailable source');
    }
    entries.add((entity: entity, stat: stat));
  }

  await for (final item in Directory(source).list(followLinks: false)) {
    if (!_managed(p.basename(item.path))) continue;
    await add(item);
    if (item is Directory) {
      await for (final child
          in item.list(recursive: true, followLinks: false)) {
        await add(child);
      }
    }
  }
  return entries;
}

bool _unrelated(String a, String b) =>
    !p.equals(a, b) && !p.isWithin(a, b) && !p.isWithin(b, a);

/// The default directory also holds device preferences and model downloads.
/// Never overwrite an existing library there, even when resetting to default.
Future<bool> storageTargetEmpty(
    String source, String destination, String defaultPath) async {
  final target = Directory(destination);
  if (!_unrelated(await Directory(source).resolveSymbolicLinks(),
      await target.resolveSymbolicLinks())) {
    return false;
  }
  final reset = p.equals(destination, defaultPath);
  await for (final item in target.list(followLinks: false)) {
    if (!reset || _managed(p.basename(item.path))) return false;
  }
  return true;
}

int _size(List<_Entry> entries) => entries.fold<int>(
    0, (sum, entry) => sum + (entry.entity is File ? entry.stat.size : 0));

Future<MoveEstimate> estimateStorageMove(
    String source, String destination) async {
  final probe = await Directory(destination).createTemp('.anx-check-');
  await probe.delete();
  final bytes = _size(await _inventory(source));
  return (bytes: bytes, free: await availableStorageBytes(destination));
}

Future<bool> _unchanged(_Entry entry) async {
  final now = await entry.entity.stat();
  return now.type == entry.stat.type &&
      now.size == entry.stat.size &&
      now.modified == entry.stat.modified;
}

/// Called before opening the database, log and sync queue on Windows.
/// A cancelled or interrupted copy can never promote the partial library.
Future<bool> performStorageMigration({
  required String sourcePath,
  required String destinationPath,
  MigrationProgressCallback? onProgress,
  Future<int?> Function(String) available = availableStorageBytes,
  String? defaultPath,
}) async {
  final prefs = Prefs().prefs;
  final previous = Prefs().customStoragePath;
  final copies = <FileSystemEntity>[];
  final List<_Entry> entries;
  try {
    final pending = pendingStorageMove();
    defaultPath ??= await getDefaultStoragePath();
    if (pending?.oldPath != sourcePath ||
        pending?.newPath != destinationPath ||
        !await cancelStorageMove() ||
        !p.equals(previous ?? defaultPath, sourcePath) ||
        !await storageTargetEmpty(sourcePath, destinationPath, defaultPath)) {
      return false;
    }
    entries = await _inventory(sourcePath);
    final free = await available(destinationPath);
    if (free != null && free < _size(entries)) return false;
    for (final (i, entry) in entries.indexed) {
      final item = entry.entity;
      final relative = p.relative(item.path, from: sourcePath);
      final output = p.join(destinationPath, relative);
      onProgress?.call(p.basename(relative), i + 1, entries.length);
      if (item is Directory) {
        if (await Directory(output).exists()) {
          throw const FileSystemException('Destination changed');
        }
        copies.add(await Directory(output).create());
      } else if (item is File) {
        final target = await File(output).create(exclusive: true);
        copies.add(target);
        await item.copy(output);
        if (await target.length() != entry.stat.size) {
          throw const FileSystemException('Incomplete copy');
        }
      }
    }
    final db = p.join(destinationPath, 'databases', 'app_database.db');
    final validation = await DatabaseSyncManager.validateDatabaseFile(db,
        requireNonEmptyBooks: false);
    if (!validation.isValid) throw const FormatException('Invalid library');
    for (final entry in entries) {
      if (!await _unchanged(entry)) {
        throw const FileSystemException('Source changed');
      }
    }
    // SharedPreferences also mutates its in-memory map on failed writes.
    // Restore the old value before startup can choose a library.
    try {
      final saved = p.equals(destinationPath, defaultPath)
          ? await prefs.remove('customStoragePath')
          : await prefs.setString('customStoragePath', destinationPath);
      if (!saved) throw const FileSystemException('Cannot save storage path');
    } catch (_) {
      if (previous == null) {
        await prefs.remove('customStoragePath');
      } else {
        await prefs.setString('customStoragePath', previous);
      }
      rethrow;
    }
  } catch (e) {
    AnxLog.warning('Storage migration failed (${e.runtimeType})');
    for (final item in copies.reversed) {
      try {
        await item.delete();
      } on FileSystemException {
        // Leave unrelated files and nonempty directories untouched.
      }
    }
    return false;
  }

  // Never recursively delete a folder. A concurrently created file belongs
  // to the other writer and was not part of this verified snapshot.
  for (final entry in entries.reversed) {
    try {
      if (entry.entity is Directory || await _unchanged(entry)) {
        await entry.entity.delete();
      }
    } on FileSystemException {
      AnxLog.warning('Storage migration retained an original');
    }
  }
  return true;
}
