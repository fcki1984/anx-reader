import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/bookshelf/folder_scope.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_sync_core/anx_sync_core.dart' show SyncBookRecord, FolderOrder;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

class DeletedBook {
  const DeletedBook(this.book, this.daysLeft, this.hasOriginal);
  final Book book;
  final int daysLeft;
  final bool hasOriginal;
}

class BookDeletionChanged implements Exception {
  const BookDeletionChanged();
}

/// Deleted rows retain their local IDs, notes, tags and reading times. The
/// device's files are never identified by a title or a basename alone.
class RecentlyDeleted {
  RecentlyDeleted(this.db, {String? root, DateTime Function()? now})
      : root = root ?? documentPath,
        now = now ?? DateTime.now;

  final Database db;
  final String root;
  final DateTime Function() now;
  static const retention = SyncBookRecord.retention;
  static const _folders = ['file', 'cover'];
  int get _time => now().millisecondsSinceEpoch;
  Directory get _trash => Directory(p.join(root, '.trash', 'library'));

  String _identity(Book book) {
    final digest = book.md5?.trim().toLowerCase();
    final key = digest?.isNotEmpty == true
        ? digest
        : [
            book.filePath.replaceAll('\\', '/'),
            book.createTime.toIso8601String()
          ];
    return '${book.id}-${sha256.convert(utf8.encode(jsonEncode(key)))}';
  }

  Directory _slot(Book book, int stamp) =>
      Directory(p.join(_trash.path, '$stamp-${_identity(book)}'));

  File? _live(Book book, String folder) {
    final path = folder == 'file' ? book.filePath : book.coverPath;
    try {
      final relative = syncFilePath(path, folder);
      return File(p.join(root, folder, syncFileName(relative)));
    } on FormatException {
      return null;
    }
  }

  bool _isFile(File? file) =>
      file != null &&
      FileSystemEntity.typeSync(file.path, followLinks: false) ==
          FileSystemEntityType.file &&
      file.lengthSync() > 0;

  Future<Book> _current(Transaction txn, Book expected) async {
    final rows =
        await txn.query('tb_books', where: 'id=?', whereArgs: [expected.id]);
    if (rows.isEmpty) throw const BookDeletionChanged();
    final book = Book.fromDb(rows.single);
    if (book.isDeleted != expected.isDeleted ||
        book.deletedAtMs != expected.deletedAtMs ||
        book.filePath != expected.filePath ||
        book.coverPath != expected.coverPath ||
        book.md5 != expected.md5 ||
        book.title != expected.title) {
      throw const BookDeletionChanged();
    }
    return book;
  }

  Future<bool> _shared(Transaction txn, Book book, String folder) async {
    final source = folder == 'file' ? book.filePath : book.coverPath;
    final rows = await txn.rawQuery(
        "SELECT id FROM tb_books WHERE id<>? AND is_deleted=0 AND "
        "replace(${folder}_path, char(92), '/') = ? COLLATE NOCASE LIMIT 1",
        [book.id, source.replaceAll('\\', '/')]);
    return rows.isNotEmpty;
  }

  // Staging is idempotent. If the process stops after a rename, the next
  // reconciliation resumes from that file without overwriting it. The marker
  // also prevents a later import from being mistaken for a missing original.
  Future<void> _stage(Transaction txn, Book book, int stamp) async {
    final dir = _slot(book, stamp);
    final done = File(p.join(dir.path, 'done'));
    if (done.existsSync()) return;
    await dir.create(recursive: true);
    for (final folder in _folders) {
      final source = _live(book, folder);
      final saved = File(p.join(dir.path, folder));
      if (!_isFile(source) || saved.existsSync()) continue;
      final shared = await _shared(txn, book, folder);
      if (folder == 'file') {
        if (book.md5?.isNotEmpty == true) {
          if (!await matchesLibraryEdition(book, source!)) continue;
        } else if (shared) {
          // A shared legacy name cannot identify which edition these bytes
          // belong to. Leave the live copy intact.
          continue;
        }
      }
      if (shared) {
        final scratch = await source!.copy('${saved.path}.part');
        await scratch.rename(saved.path);
      } else {
        await source!.rename(saved.path);
      }
    }
    await done.create();
  }

  Future<void> move(Book expected) async {
    if (expected.isDeleted) throw const BookDeletionChanged();
    await DBHelper.ensureBookDeletionColumn(db);
    final stamp = _time;
    try {
      await db.transaction((txn) async {
        final book = await _current(txn, expected);
        if (book.groupId > 0) await FolderScope.remember(txn, book.groupId);
        await _stage(txn, book, stamp);
        await txn.update('tb_books', {'is_deleted': 1, 'deleted_at_ms': stamp},
            where: 'id=?', whereArgs: [book.id]);
      });
    } catch (_) {
      // SQLite rollback left the original row active. Put its files back.
      await reconcile();
      rethrow;
    }
    SyncDirtyTracker.instance
        .markCoreDirty(bookId: expected.id, scheduleDebouncedSync: true);
  }

  Future<bool> hasEntries() async {
    final time = _time;
    return (await db.query('tb_books',
            columns: ['id'],
            where: 'is_deleted=1 AND deleted_at_ms>? AND deleted_at_ms<=?',
            whereArgs: [time - retention.inMilliseconds, time],
            limit: 1))
        .isNotEmpty;
  }

  Future<List<DeletedBook>> entries() async {
    final time = _time;
    final rows = await db.query('tb_books',
        where: 'is_deleted=1 AND deleted_at_ms>? AND deleted_at_ms<=?',
        whereArgs: [time - retention.inMilliseconds, time],
        orderBy: 'deleted_at_ms DESC, id DESC');
    return [for (final row in rows) _entry(Book.fromDb(row), time)];
  }

  DeletedBook _entry(Book book, int time) {
    final stamp = book.deletedAtMs!;
    final left = stamp + retention.inMilliseconds - time;
    return DeletedBook(book, (left / Duration.millisecondsPerDay).ceil(),
        _isFile(File(p.join(_slot(book, stamp).path, 'file'))));
  }

  Future<void> restore(DeletedBook entry, {bool allowMissing = false}) async {
    final book = entry.book;
    final stamp = book.deletedAtMs!;
    final moved = <File, File>{};
    try {
      await db.transaction((txn) async {
        final current = await _current(txn, book);
        final time = _time;
        if (!current.isDeleted ||
            stamp > time ||
            time - stamp >= retention.inMilliseconds ||
            (!allowMissing && !_entry(current, time).hasOriginal)) {
          throw const BookDeletionChanged();
        }
        await _recover(txn, current, _slot(current, stamp), moved: moved);
      });
    } catch (_) {
      // A late failure (for example a locked cover on Windows) must not
      // consume an original that SQLite still considers recoverable.
      for (final entry in moved.entries) {
        if (entry.key.existsSync() && !entry.value.existsSync()) {
          await entry.key.rename(entry.value.path);
        }
      }
      rethrow;
    }
    SyncDirtyTracker.instance
        .markCoreDirty(bookId: book.id, scheduleDebouncedSync: true);
    await _cleanup(_slot(book, stamp));
  }

  Future<void> _cleanup(Directory dir) async {
    try {
      if (dir.existsSync()) await dir.delete(recursive: true);
    } on FileSystemException catch (error) {
      // A failed cleanup does not undo a committed restoration. Retry at
      // the next shelf refresh.
      AnxLog.warning(
          'Cannot clean staged library files (${error.osError?.errorCode})');
    }
  }

  Future<void> _recover(Transaction txn, Book book, Directory dir,
      {Map<File, File>? moved}) async {
    final changes = <String, Object?>{'is_deleted': 0, 'deleted_at_ms': null};
    if (book.isDeleted && book.groupId > 0) {
      final rows = await txn.query('tb_groups',
          where: 'id=? AND is_deleted=0', whereArgs: [book.groupId]);
      if (rows.isEmpty || !FolderOrder.accepts(
          await FolderScope.owner(txn, book.groupId), FolderScope.of(book))) {
        changes['group_id'] = 0;
      }
    }
    for (final folder in _folders) {
      final saved = File(p.join(dir.path, folder));
      var target = _live(book, folder);
      if (target == null) continue;
      final available = _isFile(saved);
      if (!available && !book.isDeleted) continue;
      if (target.existsSync()) {
        // The name may have been reused while the book was in the bin.
        if (available && await _sameBytes(saved, target)) continue;
        if (!available && folder == 'cover') continue;
        if (!available && await matchesLibraryEdition(book, target)) continue;
        if (folder == 'file' && (book.md5?.trim().isEmpty ?? true)) {
          // Renaming a legacy path changes its Sync v2 key.
          throw const BookDeletionChanged();
        }
        final name =
            'restored-${p.basename(dir.path)}${p.extension(target.path)}';
        target = File(p.join(root, folder, name));
        if (target.existsSync()) throw const BookDeletionChanged();
        changes['${folder}_path'] = '$folder/$name';
      }
      if (available) {
        await target.parent.create(recursive: true);
        await saved.rename(target.path);
        moved?[target] = saved;
      }
    }
    await txn.update('tb_books', changes, where: 'id=?', whereArgs: [book.id]);
  }

  Future<bool> _sameBytes(File a, File b) async =>
      a.lengthSync() == b.lengthSync() &&
      await sha256.bind(a.openRead()).first ==
          await sha256.bind(b.openRead()).first;

  /// Run after metadata sync and at startup. The physical files for other
  /// devices are handled on those devices, including a restore received while
  /// this client was offline. Keep the deletion record for older devices.
  Future<void> reconcile({bool cloudReconciled = false}) async {
    await DBHelper.ensureBookDeletionColumn(db);
    final time = _time;
    final cut = time - retention.inMilliseconds;
    // A restoration made on another device before expiry can arrive weeks
    // later. Don't discard this device's only bytes before the first pull.
    final canExpire = cloudReconciled ||
        (await db.rawQuery(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='anx_cloud_binding'"))
            .isEmpty;
    final pending = <int>{};
    final saved = <String, (int, Directory)>{};
    if (_trash.existsSync()) {
      for (final dir
          in _trash.listSync(followLinks: false).whereType<Directory>()) {
        final match = RegExp(r'^(\d+)-(\d+-[a-f0-9]{64})$')
            .firstMatch(p.basename(dir.path));
        if (match == null) continue;
        final stamp = int.tryParse(match[1]!);
        if (stamp == null) continue;
        final key = match[2]!;
        if (stamp > (saved[key]?.$1 ?? 0)) {
          saved[key] = (stamp, dir);
        }
      }
    }
    await db.transaction((txn) async {
      final deleted = await txn.query('tb_books',
          where: 'is_deleted=1 AND deleted_at_ms>? AND deleted_at_ms<=?',
          whereArgs: [cut, time]);
      for (final row in deleted) {
        final book = Book.fromDb(row);
        pending.add(book.id);
        final current = _slot(book, book.deletedAtMs!);
        final previous = saved[_identity(book)]?.$2;
        // An offline peer may have missed both a restore and the next
        // deletion. Carry its still-valid copy forward once, never a later
        // same-name import. The only clock is the latest deletion record.
        if (previous != null &&
            previous.path != current.path &&
            !current.existsSync() &&
            previous.existsSync() &&
            File(p.join(previous.path, 'done')).existsSync()) {
          await previous.rename(current.path);
        }
        await _stage(txn, book, book.deletedAtMs!);
      }
    });
    for (final entry in saved.entries) {
      final id = int.tryParse(entry.key.split('-').first);
      if (id == null || pending.contains(id)) continue;
      final dir = entry.value.$2;
      final restored = await db.transaction((txn) async {
        final rows = await txn
            .query('tb_books', where: 'id=? AND is_deleted=0', whereArgs: [id]);
        if (rows.isEmpty || !dir.existsSync()) return false;
        final book = Book.fromDb(rows.single);
        if (_identity(book) != entry.key) return false;
        await _recover(txn, book, dir);
        return true;
      });
      if (restored || canExpire && entry.value.$1 <= cut) await _cleanup(dir);
    }
  }
}
