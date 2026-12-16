import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:path/path.dart' as p;

/// A synchronized catalog entry without its file can be filled from the
/// user's own copy, even when WebDAV transfer of CBZs is disabled.
bool needsLocalComic(Book? book) =>
    book != null &&
    book.isComic &&
    !book.isDeleted &&
    !File(book.fileFullPath).existsSync();

Future<void> resetComicCover(Book book) async {
  final bytes = await ComicArchive.cover(book.fileFullPath);
  await _setCover(book, bytes);
  await bookDao.updateBook(book);
}

Future<void> _setCover(Book book, Uint8List bytes) async {
  final name = p.basenameWithoutExtension(book.filePath);
  final path = await trySaveCoverBytesToLocal(bytes, 'cover/$name');
  if (path == null)
    throw const FileSystemException('Failed to store CBZ cover');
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
  if (!book.isComic ||
      p.posix.dirname(book.filePath) != 'file' ||
      p.windows.basename(book.filePath) != p.posix.basename(book.filePath)) {
    throw const FormatException('Invalid comic library path');
  }
  final target = File(book.fileFullPath);
  await target.parent.create(recursive: true);
  if (!await target.exists()) {
    // Never stage a partial CBZ in the file folder scanned by WebDAV.
    final scratch = await target.parent.parent.createTemp('cbz-import-');
    final partial = File(p.join(scratch.path, 'partial.cbz'));
    try {
      await staged.copy(partial.path);
      await partial.rename(target.path);
    } finally {
      await scratch.delete(recursive: true);
    }
  }
  final replaceCover =
      book.coverPath.isEmpty || !await File(book.coverFullPath).exists();
  if (replaceCover) await _setCover(book, cover);
  if (existing == null || book.isDeleted || replaceCover) {
    book.isDeleted = false;
    book.id = await bookDao.insertBook(book);
  }
  if (!await FileSystemEntity.identical(staged.path, target.path)) {
    await staged.delete();
  }
  return book;
}
