import 'dart:io';

import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:anx_reader/service/sync/v2/sqlite_snapshot_codec.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

enum CopyStatus { available, sameTitle, duplicate, deleted, unavailable }

class BookCopyItem {
  const BookCopyItem(this.book, this.status, this.bytes, this.notes);
  final RawBookRow book;
  final CopyStatus status;
  final int bytes;
  final int notes;
  bool get available =>
      status == CopyStatus.available || status == CopyStatus.sameTitle;
}

class BookCopyResult {
  final copied = <String>[], skipped = <String>[], failed = <String>[];
}

/// A one-time snapshot. No local metadata, credentials or outbox are modified.
class LibraryCopy {
  LibraryCopy._(this._root, this._target, this._raw, this.items);
  final String _root;
  final String _target;
  final RawSqliteSnapshot _raw;
  final List<BookCopyItem> items;

  static File _file(String root, String path, String dir) {
    final file = File(p.join(root, syncFilePath(path, dir)));
    if (FileSystemEntity.isLinkSync(file.parent.path) ||
        FileSystemEntity.isLinkSync(file.path)) {
      throw const FormatException('Linked files cannot be copied.');
    }
    return file;
  }

  static Future<LibraryCopy> preview(
      Database db, String root, Map<String, dynamic> remote) async {
    final target = LibraryWorkspace.identity(remote);
    if (LibraryWorkspace.cloud ||
        target == null ||
        remote['copyCatalog'] is! List) {
      throw const FormatException('Missing local source or remote catalog');
    }
    if ((await db.rawQuery(
                "SELECT 1 FROM sqlite_master WHERE type='table' AND name='anx_cloud_binding'"))
            .isNotEmpty &&
        (await db.query('anx_cloud_binding', limit: 1)).isNotEmpty) {
      throw StateError('Cloud copies are not local sources');
    }
    final keys = <String, CopyStatus>{};
    final titles = <String>{};
    for (final item in remote['copyCatalog'] as List) {
      final state =
          item['deleted'] == true ? CopyStatus.deleted : CopyStatus.duplicate;
      keys[item['key'] as String] = state;
      if (item['md5'] != null) keys['md5:${item['md5']}'] = state;
      titles.add(item['title'].toString().trim().toLowerCase());
    }
    final raw = await SqliteSnapshotCodec.extractRawSnapshot(db,
        resolveMissingMd5: (path) async {
      try {
        final file = _file(root, path, 'file');
        return (await md5.bind(file.openRead()).first).toString();
      } on Object {
        return null;
      }
    });
    final counts = <String, int>{};
    for (final n in raw.notes.values) {
      counts.update(n.bookKey, (v) => v + 1, ifAbsent: () => 1);
    }
    final items = <BookCopyItem>[];
    for (final b in raw.books.values) {
      if (b.isDeleted) continue;
      var status = keys[b.bookKey] ??
          (titles.contains(b.title.trim().toLowerCase())
              ? CopyStatus.sameTitle
              : CopyStatus.available);
      var bytes = 0;
      if (!keys.containsKey(b.bookKey)) {
        try {
          bytes = await _file(root, b.filePath, 'file').length();
          if (bytes <= 0 ||
              !RegExp(r'^md5:[a-f0-9]{32}$').hasMatch(b.bookKey)) {
            status = CopyStatus.unavailable;
          }
          if (b.coverPath.isNotEmpty) {
            final cover = _file(root, b.coverPath, 'cover');
            if (await cover.exists()) bytes += await cover.length();
          }
        } on Object {
          status = CopyStatus.unavailable;
        }
      }
      items.add(BookCopyItem(b, status, bytes, counts[b.bookKey] ?? 0));
    }
    items.sort((a, b) => a.available == b.available
        ? a.book.title.compareTo(b.book.title)
        : a.available
            ? -1
            : 1);
    return LibraryCopy._(root, target, raw, List.unmodifiable(items));
  }

  Future<BookCopyResult> copy(CloudSyncClient client, Set<String> selected,
      {void Function(int done)? progress}) async {
    final chosen = {
      for (final item in items)
        if (item.available && selected.contains(item.book.bookKey))
          item.book.bookKey: item.book
    };
    if (LibraryWorkspace.cloud ||
        LibraryWorkspace.switching ||
        LibraryWorkspace.identity(client.config) != _target ||
        chosen.isEmpty ||
        chosen.length != selected.length) {
      throw StateError('Library or selection changed');
    }
    // Reuse the normal note/branch serializer, but never inherit any synced
    // state, settings, deleted rows or the source library's pending operations.
    final slice = RawSqliteSnapshot(
        books: chosen,
        notes: Map.fromEntries(_raw.notes.entries
            .where((e) => chosen.containsKey(e.value.bookKey))),
        groups: const {},
        tags: const {},
        bookTags: const {},
        themes: const {},
        readingTotals: const {});
    final meta = SyncMetaStore(dbPathOverride: inMemoryDatabasePath);
    final DeviceStateSnapshot snapshot;
    try {
      snapshot = await SqliteSnapshotCodec.buildLocalDeviceSnapshot(
          deviceId: client.deviceId,
          deviceName: 'copy',
          raw: slice,
          metaStore: meta,
          clock: HlcClock(nodeId: client.deviceId));
    } finally {
      await meta.close();
    }
    final notes = <String, List<SyncNoteRecord>>{};
    final times = <String, List<ReadingTimeCounterRecord>>{};
    for (final n in snapshot.notes.values) {
      (notes[n.bookKey] ??= []).add(n);
    }
    for (final e in _raw.readingTotals.entries) {
      final cell = SyncKeyBuilder.parseReadingTimeKey(e.key);
      if (cell == null || !chosen.containsKey(cell.$1)) continue;
      (times[cell.$1] ??= []).add(ReadingTimeCounterRecord(
          deviceId: client.deviceId,
          bookKey: cell.$1,
          date: cell.$2,
          seconds: e.value));
    }
    final result = BookCopyResult();
    var done = 0;
    for (final book in snapshot.books.values) {
      try {
        final file = _file(_root, book.filePath, 'file');
        if (!await matchesEditionDigest(book.fileMd5, file)) {
          throw const FormatException('Wrong edition');
        }
        final digest = await _upload(client, file, 'book');
        String? cover;
        if (book.coverPath.isNotEmpty) {
          final image = _file(_root, book.coverPath, 'cover');
          if (await image.exists() && await image.length() > 0) {
            cover = await _upload(client, image, 'cover');
          }
        }
        final ext = book.filePath.toLowerCase().endsWith('.fb2.zip')
            ? '.fb2.zip'
            : p.extension(book.filePath).toLowerCase();
        final row = book.copyWith(
            filePath: 'file/$digest$ext',
            groupKey: 'group:root',
            coverPath: cover == null
                ? ''
                : 'cover/$cover${p.extension(book.coverPath).toLowerCase()}');
        final request = CloudPushRequest(
            idempotencyKey: 'copy_${client.deviceId}_$digest',
            books: [row],
            bookFileSha256s: {book.bookKey: digest},
            bookCoverSha256s: {if (cover != null) book.bookKey: cover},
            notes: notes[book.bookKey] ?? const [],
            readingTimeCounters: times[book.bookKey] ?? const []);
        if (!await client.copyNewBook(request)) {
          result.skipped.add(book.title);
        } else if (await client.verifyBookCopy(book.bookKey, digest)) {
          result.copied.add(book.title);
        } else {
          result.failed.add(book.title);
        }
      } on CloudAuthRevokedException {
        result.failed.addAll(chosen.values.skip(done).map((b) => b.title));
        break;
      } on Object {
        result.failed.add(book.title);
      }
      progress?.call(++done);
    }
    return result;
  }

  static Future<String> _upload(
      CloudSyncClient client, File file, String kind) async {
    final digest = (await sha256.bind(file.openRead()).first).toString();
    final known = await client.checkBlobs(sha256s: [digest]);
    if (!known.presentSha256s.contains(digest)) {
      await client.uploadBlob(
          sha256Hex: digest,
          file: file,
          kind: kind,
          fileName: p.basename(file.path));
    }
    return digest;
  }
}
