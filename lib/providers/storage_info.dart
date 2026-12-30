import 'dart:io';

import 'package:anx_reader/models/storege_info_model.dart';
import 'package:anx_reader/providers/font_list.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/reading_cache.dart';
import 'package:path/path.dart' as p;
import 'package:anx_reader/utils/get_path/databases_path.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/get_path/log_file.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'storage_info.g.dart';

@riverpod
class StorageInfo extends _$StorageInfo {
  @override
  Future<StorageInfoModel> build() async {
    final cacheDir = await getAnxCacheDir();
    final cacheSize = await calculatePathSize(cacheDir, recursive: true);
    return StorageInfoModel(
      databaseSize:
          await calculatePathSize(await getAnxDataBasesDir(), recursive: true),
      books: await listStorageFiles(getFileDir()),
      fonts: await listStorageFiles(getFontDir()),
      cacheSize: cacheSize,
      clearableCacheSize: await calculateClearableCacheSize(cacheDir),
      logSize: await (await getLogFile()).length(),
      covers: await listStorageFiles(getCoverDir()),
    );
  }

  Future<int?>? _clearing;
  Future<int?>? get clearing => _clearing;

  Future<int?> clearCache() => _clearing ??= _clearCache();

  Future<int?> _clearCache() async {
    final link = ref.keepAlive();
    try {
      final cacheDir = await getAnxCacheDir();
      if (!cacheDir.existsSync()) {
        return 0;
      }

      final before = await calculateClearableCacheSize(cacheDir);
      // Import legacy conversations and their attached images before removing
      // cache files. On any migration error, leave the original cache intact.
      await AiHistoryStore.ensureMigrated();
      // Remove only files counted as temporary. Never recursively delete a
      // directory containing an old attachment, or follow a link out of cache.
      await for (final entity
          in cacheDir.list(recursive: true, followLinks: false)) {
        if (entity is! File || _isExcludedFromClearableSize(cacheDir, entity)) {
          continue;
        }
        try {
          await entity.delete();
        } on PathNotFoundException {
          // A temporary file may already have expired.
        }
      }

      state = AsyncData(await build());
      final after = await calculateClearableCacheSize(cacheDir);
      return before > after ? before - after : 0;
    } catch (e) {
      AnxLog.severe('StorageInfo clearCache error: $e');
      return null;
    } finally {
      _clearing = null;
      link.close();
    }
  }

  bool _isReadingCacheFile(Directory cacheDir, FileSystemEntity entity) {
    if (entity is! File) return false;
    final reading = p.join(cacheDir.path, ReadingCache.fileName);
    return entity.path == reading || entity.path.startsWith('$reading-');
  }

  bool _inAnotherLibrary(Directory dir, FileSystemEntity entity) =>
      p.isWithin(p.join(dir.path, 'anx-cloud'), entity.path) ||
      p.isWithin(p.join(dir.path, 'anx-online'), entity.path);

  bool _isExcludedFromClearableSize(
      Directory cacheDir, FileSystemEntity entity) {
    // The local library uses the old unprefixed cache root. It must not
    // clear the other workspaces nested below it.
    if (_inAnotherLibrary(cacheDir, entity)) return true;
    if (_isReadingCacheFile(cacheDir, entity)) return true;
    final legacyHistory = p.join(cacheDir.path, AiHistoryStore.historyFileName);
    final legacyImages =
        p.join(cacheDir.path, AiHistoryStore.imageCacheDirName);
    return entity.path == legacyHistory ||
        p.isWithin(legacyImages, entity.path);
  }

  Future<int> calculateClearableCacheSize(Directory dir) async {
    if (!dir.existsSync()) return 0;
    var total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File && !_isExcludedFromClearableSize(dir, entity)) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<int> calculatePathSize(Directory dir, {bool recursive = false}) async {
    if (!dir.existsSync()) {
      return 0;
    }

    int totalSize = 0;
    final entities =
        await dir.list(recursive: recursive, followLinks: false).toList();
    for (var entity in entities) {
      if (entity is File &&
          !_inAnotherLibrary(dir, entity)) {
        totalSize += await entity.length();
      }
    }

    return totalSize;
  }

  Future<void> deleteFile(File file) async {
    await file.delete();
    ref.invalidate(fontListProvider);
    ref.invalidateSelf();
  }
}

/// One asynchronous size lookup per file for both the totals and the list.
Future<List<StorageFile>> listStorageFiles(
  Directory dir, {
  Future<int> Function(File file)? length,
}) async {
  final files = <StorageFile>[];
  if (!await dir.exists()) return files;
  await for (final entity in dir.list(recursive: true, followLinks: false)) {
    if (entity is! File) continue;
    try {
      final bytes = await (length?.call(entity) ?? entity.length());
      files.add((file: entity, bytes: bytes));
    } on PathNotFoundException {
      // A file can disappear during a refresh.
    }
  }
  files.sort((a, b) {
    final bySize = b.bytes.compareTo(a.bytes);
    return bySize != 0 ? bySize : a.file.path.compareTo(b.file.path);
  });
  return files;
}
