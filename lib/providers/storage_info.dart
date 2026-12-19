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
      databaseSize: await calculatePathSize(await getAnxDataBasesDir()),
      booksSize: await calculatePathSize(getFileDir()),
      fontSize: await calculatePathSize(getFontDir()),
      cacheSize: cacheSize,
      clearableCacheSize: await calculateClearableCacheSize(cacheDir),
      logSize: await calsulateFileSize(await getLogFile()),
      coverSize: await calculatePathSize(getCoverDir()),
    );
  }

  Future<int?> clearCache() async {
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
        if (entity is! File || _isExcludedFromClearableSize(cacheDir, entity))
          continue;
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
    }
  }

  bool _isReadingCacheFile(Directory cacheDir, FileSystemEntity entity) {
    if (entity is! File) return false;
    final reading = p.join(cacheDir.path, ReadingCache.fileName);
    return entity.path == reading || entity.path.startsWith('$reading-');
  }

  bool _isExcludedFromClearableSize(
      Directory cacheDir, FileSystemEntity entity) {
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
      if (entity is File) {
        totalSize += await entity.length();
      }
    }

    return totalSize;
  }

  Future<int> calsulateFileSize(File file) async {
    return await file.length();
  }

  Future<List<File>> listBookFiles() async {
    final fileDir = getFileDir();
    if (!fileDir.existsSync()) {
      return [];
    }

    final files = <File>[];
    final entities = await fileDir.list(recursive: true).toList();
    for (var entity in entities) {
      if (entity is File) {
        files.add(entity);
      }
    }

    return files;
  }

  Future<List<File>> listFontFiles() async {
    final fontDir = getFontDir();
    if (!fontDir.existsSync()) {
      return [];
    }

    final files = <File>[];
    final entities = await fontDir.list(recursive: true).toList();
    for (var entity in entities) {
      if (entity is File) {
        files.add(entity);
      }
    }

    return files;
  }

  Future<List<File>> listCoverFiles() async {
    final coverDir = getCoverDir();
    if (!coverDir.existsSync()) {
      return [];
    }

    final files = <File>[];
    final entities = await coverDir.list(recursive: true).toList();
    for (var entity in entities) {
      if (entity is File) {
        files.add(entity);
      }
    }

    return files;
  }

  Future<void> deleteFile(File file) async {
    await file.delete();
    state = AsyncData(await build());
    ref.watch(fontListProvider.notifier).refresh();
  }
}
