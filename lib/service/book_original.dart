import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/comic/comic_archive.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

class OriginalChanged extends FormatException {
  const OriginalChanged() : super('Book or original changed during import');
}

// Only the actual original is interchangeable. A TXT source may share the
// book key of an EPUB generated with a different chapter layout.
bool needsBookOriginal(Book book, String extension) =>
    !book.isDeleted &&
    book.md5?.isNotEmpty == true &&
    extension != 'txt' &&
    p.extension(book.filePath).toLowerCase() == '.$extension' &&
    !File(book.fileFullPath).existsSync();

Future<String?> _cloudDigest(Book book, String scope) async {
  final store = SyncMetaStore(accountScope: scope);
  try {
    final blobs = await CloudSyncEngine.loadCachedBookBlobs(store);
    final key = SyncKeyBuilder.bookKey(
        fileMd5: book.md5, filePath: book.filePath, title: book.title);
    final blob = blobs[key];
    return blob != null && blob.hasFile ? blob.fileSha256 : null;
  } finally {
    await store.close();
  }
}

/// Publish a checked copy without rewriting metadata, notes or progress.
/// The same transaction guard is used by cloud downloads and space cleanup.
Future<void> restoreBookOriginal(Book book, File source, String extension,
    {bool Function()? syncBusy}) async {
  final path = syncFilePath(book.filePath, 'file');
  final target = File(book.fileFullPath);
  final scope = LibraryWorkspace.scope;
  if (!needsBookOriginal(book, extension) ||
      FileSystemEntity.isLinkSync(target.parent.path)) {
    throw const OriginalChanged();
  }
  await target.parent.create(recursive: true);
  final scratch = await target.parent.createTemp('.incoming-');
  try {
    final staged = await source.copy(p.join(scratch.path, syncFileName(path)));
    if (await staged.length() == 0 ||
        (await md5.bind(staged.openRead()).first).toString() !=
            book.md5!.toLowerCase()) {
      throw const OriginalChanged();
    }
    if (book.isComic) await ComicArchive.cover(staged.path);
    final remote = scope == null ? null : await _cloudDigest(book, scope);
    final released =
        scope == null ? null : SyncFileSession.releasedDigest(book, scope);
    if (released != null || remote != null) {
      final actual = (await sha256.bind(staged.openRead()).first).toString();
      if (released != null && actual != released ||
          remote != null && actual != remote) {
        throw const OriginalChanged();
      }
    }
    await bookDao.transaction((txn) async {
      final rows = await txn.query(BookDao.table,
          columns: ['id', 'file_path', 'file_md5', 'is_deleted'],
          where: "replace(file_path,char(92),'/') = ? COLLATE NOCASE",
          whereArgs: [path],
          limit: 2);
      if (rows.length != 1 ||
          rows.single['id'] != book.id ||
          rows.single['is_deleted'] != 0 ||
          rows.single['file_path'] != book.filePath ||
          rows.single['file_md5'] != book.md5 ||
          LibraryWorkspace.scope != scope ||
          syncBusy?.call() == true ||
          FileSystemEntity.isLinkSync(target.parent.path) ||
          FileSystemEntity.typeSync(target.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw const OriginalChanged();
      }
      staged.renameSync(target.path);
    });
    if (scope != null && remote == null) {
      SyncDirtyTracker.instance.markCoreDirty(bookId: book.id);
    }
  } finally {
    await scratch.delete(recursive: true);
  }
}
