import 'dart:async';
import 'package:anx_reader/widgets/reading_page/semantic_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/book_lookup.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-lookup-');
    testDocumentsPathOverride = root.path;
    testCacheDirOverride = root;
    await Directory('${root.path}/databases').create();
    await initBasePath();
    await DBHelper().initDB();
    book = Book.mock().copyWith(filePath: 'letters.epub');
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
      'a.xhtml':
          '<html><head><title>Preface</title></head><body><p>The old letter was still sealed.</p></body></html>',
      'b.xhtml':
          '<html><head><title>Conclusion</title></head><body><p>The letter was opened at midnight.</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
  });
  tearDown(() async {
    await BookIndex.instance.remove(book.id);
    await DBHelper.close();
    testDocumentsPathOverride = null;
    testCacheDirOverride = null;
    await root.delete(recursive: true);
  });

  Future<void> wait(WidgetTester t) async {
    for (int i = 0; i < 80; i++) {
      await t.pump(const Duration(milliseconds: 100));
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      if (i >= 3 && find.byType(LinearProgressIndicator).evaluate().isEmpty)
        break;
    }
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label);
    await t.ensureVisible(target);
    await t.pumpAndSettle();
    await t.tap(target);
    await wait(t);
  }

  testWidgets('reading menu stays in place while 0, 50 and 100 percent load',
      (t) async {
    const model = LocalModel.e5;
    final key = (await t.runAsync(() => BookIndex.instance.ensure(book)))!;
    final passages =
        (await t.runAsync(() => BookIndex.instance.pending(key, model.key)))!;
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 750);
    addTearDown(t.view.reset);
    for (final step in [0, 1, 2]) {
      if (step != 0) {
        await t.runAsync(() => BookIndex.instance.cacheVectors(key, model.key, [
              passages[step - 1]
            ], [
              [1, 0]
            ]));
      }
      final gate = Completer<LocalModel?>();
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
          appBar: AppBar(actions: [
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert),
              itemBuilder: (context) => [
                const PopupMenuItem(value: 'copy', child: Text('复制本章内容')),
                PopupMenuItem(
                    value: 'index',
                    child: ReaderIndex(book: book, model: () => gate.future)),
              ],
            ),
          ]),
        ),
      ));
      await t.pumpAndSettle();
      await t.tap(find.byIcon(Icons.more_vert));
      await t.pumpAndSettle();
      final item = find.byType(PopupMenuItem<String>).last;
      final before = t.getRect(item);
      gate.complete(model);
      await wait(t);
      expect(find.text('${step * 50}%').hitTestable(), findsOneWidget);
      expect(t.getRect(item), before, reason: 'progress step $step');
      expect(t.takeException(), isNull);
      await t.tap(item);
      await t.pumpAndSettle();
    }
  });

  testWidgets(
      'menu and dialog read the current edition and model without indexing',
      (t) async {
    const model = LocalModel.e5;
    final key = (await t.runAsync(() => BookIndex.instance.ensure(book)))!;
    final passages =
        (await t.runAsync(() => BookIndex.instance.pending(key, model.key)))!;
    expect(passages, hasLength(2));
    await t.runAsync(() => BookIndex.instance.cacheVectors(key, model.key, [
          passages.first
        ], [
          [1, 0]
        ]));
    Future<void> show({bool dialog = false}) async {
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: ReaderIndex(
                key: UniqueKey(),
                book: book,
                dialog: dialog,
                model: () async => model)),
      ));
      await wait(t);
    }

    await show();
    expect(find.textContaining('50%'), findsOneWidget);
    await show(dialog: true);
    expect(find.text('50% · 1 / 2'), findsOneWidget);
    expect(find.text('Resume indexing'), findsOneWidget);
    await t.runAsync(() => BookIndex.instance.cacheVectors(key, model.key, [
          passages.last
        ], [
          [0, 1]
        ]));
    await show(dialog: true);
    expect(find.text('100% · 2 / 2'), findsOneWidget);
    expect(find.text('Resume indexing'), findsNothing);
    expect(t.takeException(), isNull);
  });

  for (final allowQuote in [true, false]) {
    testWidgets(
        'local lookup previews in place and respects quoting permission $allowQuote',
        (t) async {
      await t.binding.setSurfaceSize(const Size(320, 680));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(MaterialApp(
          localizationsDelegates: L10n.localizationsDelegates,
          supportedLocales: L10n.supportedLocales,
          locale: const Locale('en'),
          home: Scaffold(
              body: BookLookup(
                  book: book,
                  allowQuote: allowQuote,
                  onOpen: (_) => fail('unexpected jump')))));
      await t.pumpAndSettle();
      expect(find.text('Keyword'), findsOneWidget);
      final modes = t.widget<SegmentedButton<ReaderSearchMode>>(
          find.byType(SegmentedButton<ReaderSearchMode>));
      expect(modes.segments.first.enabled, isTrue);
      expect(modes.segments.last.enabled, isFalse);
      await t.tap(find.text('Semantic search'));
      await t.pumpAndSettle();
      expect(
          t
              .widget<SegmentedButton<ReaderSearchMode>>(
                  find.byType(SegmentedButton<ReaderSearchMode>))
              .selected,
          {ReaderSearchMode.keyword});
      expect(find.text('Reading guide'), findsNothing);
      expect(find.text('Ask this book'), findsNothing);
      await t.enterText(find.byType(TextField), 'sealed');
      await t.testTextInput.receiveAction(TextInputAction.search);
      await wait(t);
      expect(find.byType(ListTile), findsOneWidget);
      await t.tap(find.byType(ListTile));
      await wait(t);
      expect(find.text('Add excerpt to chat'),
          allowQuote ? findsOneWidget : findsNothing);
      await tap(t, 'View chapter');
      expect(find.text('The old letter was still sealed.'), findsOneWidget);
      expect(find.textContaining('opened at midnight'), findsNothing);
      await t.pageBack();
      await wait(t);
      expect(find.text('View chapter'), findsOneWidget);
      Navigator.of(t.element(find.text('View chapter'))).pop();
      await wait(t);
      expect(find.text('sealed'), findsOneWidget);
      expect(t.takeException(), isNull);
    });
  }
}
