import 'package:anx_reader/widgets/bookshelf/book_item.dart';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/search/search_page.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/search.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/dao/search_repository.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter/services.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book a, b;

  Future<Book> add(String title, String content) async {
    final book =
        Book.mock().copyWith(id: -1, title: title, filePath: '$title.epub');
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>',
      'a.xhtml':
          '<html><head><title>Chapter</title></head><body><p>$content</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    book.id = await bookDao.save(book);
    return book;
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-topic-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    a = await add('Liberty', 'Freedom means personal choice!!!');
    b = await add('Citizens', 'Freedom requires a fair hearing.');
  });
  tearDown(() async {
    for (final book in [a, b]) {
      await BookIndex.instance.remove(book.id);
    }
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  test(
      'comic group changes keep positions, timestamps and book search isolated',
      () async {
    final volumes = <Book>[];
    for (final n in [1, 2]) {
      final id = await bookDao.save(Book.mock().copyWith(
          id: -1,
          title: 'Liberty $n',
          filePath: 'issue$n.cbz',
          groupId: 0,
          lastReadPosition: 'cbz:1:12:40:0',
          readingPercentage: .3));
      volumes.add(await bookDao.selectBookById(id));
    }
    final container = ProviderContainer();
    addTearDown(container.dispose);
    container.listen(bookListProvider, (_, __) {});
    await container.read(bookListProvider.future);
    final shelf = container.read(bookListProvider.notifier);
    await shelf.groupComics([volumes.first], name: 'Series');
    final first = await bookDao.selectBookById(volumes.first.id);
    expect(first.groupId, isPositive);
    expect(first.updateTime, volumes.first.updateTime);
    expect(first.lastReadPosition, volumes.first.lastReadPosition);
    await shelf.groupComics([volumes.last], target: first.groupId);
    final second = await bookDao.selectBookById(volumes.last.id);
    expect(second.groupId, first.groupId);
    await shelf.saveFolderOrder([second, first]);
    await shelf.refresh();
    expect(shelf.isManual(first.groupId), isTrue);
    expect(shelf.orderedFolder([first, second]).map((b) => b.id),
        [second.id, first.id]);
    expect((await bookDao.selectBookById(first.id)).lastReadPosition,
        first.lastReadPosition);
    expect((await bookDao.selectBookById(second.id)).updateTime,
        second.updateTime);
    await shelf.saveFolderOrder([second, first], reset: true);
    expect(shelf.isManual(first.groupId), isFalse);
    expect(
        shelf.groupBooks(
            [first, second, a.copyWith(groupId: first.groupId)]).length,
        2);
    await expectLater(
        shelf.groupComics([a], target: first.groupId), throwsArgumentError);
    await expectLater(
        shelf.groupComics([first, volumes.last], target: 0), throwsStateError);
    expect((await bookDao.selectBookById(first.id)).groupId, first.groupId);
    await shelf.groupComics([first, second], target: 0);
    expect((await bookDao.selectBookById(first.id)).groupId, 0);

    container.read(searchQueryProvider.notifier).state = 'Liberty';
    final results = await container.read(searchResultProvider.future);
    expect(results.books.single.id, a.id);
    final job = LibrarySearch('Freedom');
    await job.run(() {});
    expect(job.done, 2);
    expect(job.skipped, isEmpty);
  });

  test('shelf search limits matches to the selected field', () async {
    const repository = SearchRepository();
    final title =
        await repository.search('Liberty', scope: LibrarySearchScope.title);
    expect(title.books.single.id, a.id);
    expect(
        (await repository.search('Liberty', scope: LibrarySearchScope.author))
            .books,
        isEmpty);
    expect(
        (await repository.search('Anx', scope: LibrarySearchScope.author))
            .books,
        hasLength(2));
    expect(
        (await repository.search('Anx', scope: LibrarySearchScope.notes)).books,
        isEmpty);
    expect((await repository.search('Anx')).books, hasLength(2));
  });

  test(
      'literal search keeps partial results, skips missing books and rejects replacements',
      () async {
    final job = LibrarySearch('  freedom  ');
    await job.run(() {
      if (job.done == 1) job.stop();
    });
    expect(job.stopped, isTrue);
    expect(job.count, 1);
    expect(job.results.length, 1);
    expect(job.semanticBooks, 0);
    expect((await BookIndex.instance.inventory()).length, 1);

    final hit = job.results.single.shown.single;
    expect((await hit.currentBook())?.id, hit.book.id);
    final other = hit.book.id == a.id ? b : a;
    await File(other.fileFullPath).copy(hit.book.fileFullPath);
    expect(await hit.currentBook(), isNull);
    await File(other.fileFullPath).delete();
    await bookDao.save(Book.mock().copyWith(id: -1, filePath: 'test.txt'));
    await bookDao.save(Book.mock()
        .copyWith(id: -1, filePath: 'deleted.epub', isDeleted: true));
    final broken = await add('Damaged', 'Test');
    await File(broken.fileFullPath).writeAsString('not an epub');
    await add('Empty', '');
    final second = LibrarySearch('Freedom', semantic: true);
    await second.run(() {});
    expect(second.failed, isFalse);
    expect(second.done, 5);
    expect(second.skipped.values, unorderedEquals(LibrarySkip.values));
    expect(
        second.results.single.shown.single.passage.text, contains('Freedom'));
    expect(second.semanticBooks, 0);
    expect(second.related, isEmpty);
  });

  test('load more and reject changed pages', () async {
    final multi = await add('Long',
        List.generate(8, (i) => '<h1>Chapter $i</h1><p>Example $i</p>').join());
    final search = LibrarySearch('Example');
    await search.run(() {});
    final result = search.results.single;
    expect(result.count, 8);
    expect(result.shown.length, 1);
    await Future.wait([result.more(), result.more()]);
    expect(result.shown.length, 6);
    await File(a.fileFullPath).copy(multi.fileFullPath);
    await expectLater(result.more(), throwsStateError);
  });

  final models = Platform.environment['ANX_TEST_MODELS'];
  test(
      'on-device model only uses complete indexes and keeps literal hits separate',
      () async {
    const channel = MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => root.path);
    final model = LocalModel.bge;
    await ModelInstall.instance.importFiles(model,
        [File('$models/bge/model.onnx'), File('$models/bge/tokenizer.json')]);
    expect(await LocalIndex.instance.start(a, model), isTrue);
    expect(await LocalIndex.instance.start(b, model), isTrue);
    await add('Without vectors', 'The personal side of freedom');
    final search = LibrarySearch('personal', semantic: true);
    await search.run(() {});
    expect(search.semanticBooks, 2);
    expect(search.results.length, 2);
    expect(search.related.single.excerpt.book.id, b.id);
    final plain = LibrarySearch('personal');
    await plain.run(() {});
    expect(plain.semanticBooks, 0);
    expect(plain.related, isEmpty);
    expect(plain.count, search.count);
  }, skip: models == null ? 'Set ANX_TEST_MODELS' : false);

  testWidgets('phone: search twice without thematic checkboxes or actions',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    Future<void> wait([int n = 6]) async {
      for (var i = 0; i < n; i++) {
        await t.pump(const Duration(milliseconds: 110));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 14)));
      }
    }

    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(f);
      await wait();
    }

    Future<void> until(Finder f) async {
      for (var i = 0; i < 20 && f.evaluate().isEmpty; i++) {
        await wait();
      }
      expect(f, findsWidgets);
    }

    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: SearchPage())));
    await wait();
    await tap(find.widgetWithText(ChoiceChip, 'Author'));
    await t.enterText(find.byType(TextField), 'Liberty');
    await until(find.text('Books'));
    expect(find.byType(BookItem), findsNothing);
    await tap(find.widgetWithText(ChoiceChip, 'Title'));
    await until(find.byType(BookItem));
    expect(t.widget<BookItem>(find.byType(BookItem)).book.id, a.id);
    await tap(find.widgetWithText(ChoiceChip, 'Notes'));
    expect(find.byType(BookItem), findsNothing);
    await tap(find.text('Full text'));
    await t.enterText(find.byType(TextField), 'personal');
    await wait();
    expect((await t.runAsync(() => BookIndex.instance.inventory())), isEmpty);
    await tap(find.text('Search'));
    await until(find.text('Books checked · 2/2'));
    expect(find.text('Liberty'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    await t.enterText(find.byType(TextField), 'hearing');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await wait();
    await until(find.text('Books checked · 2/2'));
    expect(find.text('Citizens'), findsOneWidget);
    expect(find.text('Liberty'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
    expect(find.text('Thematic reading'), findsNothing);
    expect(t.takeException(), isNull);
  });
}
