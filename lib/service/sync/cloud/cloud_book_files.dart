import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'cloud_sync_client.dart';
import 'cloud_sync_engine.dart';
import 'library_workspace.dart';

class ReleaseResult {
  const ReleaseResult(this.count, this.bytes, this.kept,
      {this.interrupted = false, this.cancelled = false});
  final int count, bytes, kept;
  final bool interrupted, cancelled;
}

/// Both a single release and bulk cleanup go through the same checks. Only
/// the former can ask the user to upload a missing original.
class CloudBookFiles {
  CloudBookFiles(this.session, this.db, this.store, this.root);
  final SyncFileSession session;
  final Database db;
  final SyncMetaStore store;
  final String root;

  static String _key(Book book) => SyncKeyBuilder.bookKey(
      fileMd5: book.md5, filePath: book.filePath, title: book.title);

  File _original(Book book) {
    final path = syncFilePath(book.filePath, 'file');
    final file = File(p.join(root, path));
    if (FileSystemEntity.isLinkSync(file.parent.path) ||
        FileSystemEntity.isLinkSync(file.path)) {
      throw const FileSystemException('Linked original');
    }
    return file;
  }

  Future<void> _checkRow(DatabaseExecutor tx, Book book) async {
    session.check();
    final rows = await tx.query('tb_books',
        where: 'id=? AND is_deleted=0', whereArgs: [book.id]);
    if (rows.length != 1 ||
        rows.single['file_path'] != book.filePath ||
        rows.single['file_md5'] != book.md5) {
      throw StateError('Book changed');
    }
    final shared = await tx.rawQuery(
        "SELECT id FROM tb_books WHERE id<>? AND replace(file_path,char(92),'/')=? COLLATE NOCASE LIMIT 1",
        [book.id, syncFilePath(book.filePath, 'file')]);
    if (shared.isNotEmpty) throw const FileSystemException('Shared file path');
    session.check();
  }

  Future<void> _checkLibrary() async {
    session.check();
    final expected = CloudSyncClient.computeAccountScope(session.client.config);
    final binding = await db.query('anx_cloud_binding');
    if (expected == null ||
        expected != LibraryWorkspace.scope ||
        (store.accountScope != null && store.accountScope != expected) ||
        binding.length != 1 ||
        binding.single['scope'] != expected) {
      throw StateError('Different library');
    }
    session.check();
  }

  /// Only the open library can be cleaned. Never use a token from a new
  /// generation to garbage collect a previous generation.
  Future<ReleaseResult> cleanVerified(
      {required bool allowComics,
      bool Function()? cancelled,
      Future<void> Function(Book)? afterRelease}) async {
    await _checkLibrary();
    final rows = await db.query('tb_books', where: 'is_deleted=0');
    var count = 0, bytes = 0, kept = 0;
    for (final row in rows) {
      if (cancelled?.call() == true)
        return ReleaseResult(count, bytes, kept, cancelled: true);
      final book = Book.fromDb(row);
      try {
        if (!await _original(book).exists()) continue;
        if (!allowComics && book.isComic) {
          kept++;
          continue;
        }
        final size = await _release(book, cancelled: cancelled);
        if (size == 0 && cancelled?.call() == true) {
          return ReleaseResult(count, bytes, kept, cancelled: true);
        }
        if (size == 0) {
          kept++;
        } else {
          count++;
          bytes += size;
          await afterRelease?.call(book);
        }
      } on FormatException {
        kept++;
      } on FileSystemException {
        kept++;
      } on Object {
        return ReleaseResult(count, bytes, kept, interrupted: true);
      }
    }
    return ReleaseResult(count, bytes, kept);
  }

  Future<int> release(
    Book book, {
    Future<bool> Function(int bytes, String destination)? confirmUpload,
    void Function(int, int)? onProgress,
  }) async {
    await _checkLibrary();
    return _release(book, confirmUpload: confirmUpload, onProgress: onProgress);
  }

  Future<int> _release(
    Book book, {
    bool Function()? cancelled,
    Future<bool> Function(int bytes, String destination)? confirmUpload,
    void Function(int, int)? onProgress,
  }) async {
    final client = session.client;
    final file = _original(book);
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file || stat.size < 1) {
      throw const FileSystemException('No local file to verify');
    }
    await _checkRow(db, book);
    final digest = await session.verifyCopy(book, file);
    if (digest == null) throw const FormatException('Unknown edition');
    final key = _key(book);
    session.check();
    if (cancelled?.call() == true) return 0;
    if (!await client.verifyBookCopy(key, digest)) {
      if (confirmUpload == null) return 0;
      // Do not upload if the book is gone, has a different edition, or
      // has not yet been registered in this cloud library.
      final remote = await client.lookupBook(key);
      if (remote == null ||
          remote.record.isDeleted ||
          remote.blob.hasFile && remote.blob.fileSha256 != digest ||
          !await matchesLibraryEdition(book, file)) return 0;
      session.check();
      if (!await confirmUpload(stat.size, client.baseUrl)) return 0;
      await _checkRow(db, book);
      await client.uploadBlob(
          sha256Hex: digest,
          file: file,
          kind: 'book',
          bookKey: key,
          fileName: syncFileName(book.filePath),
          onProgress: onProgress);
      if (!await client.verifyBookCopy(key, digest)) {
        throw const FileSystemException('Cloud book verification failed');
      }
    }
    session.check();
    if (cancelled?.call() == true) return 0;
    await session.rememberCopy(book, digest);
    await store.rememberSharedBooks([key]);
    // Bulk cleanup never uploads. The bookshelf refreshes the directory once
    // afterwards. Avoid re-encoding a whole large library for every file.
    if (confirmUpload != null) {
      final blobs = await CloudSyncEngine.loadCachedBookBlobs(store);
      blobs[key] = CloudBookBlobInfo(
          bookKey: key,
          fileSha256: digest,
          coverSha256: blobs[key]?.coverSha256,
          fileSizeBytes: stat.size,
          format: blobs[key]?.format);
      await CloudSyncEngine.saveCachedBookBlobs(store, blobs);
    }
    if ((await sha256.bind(file.openRead()).first).toString() != digest) {
      throw const FileSystemException('Local file changed during verification');
    }
    return db.transaction((tx) async {
      await _checkRow(tx, book);
      if (cancelled?.call() == true) return 0;
      final current = _original(book).statSync();
      if (current.size != stat.size ||
          current.modified != stat.modified ||
          current.changed != stat.changed) {
        throw const FileSystemException('Local book changed');
      }
      file.deleteSync();
      return stat.size;
    });
  }

  // Check the edition and the still-live database row *before* publishing
  // a download. A late reply must not clobber a new import with the same name.
  Future<void> download(Book book,
      {void Function(int, int)? onProgress}) async {
    final file = _original(book);
    final key = _key(book);
    await _checkLibrary();
    await _checkRow(db, book);
    if (await file.exists()) {
      await session.verifyCopy(book, file);
      return;
    }
    final remote = await session.client.lookupBook(key);
    if (remote == null || remote.record.isDeleted || !remote.blob.hasFile) {
      throw const CloudFileMissing();
    }
    final dir = await file.parent.createTemp('.incoming-');
    try {
      final staged = File(p.join(dir.path, p.basename(file.path)));
      await session.client.downloadBlob(
          sha256Hex: remote.blob.fileSha256!,
          destPath: staged.path,
          onProgress: onProgress);
      await session.verifyCopy(book, staged);
      await store.rememberSharedBooks([key]);
      await db.transaction((tx) async {
        await _checkRow(tx, book);
        if (_original(book).existsSync())
          throw StateError('Local book already exists');
        staged.renameSync(file.path);
      });
    } finally {
      if (await dir.exists()) await dir.delete(recursive: true);
    }
  }
}
