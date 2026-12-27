import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_original.dart';
import 'package:anx_reader/service/book_replacement.dart';
import 'package:anx_reader/service/sync/book_files.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../fixtures/embedding_bench/sample_book.dart' show writeEpub;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final tracker = SyncDirtyTracker.instance;
  late Directory root;
  late Book book;
  late File source, target;
  late String digest;
  late SyncMetaStore meta;

  Future<void> prepare({bool cloud = true}) async {
    SharedPreferences.setMockInitialValues({});
    if (cloud) {
      await LibraryWorkspace.scheduleCloud({
        'url': 'https://example.invalid',
        'libraryId': 'original-test',
        'generation': '1',
        'deviceId': 'device',
        'token': 'fixture',
      });
    }
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('book-original-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    meta = SyncMetaStore(accountScope: LibraryWorkspace.scope);
    addTearDown(() async {
      await meta.close();
      await DBHelper.close();
      SyncClientFactory.resetCurrentClient();
      LibraryWorkspace.simulateRestart();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      tracker.resetForTesting();
      await root.delete(recursive: true);
    });
    source = File('${root.path}/renamed.epub');
    writeEpub(source.path, '<p>Original text</p>');
    final bytes = await source.readAsBytes();
    digest = sha256.convert(bytes).toString();
    book = Book.mock().copyWith(
      id: -1,
      filePath: 'file\\original.epub',
      md5: md5.convert(bytes).toString(),
      coverPath: 'cover/chosen.jpg',
      lastReadPosition: 'epubcfi(/6/2!/4/2/1:2)',
      readingPercentage: .63,
    );
    target = File(book.fileFullPath);
    await File(book.coverFullPath).writeAsString('chosen');
    book.id = await bookDao.save(book);
    if (cloud) await meta.rememberSharedBooks(['md5:${book.md5}']);
    tracker.markSyncedUpTo(tracker.localRevision);
  }

  Future<void> cache(String hash) async {
    final key = 'md5:${book.md5}';
    await CloudSyncEngine.saveCachedBookBlobs(meta, {
      key: CloudBookBlobInfo(bookKey: key, fileSha256: hash),
    });
  }

  for (final cloud in [false, true]) {
    test('same replacement restores the existing row, cloud=$cloud', () async {
      await prepare(cloud: cloud);
      final latest = book.copyWith(title: 'New title', readingPercentage: .84);
      await bookDao.updateBook(latest);
      tracker.markSyncedUpTo(tracker.localRevision);
      final saved = await replaceBookFile(book, source, 'epub',
          keepOriginal: cloud, metaStore: meta);
      expect(saved, book.id);
      expect((await bookDao.selectBooks()).single.toMap(), latest.toMap());
      expect(await target.readAsBytes(), await source.readAsBytes());
      expect(await File(book.coverFullPath).readAsString(), 'chosen');
      expect(tracker.isCoreDirty, cloud);
    });
  }

  test('a cached cloud original is checked and never queued for upload',
      () async {
    await prepare();
    await cache('f' * 64);
    await expectLater(restoreBookOriginal(book, source, 'epub'),
        throwsA(isA<OriginalChanged>()));
    expect(await target.exists(), isFalse);
    await cache(digest);
    await restoreBookOriginal(book, source, 'epub');
    expect(await target.readAsBytes(), await source.readAsBytes());
    expect(tracker.isCoreDirty, isFalse);
  });

  test('release checksum is enforced offline without a cloud directory',
      () async {
    await prepare();
    SyncClientFactory.initializeCurrentClient();
    final session = SyncFileSession(SyncClientFactory.currentClient!);
    await session.rememberCopy(book, 'a' * 64);
    SyncClientFactory.resetCurrentClient();
    expect(SyncClientFactory.currentClient, isNull);
    await expectLater(restoreBookOriginal(book, source, 'epub'),
        throwsA(isA<OriginalChanged>()));
    expect(getFileDir().listSync(), isEmpty);
    expect(tracker.isCoreDirty, isFalse);
  });

  test('an altered selection cannot turn a repair into a new edition',
      () async {
    await prepare();
    writeEpub(source.path, '<p>Changed after confirmation</p>');
    await expectLater(
        replaceBookFile(book, source, 'epub',
            keepOriginal: true, missingSourceMd5: book.md5),
        throwsA(isA<OriginalChanged>()));
    expect((await bookDao.selectBooks()).single.toMap(), book.toMap());
    expect(getFileDir().listSync(), isEmpty);
    expect(tracker.isCoreDirty, isFalse);
  });

  test('rejects wrong format, shared path, deletion and stale edition',
      () async {
    await prepare();
    for (final extension in ['pdf', 'cbz', 'txt']) {
      expect(needsBookOriginal(book, extension), isFalse);
      await expectLater(restoreBookOriginal(book, source, extension),
          throwsA(isA<OriginalChanged>()));
    }
    final other =
        book.copyWith(id: -1, filePath: 'file/ORIGINAL.epub', md5: 'd' * 32);
    other.id = await bookDao.save(other);
    await expectLater(restoreBookOriginal(book, source, 'epub'),
        throwsA(isA<OriginalChanged>()));
    await bookDao.updateBook(other.copyWith(filePath: 'file/other.epub'));
    await bookDao.updateBook(book.copyWith(md5: 'c' * 32));
    await expectLater(restoreBookOriginal(book, source, 'epub'),
        throwsA(isA<OriginalChanged>()));
    await bookDao.updateBook(book.copyWith(isDeleted: true));
    await expectLater(restoreBookOriginal(book, source, 'epub'),
        throwsA(isA<OriginalChanged>()));
    expect(getFileDir().listSync(), isEmpty);
  });

  test('a download arriving during repair is never overwritten', () async {
    await prepare();
    await expectLater(
        restoreBookOriginal(book, source, 'epub', syncBusy: () {
          target.writeAsStringSync('concurrent download');
          return false;
        }),
        throwsA(isA<OriginalChanged>()));
    expect(await target.readAsString(), 'concurrent download');
    expect(tracker.isCoreDirty, isFalse);
    expect(getFileDir().listSync(), hasLength(1));
  });
}
