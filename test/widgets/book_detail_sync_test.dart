import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:anx_reader/service/book.dart' show resetBookCover;
import 'package:archive/archive.dart';
import 'package:anx_reader/widgets/bookshelf/book_cover.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/sync_state_model.dart';
import 'package:anx_reader/page/book_detail.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_rating_bar/flutter_rating_bar.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

class _Picker extends FilePicker {
  _Picker(this.file);
  final File file;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(path: file.path, name: 'new.png', size: file.lengthSync())
      ]);
}

class _Sync extends Notifier<SyncStateModel> implements Sync {
  final calls = <(SyncDirection, SyncTrigger)>[];
  @override
  SyncStateModel build() => Sync.initialState;
  @override
  Future<void> syncData(
    SyncDirection direction,
    WidgetRef? ref, {
    SyncTrigger trigger = SyncTrigger.auto,
    bool bypassCooldown = false,
  }) async {
    calls.add((direction, trigger));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Shelf extends BookList {
  final refreshed = <Book>[];
  final resume = Completer<void>();
  @override
  Future<List<List<Book>>> build() async => [];
  @override
  Future<void> refresh() async {
    refreshed.add((await bookDao.selectNotDeleteBooks()).single);
    await resume.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await LibraryWorkspace.scheduleCloud({
      'url': 'https://example.test',
      'libraryId': 'widget',
      'generation': 'original',
      'deviceId': 'device',
      'token': 'fixture'
    });
    LibraryWorkspace.simulateRestart();
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('book-detail-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(
        id: -1, filePath: 'file/story.epub', coverPath: 'cover/old.png');
    book.id = await bookDao.save(book);
    await bookDao.updateBook(book.copyWith(lastReadPosition: 'new progress'));
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    testTempDirOverride = null;
    await root.delete(recursive: true);
  });
  testWidgets(
      'a mislabeled SVG renders and a damaged cover falls back to the title',
      (tester) async {
    for (final svg in [true, false]) {
      final item =
          book.copyWith(coverPath: svg ? 'cover/svg.png' : 'cover/broken.jpg');
      final file = File(item.coverFullPath);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync(svg
          ? '<?xml version="1.0"?>\n<!-- cover --><svg xmlns="http://www.w3.org/2000/svg" width="50" height="70"><rect width="50" height="70" fill="green"/></svg>'
          : 'not a supported cover');
      await tester.pumpWidget(MaterialApp(
          home: Center(child: BookCover(book: item, height: 100, width: 75))));
      for (var retry = 0; retry < 60; retry++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 10));
        if (svg
            ? find.byType(SvgPicture).evaluate().isNotEmpty &&
                find.byType(GeneratedBookCover).evaluate().isEmpty
            : find.byType(GeneratedBookCover).evaluate().isNotEmpty) break;
      }
      expect(tester.takeException(), isNull);
      expect(find.byType(SvgPicture), svg ? findsOneWidget : findsNothing);
      expect(
          find.byType(GeneratedBookCover), svg ? findsNothing : findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  test(
      'restoring a CBZ cover keeps newer progress, an outdated restore rolls back',
      () async {
    final comic = book.copyWith(filePath: 'file/sample.cbz', id: -1);
    comic.id = await bookDao.insertBook(comic);
    final archive = Archive()
      ..addFile(ArchiveFile.bytes(
          'page.png', img.encodePng(img.Image(width: 20, height: 30))));
    File(comic.fileFullPath)
        .writeAsBytesSync(ZipEncoder().encodeBytes(archive));
    final stale = comic.copyWith();
    await bookDao.updateReadingProgress(
        bookId: comic.id,
        expectedFilePath: comic.filePath,
        expectedMd5: comic.md5,
        lastReadPosition: 'p3',
        readingPercentage: 0.33,
        updateTime: DateTime.now());
    await resetBookCover(comic);
    expect(File(comic.coverFullPath).lengthSync(), greaterThan(0));
    final folder = File(comic.coverFullPath).parent;
    final before = folder.listSync().length;
    await expectLater(resetBookCover(stale), throwsStateError);
    expect(folder.listSync(), hasLength(before));
    final entry = await bookDao.selectBookById(comic.id);
    expect(entry.lastReadPosition, 'p3');
    expect(entry.coverPath, comic.coverPath);
  });

  for (final automatic in [false, true]) {
    testWidgets('Details and cover wait for the local refresh, auto=$automatic',
        (t) async {
      final sync = _Sync();
      final shelf = _Shelf();
      Prefs().autoSync = automatic;
      final image = File('${root.path}/new.png')
        ..writeAsBytesSync(img.encodePng(img.Image(width: 20, height: 20)));
      final oldCover = image.copySync(book.coverFullPath);
      if (automatic) {
        testTempDirOverride = root;
        final original = File('${root.path}/story.txt')
          ..writeAsStringSync('Chapter 1\nA harbour');
        await t.runAsync(() async {
          final epub = await convertFromTxt(original);
          await epub.copy(book.fileFullPath);
          await DBHelper.close();
          await DBHelper().initDB();
        });
        expect(original.readAsStringSync(), 'Chapter 1\nA harbour');
        await t.runAsync(() => bookDao.save(book.copyWith(
            id: -1,
            filePath: 'file/archived.epub',
            coverPath: r'cover\old.png',
            isDeleted: true)));
      }
      FilePicker.platform = _Picker(image);
      await t.binding.setSurfaceSize(const Size(1000, 1000));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(ProviderScope(
          overrides: [
            syncProvider.overrideWith(() => sync),
            bookListProvider.overrideWith(() => shelf),
          ],
          child: MaterialApp(
            navigatorKey: navigatorKey,
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Consumer(builder: (context, ref, _) {
              ref.watch(bookListProvider);
              return BookDetail(book: book);
            }),
          )));
      Future<void> wait(bool Function() ready) async {
        for (var i = 0; i < 100; i++) {
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 15)));
          await t.pump(const Duration(milliseconds: 80));
          if (ready()) return;
        }
        fail('Timed out waiting for book details');
      }

      await wait(() => find.byIcon(Icons.edit).evaluate().isNotEmpty);
      final l = L10n.of(t.element(find.byType(BookDetail)));
      final format = automatic ? l.importTxtConverted : 'EPUB';
      await wait(() =>
          find.text('${l.bookDetailFileFormat}$format').evaluate().isNotEmpty);
      AnxToast.fToast.init(t.element(find.byType(BookDetail)));
      await t.tap(find.byIcon(Icons.edit));
      await t.pump();
      await t.enterText(find.byType(TextFormField).first, 'Edited title');
      await t.tap(find.byType(RatingBar));
      await wait(() => book.rating > 0);
      final rated = await t.runAsync(() => bookDao.selectBookById(book.id));
      expect(rated!.rating, book.rating);
      expect(rated.title, 'Mock Book');
      expect(rated.lastReadPosition, 'new progress');
      expect(sync.calls, isEmpty);
      expect(shelf.refreshed, isEmpty);
      await t.tap(find.byType(Hero).first);
      await wait(() => shelf.refreshed.length == 1);
      expect(sync.calls, isEmpty);
      final cover = shelf.refreshed.first;
      expect(cover.coverPath, isNot('cover/old.png'));
      expect(oldCover.existsSync(), automatic,
          reason: 'Keep a cover still used by a deleted Windows library row');
      expect(
          File(cover.coverFullPath).readAsBytesSync(), image.readAsBytesSync());
      expect(cover.lastReadPosition, 'new progress');
      expect(cover.rating, rated.rating);
      expect(cover.title, rated.title);
      shelf.resume.complete();
      await t.pump();
      expect(sync.calls,
          automatic ? [(SyncDirection.both, SyncTrigger.auto)] : []);
      await t.tap(find.byIcon(Icons.save));
      await wait(() => shelf.refreshed.length == 2);
      final saved = shelf.refreshed.last;
      expect(saved.title, 'Edited title');
      expect(saved.lastReadPosition, 'new progress');
      expect(saved.coverPath, cover.coverPath);
      expect(
          sync.calls,
          automatic
              ? List.filled(2, (SyncDirection.both, SyncTrigger.auto))
              : []);
      await t.pumpWidget(const SizedBox.shrink());
      expect(t.takeException(), isNull);
    });
  }
}
