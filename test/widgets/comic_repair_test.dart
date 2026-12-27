import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/sync_status.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/comic/comic_progress.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/sync/sync_client_factory.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'package:anx_reader/widgets/bookshelf/continue_reading_card.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _Catalog extends Notifier<SyncStateModel> implements Sync {
  final entries = <String, CloudBookBlobInfo>{};
  int requests = 0;
  @override
  SyncStateModel build() => Sync.initialState;
  @override
  Future<Map<String, CloudBookBlobInfo>> listRemoteBookBlobs() async {
    requests++;
    return entries;
  }

  @override
  bool isFileActive(String filePath, SyncDirection direction) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late File staged;
  late Book first, remoteOnly;
  late ProviderContainer container;
  final catalog = _Catalog();
  final tracker = SyncDirtyTracker.instance;
  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
    final root = await Directory.systemTemp.createTemp('comic_repair_');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.invalid',
      'libraryId': 'comic-test',
      'generation': '1',
      'deviceId': 'phone',
      'token': 'test-token',
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    await initBasePath();
    await DBHelper().initDB();
    container = ProviderContainer(
        overrides: [syncProvider.overrideWith(() => catalog)]);
    addTearDown(() async {
      container.dispose();
      SyncClientFactory.resetCurrentClient();
      await DBHelper.close();
      LibraryWorkspace.simulateRestart();
      testDocumentsPathOverride = null;
      testCacheDirOverride = null;
      tracker.resetForTesting();
      await root.delete(recursive: true);
    });
    staged = File('${root.path}/renamed.CBZ');
    final bytes = img.encodePng(img.Image(width: 20, height: 30));
    final archive = Archive();
    for (var i = 1; i <= 5; i++) {
      archive.addFile(ArchiveFile.bytes('$i.png', bytes));
    }
    await staged.writeAsBytes(ZipEncoder().encodeBytes(archive));
    final digest = (await MD5Service.calculateFileMd5(staged.path))!;
    for (var i = 1; i <= 15; i++) {
      final hash = i == 1 ? digest : i.toString().padLeft(32, '0');
      final book = Book.mock().copyWith(
        id: -1,
        title: 'Volume $i',
        md5: hash,
        filePath: 'file\\$hash.cbz',
        coverPath: 'cover/$hash.png',
        lastReadPosition:
            const ComicProgress(page: 3, total: 5, fraction: .4).encode(),
        readingPercentage: .6,
        groupId: 14,
        rating: 4.5,
      );
      await File(book.coverFullPath).writeAsBytes(bytes);
      book.id = await bookDao.insertBook(book);
      final key = 'md5:$hash';
      catalog.entries[key] = CloudBookBlobInfo(
          bookKey: key,
          coverSha256: 'c' * 64,
          fileSha256: i == 15 ? 'f' * 64 : null);
      if (i == 1) first = book;
      if (i == 15) remoteOnly = book;
    }
    tracker.markSyncedUpTo(tracker.localRevision);
    await container.read(syncStatusProvider.future);
  });
  testWidgets(
      '14 missing comics stay visible with transfers off and a reimport updates mounted cards',
      (tester) async {
    expect(Prefs().cloudSyncEnabled, true);
    expect(Prefs().syncComicFiles, false);
    final before = container.read(syncStatusProvider).requireValue;
    expect(before.nonExistent, hasLength(14));
    expect(before.remoteOnly, [remoteOnly.id]);
    late WidgetRef shelf;
    await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          locale: const Locale('zh', 'CN'),
          supportedLocales: L10n.supportedLocales,
          localizationsDelegates: L10n.localizationsDelegates,
          home: Scaffold(body: Consumer(builder: (context, ref, _) {
            shelf = ref;
            return Column(children: [
              SizedBox(
                  width: 390,
                  child: BookItem(book: first, layout: BookLayout.resume)),
              SizedBox(
                  width: 390,
                  child: BookItem(book: first, layout: BookLayout.list)),
              Row(children: [
                SizedBox(width: 164, height: 260, child: BookItem(book: first)),
                SizedBox(
                    width: 164, height: 260, child: BookItem(book: remoteOnly)),
              ]),
            ]);
          })),
        )));
    await tester.pumpAndSettle();
    final l10n = L10n.of(shelf.context);
    expect(find.text('缺原件'), findsNWidgets(3));
    expect(find.byTooltip(l10n.bookCardAbsent), findsNWidgets(3));
    expect(missingComicHint(shelf, first, l10n), l10n.bookCardAbsent);
    expect(
        missingComicHint(shelf, remoteOnly, l10n), l10n.syncComicFilesDisabled);
    expect(
        tester
            .widget<ContinueReadingCard>(find.byType(ContinueReadingCard))
            .local,
        isFalse);
    await tester.runAsync(() async {
      await importBook(staged, shelf);
      expect((await bookDao.selectBookById(first.id)).toMap(), first.toMap());
      expect(await File(first.fileFullPath).readAsBytes(),
          await staged.readAsBytes());
    });
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('缺原件'), findsNothing);
    expect(
        tester
            .widget<ContinueReadingCard>(find.byType(ContinueReadingCard))
            .local,
        isTrue);
    final after = container.read(syncStatusProvider).requireValue;
    expect(after.nonExistent, hasLength(13));
    expect(after.localOnly, [first.id]);
    expect(after.remoteOnly, [remoteOnly.id]);
    expect(after.remoteDetails.containsKey(first.id), isFalse);
    expect(tracker.changedBooks.keys, [first.id]);
    expect(Prefs().syncComicFiles, false);
    expect(catalog.requests, 1);
  });
}
