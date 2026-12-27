import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:path/path.dart' as p;

/// A synchronized catalog entry without its file can be filled from the
/// user's own copy, even when cloud transfer of CBZs is disabled.
bool needsLocalComic(Book? book) =>
    book != null &&
    book.isComic &&
    !book.isDeleted &&
    !File(book.fileFullPath).existsSync();

Future<void> _setCover(Book book, Uint8List bytes) async {
  final name = p.basenameWithoutExtension(syncFileName(book.filePath));
  final path = await trySaveCoverBytesToLocal(bytes, 'cover/$name');
  if (path == null) {
    throw const FileSystemException('Failed to store CBZ cover');
  }
  book.coverPath = path;
}

Future<Book> importComic(File staged, String digest) async {
  final cover = await ComicArchive.cover(staged.path);
  final existing = await bookDao.getBookByMd5(digest);
  final now = DateTime.now();
  // Keep the path stable across devices. A missing file may already have
  // a title, progress, custom cover or series assignment on another device.
  final book = existing ??
      Book(
          id: -1,
          title: p.basenameWithoutExtension(staged.path),
          coverPath: '',
          filePath: 'file/$digest.cbz',
          lastReadPosition: '',
          readingPercentage: 0,
          author: '',
          isDeleted: false,
          rating: 0,
          md5: digest,
          createTime: now,
          updateTime: now);
  if (!book.isComic) {
    throw const FormatException('Invalid comic library path');
  }
  syncFilePath(book.filePath, 'file');
  final target = File(book.fileFullPath);
  await target.parent.create(recursive: true);
  final addingFile = !await target.exists();
  if (addingFile) {
    // Verify the actual copy. A file selected before the confirmation dialog
    // may have been replaced by another volume with the same name.
    final scratch = await target.parent.parent.createTemp('cbz-import-');
    final partial = File(p.join(scratch.path, 'partial.cbz'));
    try {
      await staged.copy(partial.path);
      if (!await matchesEditionDigest(digest, partial)) {
        throw const FormatException('CBZ changed during import');
      }
      await partial.rename(target.path);
    } finally {
      await scratch.delete(recursive: true);
    }
  }
  final previousCover = book.coverPath;
  final replaceCover =
      book.coverPath.isEmpty || !await File(book.coverFullPath).exists();
  if (replaceCover) await _setCover(book, cover);
  if (existing == null || book.isDeleted) {
    book.isDeleted = false;
    book.id = await bookDao.insertBook(book);
  } else if (replaceCover) {
    // Do not write old progress back over a change made during the copy.
    await bookDao.update(BookDao.table, {'cover_path': book.coverPath},
        changedBookId: book.id,
        where:
            "id = ? AND file_path = ? AND file_md5 = ? AND is_deleted = 0 AND COALESCE(cover_path, '') = ?",
        whereArgs: [book.id, book.filePath, digest, previousCover]);
  } else if (addingFile) {
    // A repaired original alone does not write SQLite. Include the book in
    // the next sync while leaving the device's comic transfer choice intact.
    SyncDirtyTracker.instance.markCoreDirty(bookId: book.id);
  }
  return book;
}
