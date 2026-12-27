import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/import/book_importer.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/comic_archive.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:anx_cloud_server/storage/library_gc.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late String live, hotDir;
  late BlobStore store;
  late CloudDatabase db;
  var closed = false;
  void close() {
    if (!closed) db.close();
    closed = true;
  }

  void reopen() {
    db = CloudDatabase.open(live);
    closed = false;
  }

  File file(StoredBlob item) => File(store.absolutePath(item.relPath));

  setUp(() {
    root = Directory.systemTemp.createTempSync('anx-gc-');
    live = p.join(root.path, 'live');
    hotDir = p.join(live, 'backups');
    store = BlobStore(live);
    reopen();
  });

  tearDown(() {
    close();
    root.deleteSync(recursive: true);
  });

  Future<StoredBlob> put(String name,
      {String kind = 'book', bool register = true}) async {
    final item = await store.putBytes(utf8.encode(name),
        kind: kind, originalFileName: name);
    if (register) db.registerBlob(item);
    return item;
  }

  SyncBookRecord bind(StoredBlob item, {StoredBlob? cover}) {
    final book = SyncBookRecord.fromJson({
      'bookKey': 'md5:${item.md5}',
      'fileMd5': item.md5,
      'filePath': 'file/${item.sha256}.epub',
      'coverPath': cover == null ? '' : 'cover/${cover.sha256}.png',
      'title': 'fixture',
      'readingPercentage': 0.42,
      'lastReadPosition': 'marker',
      'createTimeIso': '2025-01-01T00:00:00Z',
      'progressUpdateTimeIso': '2025-01-01T00:00:00Z',
    });
    db.upsertMergedBookInTxn(book,
        sourceDevice: 'fixture',
        fileSha256: item.sha256,
        coverSha256: cover?.sha256);
    return book;
  }

  SyncBookRecord remove(SyncBookRecord book, int? days,
      {bool explicit = true}) {
    final deleted = book.copyWith(
      isDeleted: true,
      explicitDelete: explicit,
      deleteHlc: db.nextServerHlc(observe: book.deleteHlc),
      deletedAtMs: days == null
          ? null
          : DateTime.now()
              .subtract(Duration(days: days))
              .millisecondsSinceEpoch,
    );
    db.upsertMergedBookInTxn(deleted, sourceDevice: 'fixture');
    return deleted;
  }

  Future<Map<String, dynamic>> apply(Map<String, dynamic> plan,
          {List<String> extra = const []}) =>
      LibraryGc.run(live,
          confirm: plan['fingerprint'] as String, keepBackups: extra);

  test(
      'preview, expiry boundary, shared cover, asset and untouched deletion version',
      () async {
    final cover = await put('same.jpg', kind: 'cover');
    final active = await put('active.epub');
    final recent = await put('recent.epub');
    final missing = await put('missing.epub');
    final inferred = await put('inferred.epub');
    final expired = await put('expired.epub');
    final orphan = await put('old.ttf', kind: 'font');
    final incomplete = await put('interrupted.bin', register: false);
    final vector = await put('live.bin', kind: 'vector');
    db.db.execute('INSERT INTO assets_registry VALUES (?,?,?,?)',
        ['vector', 'live.bin', vector.sha256, 1]);
    bind(active, cover: cover);
    remove(bind(recent), 29);
    remove(bind(missing), null);
    remove(bind(inferred), 45, explicit: false);
    final stale = bind(expired, cover: cover);
    final tombstone = remove(stale, 30);
    final seq = db.latestSeq;
    final path = db.dbPath;
    close();
    final digest = sha256.convert(File(path).readAsBytesSync());
    final unknown = File(p.join(live, 'blobs', 'unrelated.txt'))
      ..writeAsStringSync('keep');
    final plan = await LibraryGc.run(live);
    expect(plan['applied'], false);
    expect(sha256.convert(File(path).readAsBytesSync()), digest);
    expect((plan['candidates'] as Map).keys,
        unorderedEquals([expired.relPath, orphan.relPath, incomplete.relPath]));
    expect(plan['candidateBytes'],
        expired.sizeBytes + orphan.sizeBytes + incomplete.sizeBytes);
    expect(plan['ignoredUnknownFiles'], 1);
    expect(file(expired).existsSync(), true);
    expect((await apply(plan))['applied'], true);
    for (final item in [cover, active, recent, missing, inferred, vector]) {
      expect(file(item).existsSync(), true);
    }
    for (final item in [expired, orphan, incomplete]) {
      expect(file(item).existsSync(), false);
    }
    expect(unknown.existsSync(), true);
    expect((await LibraryGc.run(live))['candidates'], isEmpty);
    reopen();
    expect(db.latestSeq, seq);
    expect(db.getBlobBySha256(expired.sha256), isNull);
    final row = db.getBook(stale.bookKey)!;
    expect(row.record.deleteHlc, tombstone.deleteHlc);
    expect(row.record.deletedAtMs, tombstone.deletedAtMs);
    expect(row.record.readingPercentage, 0.42);
    expect(row.fileSha256, isNull);
    expect(row.coverSha256, cover.sha256);
    db.upsertMergedBookInTxn(stale, sourceDevice: 'old-device');
    expect(db.getBook(stale.bookKey)!.record.isDeleted, true);
    expect(db.listBooks().single.record.bookKey, 'md5:${active.md5}');
  });

  test(
      'retained SQLite backup protects all registrations until deliberately retired',
      () async {
    final item = await put('on-snapshot.epub');
    final unattached = await put('on-snapshot.ttf', kind: 'font');
    final book = bind(item);
    final snap = await db.createHotBackup(hotDir);
    final snapshot = snap.readAsBytesSync();
    db.db.execute('DELETE FROM blobs WHERE sha256=?', [unattached.sha256]);
    remove(book, 31);
    final other = await put('after.jpg', kind: 'cover');
    close();
    final plan = await LibraryGc.run(live);
    expect((plan['candidates'] as Map).keys, [other.relPath]);
    await apply(plan);
    expect(snap.readAsBytesSync(), snapshot);
    expect(file(item).existsSync(), true);
    expect(file(unattached).existsSync(), true);
    final recovery = p.join(root.path, 'hot-restore');
    final copied = File(p.join(recovery, 'db', 'anx_cloud.db'));
    copied.parent.createSync(recursive: true);
    snap.copySync(copied.path);
    for (final blob in [item, unattached]) {
      final destination = File(p.join(recovery, 'blobs', blob.relPath));
      destination.parent.createSync(recursive: true);
      file(blob).copySync(destination.path);
    }
    final restored = CloudDatabase.open(recovery);
    try {
      expect(restored.listBooks().single.fileSha256, item.sha256);
      await LibraryBackup.create(restored, p.join(root.path, 'verified-hot'));
    } finally {
      restored.close();
    }
    final outside = snap.renameSync(p.join(root.path, 'saved.db'));
    final extra = [outside.path];
    expect(
        (await LibraryGc.run(live, keepBackups: extra))['candidates'], isEmpty);
    final next = await LibraryGc.run(live);
    await expectLater(apply(next, extra: extra), throwsStateError);
    expect(file(item).existsSync(), true);
    outside.deleteSync();
    await apply(next);
    expect(file(item).existsSync(), false);
    expect(file(unattached).existsSync(), false);
  });

  test(
      'TXT sources, private cover and EPUB are reclaimed together, full backups before and after restore independently',
      () async {
    final text = utf8.encode('第1章 临时合成书\n原始文本与章节。');
    final book = (await BookImporter(db, store, ComicArchiveService())
            .add(fileName: 'source.txt', bytes: text, device: 'cli'))
        .book;
    final cover = await put('private.jpg', kind: 'cover');
    db.bindBookBlobInTxn(
        bookKey: book.record.bookKey,
        kind: 'cover',
        blob: cover,
        sourceDevice: 'cli');
    remove(book.record, 31);
    final before = p.join(root.path, 'before');
    await LibraryBackup.create(db, before);
    close();
    final plan = await LibraryGc.run(live);
    expect(plan['candidates'], hasLength(3));
    await apply(plan);
    reopen();
    expect(db.db.select('SELECT * FROM book_sources'), isEmpty);
    expect(db.db.select('SELECT * FROM blobs'), isEmpty);
    final after = p.join(root.path, 'after');
    await LibraryBackup.create(db, after);
    close();
    for (final source in [before, after]) {
      final target = '$source-recovered';
      await LibraryBackup.restore(source, target);
      final restored = CloudDatabase.open(target);
      try {
        expect(restored.getBook(book.record.bookKey)!.record.isDeleted, true);
        expect(restored.db.select('SELECT * FROM blobs'),
            hasLength(source == before ? 3 : 0));
        if (source == before) {
          final original = restored.db
              .select(
                  'SELECT rel_path FROM book_sources JOIN blobs USING(sha256)')
              .single;
          expect(
              File(p.join(target, 'blobs', original['rel_path'] as String))
                  .readAsBytesSync(),
              text);
        } else {
          final uploaded = await BookImporter(
                  restored, BlobStore(target), ComicArchiveService())
              .add(fileName: 'source.txt', bytes: text, device: 'cli');
          expect(uploaded.book.record.isDeleted, false);
          expect(uploaded.book.record.bookKey, book.record.bookKey);
          expect(restored.listBooks(), hasLength(1));
        }
      } finally {
        restored.close();
      }
    }
  });

  test('pending originals are protected by MD5 with or without registration',
      () async {
    final registered = await put('match.epub');
    final interrupted = await put('lost.epub');
    for (final blob in [registered, interrupted]) {
      final key = bind(blob).bookKey;
      db.db
          .execute('UPDATE books SET file_sha256=NULL WHERE book_key=?', [key]);
    }
    db.db.execute('DELETE FROM blobs WHERE sha256=?', [interrupted.sha256]);
    final orphan = await put('delete.epub');
    close();
    final plan = await LibraryGc.run(live);
    expect((plan['candidates'] as Map).keys, [orphan.relPath]);
    await apply(plan);
    expect(file(registered).existsSync(), true);
    expect(file(interrupted).existsSync(), true);
  });

  test('unrelated, missing or broken retained snapshots block deletion',
      () async {
    final item = await put('candidate.epub');
    final active = await put('active.epub');
    bind(active);
    final backup = await db.createHotBackup(hotDir);
    close();
    final elsewhere = CloudDatabase.open(p.join(root.path, 'elsewhere'));
    final foreign =
        await elsewhere.createHotBackup(p.join(root.path, 'external'));
    elsewhere.close();
    await expectLater(LibraryGc.run(live, keepBackups: [foreign.path]),
        throwsFormatException);
    await expectLater(
        LibraryGc.run(live, keepBackups: ['${foreign.path}.missing']),
        throwsA(isA<FileSystemException>()));
    final original = file(active).readAsBytesSync();
    file(active).writeAsBytesSync(List.filled(original.length, 0));
    await expectLater(LibraryGc.run(live), throwsFormatException);
    file(active).writeAsBytesSync(original);
    final damaged = sqlite3.open(backup.path);
    damaged.execute('DELETE FROM blobs WHERE sha256=?', [active.sha256]);
    damaged.dispose();
    await expectLater(LibraryGc.run(live), throwsFormatException);
    expect(file(item).existsSync(), true);
  });

  test('refuses active SQLite, stale plans, corrupt backups and unsafe files',
      () async {
    final item = await put('candidate.epub');
    await expectLater(LibraryGc.run(live), throwsStateError);
    close();
    final plan = await LibraryGc.run(live);
    reopen();
    final book = bind(item);
    close();
    await expectLater(apply(plan), throwsStateError);
    expect(file(item).existsSync(), true);
    reopen();
    expect(db.getBook(book.bookKey)!.record.isDeleted, false);
    final snapshot = await db.createHotBackup(hotDir);
    close();
    snapshot.writeAsStringSync('corrupt');
    await expectLater(LibraryGc.run(live), throwsA(anything));
    snapshot.deleteSync();
    final reference = File(p.join(root.path, 'outside'))
      ..writeAsStringSync('external');
    if (!Platform.isWindows) {
      final link = Link(p.join(live, 'blobs', 'escape'))
        ..createSync(reference.path);
      await expectLater(
          LibraryGc.run(live), throwsA(isA<FileSystemException>()));
      link.deleteSync();
      expect(reference.readAsStringSync(), 'external');
    }
    final damaged = await put('unsaved.epub', register: false);
    file(damaged).writeAsBytesSync(List.filled(damaged.sizeBytes, 0));
    await expectLater(LibraryGc.run(live), throwsFormatException);
    expect(file(item).existsSync(), true);
  });
}
