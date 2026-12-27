import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/providers/book_download.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/widgets/bookshelf/sync_download_preview.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/cloud_shelf.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'batch downloads skip comics and missing books, check every local file and stop on library change',
      () async {
    final (container, meter, _, web) = await openCloudShelf();
    Prefs().autoSync = false;
    Prefs().syncComicFiles = true;
    final sync = container.read(syncProvider.notifier);
    sync.stopEventStream();
    final db = await DBHelper().database;
    final now = DateTime.now().toUtc().toIso8601String();
    final files = <File>[];
    for (final name in ['a.epub', 'b.pdf', 'c.cbz', 'missing.epub']) {
      final file = File(getBasePath('file/$name'));
      files.add(file);
      if (!name.startsWith('missing')) await file.writeAsString(name);
      await db.insert('tb_books', {
        'title': name,
        'author': 'Author',
        'description': '',
        'cover_path': '',
        'file_path': 'file/$name',
        'file_md5': md5.convert(utf8.encode(name)).toString(),
        'last_read_position': 'p1',
        'reading_percentage': 0.1,
        'is_deleted': 0,
        'rating': 0.0,
        'group_id': 0,
        'create_time': now,
        'update_time': now
      });
    }
    await sync.syncData(SyncDirection.both, null, trigger: SyncTrigger.manual);
    expect((await web.listBooks()).where((e) => e.blob.hasFile), hasLength(3));
    for (final file in files.take(3)) {
      await file.delete();
    }
    Prefs().syncComicFiles = false;
    final status = await container.read(syncStatusProvider.future);
    final preview = BookDownloadPreview(status, false);
    expect(preview.ready, unorderedEquals([1, 2]));
    expect(preview.skippedComics, [3]);
    expect(preview.files.nonExistent, [4]);
    await sync.downloadMultipleBooks(preview.ready);
    expect(await files[0].readAsString(), 'a.epub');
    expect(await files[1].readAsString(), 'b.pdf');
    expect(await files[2].exists(), isFalse);
    final missing = await bookDao.selectBookById(4);
    final progress = container.listen(
        bookDownloadProvider(
            downloadKey(missing, SyncClientFactory.currentClient)),
        (_, __) {});
    expect(await sync.downloadBook(missing), isFalse);
    expect(progress.read()?.issue, BookDownloadIssue.missing);
    expect(
        BookDownloadIssue.classify(
            const PathNotFoundException('/tmp/local', OSError('Disk missing'))),
        BookDownloadIssue.storage);
    progress.close();
    // A book may still have a server binding when the blob itself is missing.
    // The full sync report also uses this path for cover downloads.
    await expectLater(
        web.downloadBlob(sha256Hex: 'a' * 64, destPath: files.last.path),
        throwsA(isA<CloudFileMissing>()));
    expect(SyncFailure.classify(const CloudFileMissing()), SyncFailure.data);
    expect(await files.last.exists(), isFalse);
    expect(files.last.parent.listSync().where((e) => e.path.endsWith('.part')),
        isEmpty);
    for (final file in files.take(2)) {
      await file.delete();
    }
    meter.reset();
    var blobs = 0;
    meter.beforeRequest = (path) async {
      if (!path.startsWith('/api/blobs/')) return;
      blobs++;
      expect(LibraryWorkspace.beginChange(busy: sync.busyWithLibrary), isFalse);
      await LibraryWorkspace.scheduleLocal();
    };
    await sync.downloadMultipleBooks([1, 2]);
    expect(blobs, 1);
    expect(await files[0].exists(), isFalse);
    expect(await files[1].exists(), isFalse);
    expect(
        files.first.parent
            .listSync()
            .where((e) => e.path.contains('.incoming-')),
        isEmpty);
    expect(sync.busyWithLibrary, isFalse);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
