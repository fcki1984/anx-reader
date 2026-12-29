import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time.dart';
import 'package:anx_reader/service/comic/comic_import.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/comic/comic_session.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('comic locator stores page and relative strip offset only', () {
    const pos = ComicProgress(page: 37, total: 120, fraction: .45123);
    final decoded = ComicProgress.parse(pos.encode());
    expect(decoded.page, 37);
    expect(decoded.total, 120);
    expect(decoded.fraction, .45123);
    for (final invalid in [
      '',
      'epubcfi(/6/2)',
      'cbz:1:0:1:0',
      'cbz:1:90:12:0',
      'cbz:1:1:3:1000001'
    ]) {
      expect(ComicProgress.parse(invalid).total, 0);
    }
  });
  test(
      'reimport a synchronized comic without file transfer, preserve progress, series and the cover',
      () async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final folder =
        await Directory.systemTemp.createTemp('reader_comic_library');
    testDocumentsPathOverride = folder.path;
    testCacheDirOverride = folder;
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    addTearDown(() async {
      await DBHelper.close();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      await folder.delete(recursive: true);
    });
    await Directory('${folder.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    final staged = File('${folder.path}/溪流 01.CBZ');
    final bytes = img.encodePng(img.Image(width: 20, height: 30));
    final archive = Archive();
    for (var n = 1; n <= 3; n++) {
      archive.addFile(ArchiveFile.bytes('$n.png', bytes));
    }
    await staged.writeAsBytes(ZipEncoder().encodeBytes(archive));
    final original = await staged.readAsBytes();
    final md5 = (await MD5Service.calculateFileMd5(staged.path))!;
    final book = await importComic(staged, md5);
    expect(await staged.readAsBytes(), original);
    expect(book.isComic, true);
    expect(book.title, '溪流 01');
    expect(File(book.coverFullPath).existsSync(), true);
    final session = ComicSession(book);
    session.onProgress(2, 3, .563);
    await bookDao.updateBook(book.copyWith(groupId: 14, title: '河谷'));
    await Future<void>.delayed(const Duration(milliseconds: 5100));
    expect(await session.finish(), true);
    final timeRows = await readingTimeDao.selectReadingTimeByBookId(book.id);
    expect(timeRows.fold<int>(0, (sum, row) => sum + row.readingTime),
        greaterThanOrEqualTo(5));
    await File(book.fileFullPath).delete();
    expect(needsLocalComic(book), true);
    final tracker = SyncDirtyTracker.instance;
    tracker.markSyncedUpTo(tracker.localRevision);
    expect(tracker.isCoreDirty, isFalse);
    // A valid but different CBZ was swapped in after import confirmation.
    archive.addFile(ArchiveFile.bytes('4.png', bytes));
    await staged.writeAsBytes(ZipEncoder().encodeBytes(archive));
    await expectLater(importComic(staged, md5), throwsFormatException);
    expect(needsLocalComic(book), isTrue);
    expect(tracker.isCoreDirty, isFalse);
    expect(folder.listSync().where((f) => f.path.contains('cbz-import-')),
        isEmpty);
    await staged.writeAsBytes(original);
    final before = await bookDao.selectBookById(book.id);
    final cover = await File(before.coverFullPath).readAsBytes();
    final restored = await importComic(staged, md5);
    expect(tracker.changedBooks.keys, [book.id]);
    expect(tracker.isCoreDirty, isTrue);
    expect((await bookDao.selectBookById(book.id)).toMap(), before.toMap());
    expect(await File(restored.coverFullPath).readAsBytes(), cover);
    tracker.markSyncedUpTo(tracker.localRevision);
    await importComic(staged, md5);
    expect(tracker.isCoreDirty, isFalse);
    expect(needsLocalComic(restored), false);
    expect(restored.id, book.id);
    expect(restored.groupId, 14);
    expect(restored.title, '河谷');
    expect(restored.coverPath, book.coverPath);
    expect(
        (await bookDao.selectNotDeleteBooks()).where((e) => e.isComic).length,
        1);
    final reopened = ComicSession(restored);
    expect(reopened.initial.page, 2);
    expect(reopened.initial.fraction, .563);
    final previous = restored.updateTime;
    final beforeVisit = restored.lastReadAt!;
    reopened.onProgress(2, 3, .563);
    expect(await reopened.finish(), true);
    final afterVisit = await bookDao.selectBookById(restored.id);
    expect(afterVisit.lastReadAt!.isAfter(beforeVisit), true);
    expect(afterVisit.updateTime, previous);
    expect(afterVisit.lastReadPosition, restored.lastReadPosition);
    expect(Prefs().syncComicFiles, false);
  });
}
