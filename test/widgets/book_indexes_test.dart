import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/book_indexes.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/passage_store.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late int first;
  late int second;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('index-list-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    Future<int> add(String title, String path) => bookDao
        .save(Book.mock().copyWith(id: -1, title: title, filePath: path));
    first = await add('Journal', 'journal.epub');
    second = await add('Atlas', 'atlas.pdf');
    await add('Unopened', 'third.epub');
    await add('Other format', 'audio.mp3');
    final store =
        PassageStore('${(await getAnxCacheDir()).path}/book_index.db');
    try {
      for (final id in [first, second]) {
        final key = '$id:sample';
        store.replace(key, const [
          BookPassage(
              text: 'Private text',
              chapter: 'Intro',
              locator: 'epubcfi(/6/2!/4,/2/1:0,/2/1:12)')
        ]);
        final batch = store.missingVectors(key, LocalModel.bge.key);
        store.saveVectors(key, LocalModel.bge.key, batch, [
          [1, 0]
        ]);
      }
    } finally {
      store.close();
    }
  });
  tearDown(() async {
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  testWidgets(
      'browse offline and confirm clearing just one book on a narrow phone',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      locale: const Locale('en'),
      home: const BookIndexesPage(model: null),
    ));
    Future<void> waitForScan() async {
      for (int i = 0; i < 80; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 100));
        if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty) break;
      }
      await tester.pumpAndSettle();
    }

    await waitForScan();
    expect(find.text('Unopened'), findsOneWidget);
    expect(find.text('Other format'), findsNothing);
    expect(find.text('Journal'), findsOneWidget);
    expect(find.text('Atlas'), findsOneWidget);
    expect(find.textContaining('BGE-small-zh-v1.5'), findsNWidgets(2));
    await tester.enterText(find.byType(TextField), 'journal');
    await tester.pumpAndSettle();
    expect(find.text('Atlas'), findsNothing);
    Future<void> clear() async {
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Clear local index'));
      await tester.pumpAndSettle();
    }

    await clear();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    final index = BookIndex.instance;
    final before = await tester.runAsync(() => index.inventory());
    expect(before!.keys, unorderedEquals([first, second]));
    await clear();
    await tester.tap(find.text('Clear local index'));
    await waitForScan();
    expect(find.text('Not indexed'), findsOneWidget);
    final after = await tester.runAsync(() => index.inventory());
    expect(after!.keys, [second]);
    expect(after[second]!.models, before[second]!.models);
    final books = await tester.runAsync(bookDao.selectNotDeleteBooks);
    expect(books, hasLength(4));
    await tester.tap(find.text('Build index'));
    await waitForScan();
    expect(find.textContaining('Download the book'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
