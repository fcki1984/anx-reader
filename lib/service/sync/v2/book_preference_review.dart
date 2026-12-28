import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'sync_meta_store.dart';

enum BookReviewReason {
  waiting,
  unavailable,
  unknown,
  unverified,
  duplicate,
  deleted,
  unmatched,
}

/// A presentation lookup only. Matching a title or finding a file never
/// grants permission to apply settings. BookSettingsCodec verifies the bytes.
class BookPreferenceReview {
  const BookPreferenceReview(this.matches, [this.reason]);

  final List<Book> matches;
  final BookReviewReason? reason;

  static Future<Map<String, BookPreferenceReview>> lookup(
    Database db,
    SyncMetaStore store,
    Set<String> keys,
    Set<String> missing,
  ) async {
    final byKey = <String, List<Book>>{};
    // Bind full keys in small batches to stay under SQLite's parameter
    // limit on older Android builds. Keep deleted and duplicate rows visible.
    final list = keys.toList();
    for (var start = 0; start < list.length; start += 500) {
      final batch = list.skip(start).take(500).toList();
      final rows = await db.query('tb_books',
          where:
              "'md5:' || lower(trim(file_md5)) IN (${List.filled(batch.length, '?').join(',')})",
          whereArgs: batch);
      for (final row in rows) {
        final digest = row['file_md5'];
        if (digest is! String) continue;
        final key = 'md5:${digest.trim().toLowerCase()}';
        (byKey[key] ??= []).add(Book.fromDb(row));
      }
    }
    final blobs = await CloudSyncEngine.loadCachedBookBlobs(store);
    final result = <String, BookPreferenceReview>{};
    for (final key in keys) {
      final rows = byKey[key] ?? const <Book>[];
      final active = rows.where((b) => !b.isDeleted).toList();
      if (active.isEmpty) {
        result[key] = BookPreferenceReview(
            rows,
            rows.isEmpty
                ? BookReviewReason.unmatched
                : BookReviewReason.deleted);
      } else if (active.length > 1) {
        result[key] = BookPreferenceReview(active, BookReviewReason.duplicate);
      } else if (missing.contains(key)) {
        var reason = BookReviewReason.unverified;
        try {
          final relative = syncFilePath(active.single.filePath, 'file');
          if (relative.contains('\x00')) throw const FormatException();
          final path = getBasePath(relative);
          if (await FileSystemEntity.type(path, followLinks: false) ==
              FileSystemEntityType.notFound) {
            reason = switch (blobs[key]?.hasFile) {
              true => BookReviewReason.waiting,
              false => BookReviewReason.unavailable,
              null => BookReviewReason.unknown,
            };
          }
        } on FormatException {
          // A malformed path must not be used as a download destination.
        } on FileSystemException {
          // Unreadable originals are not a reason to redownload a book.
        }
        result[key] = BookPreferenceReview(active, reason);
      } else {
        result[key] = BookPreferenceReview(active);
      }
    }
    return result;
  }
}
