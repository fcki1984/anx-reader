import 'dart:async';
import 'package:anx_reader/widgets/reading_page/semantic_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/page/settings_page/book_indexes.dart';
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
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../fixtures/embedding_bench/sample_book.dart';

class _LocalFiles extends PathProviderPlatform {
  _LocalFiles(this.dir);
  final Directory dir;
  @override
  Future<String?> getApplicationSupportPath() async => dir.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Book book;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    root = await Directory.systemTemp.createTemp('reader-lookup-');
    final original = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _LocalFiles(root);
    addTearDown(() => PathProviderPlatform.instance = original);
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
      if (i >= 3 &&
          find.byType(CircularProgressIndicator).evaluate().isEmpty &&
          t
              .widgetList<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator))
              .every((indicator) => indicator.value != null)) {
        break;
      }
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

  testWidgets(
      'index dialog offers settings for a missing model and reports stale or missing books',
      (t) async {
    final index = BookIndex.instance;
    const model = LocalModel.bge;
    Future<void> show(LocalModel? selected) async {
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => showDialog<void>(
                        context: context,
                        builder: (_) => ReaderIndex(
                            book: book,
                            dialog: true,
                            model: () async => selected)),
                    child: const Text('Index menu')))),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Index menu'));
      await wait(t);
    }

    await show(null);
    expect(find.textContaining('Install a local model'), findsOneWidget);
    await t.tap(find.text('Book indexes & search'));
    await t.pump();
    await wait(t);
    expect(find.text('Keyword'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(find.text('Index menu').hitTestable(), findsOneWidget);
    await t.runAsync(() async {
      final key = await index.ensure(book);
      final batch = await index.pending(key, model.key);
      await index.cacheVectors(key, model.key, batch, [
        for (final _ in batch) [1, 0]
      ]);
    });
    await show(LocalModel.e5);
    expect(find.textContaining('different model'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    writeEpub(book.fileFullPath, '<p>New edition</p>');
    await show(model);
    expect(find.textContaining('book has changed'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.runAsync(() => File(book.fileFullPath).delete());
    await show(model);
    expect(find.textContaining('Download the book'), findsOneWidget);
    expect(find.text('Build index'), findsNothing);
    expect(t.takeException(), isNull);
  });

  testWidgets('disabled semantic mode keeps the precise reason while typing',
      (t) async {
    Future<void> check(String message) async {
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: BookLookup(
                key: UniqueKey(), book: book, onOpen: (_) => fail('jump'))),
      ));
      await wait(t);
      expect(find.textContaining(message), findsOneWidget);
      await t.enterText(find.byType(TextField), 'a query');
      await wait(t);
      expect(find.textContaining(message), findsOneWidget);
      expect(
          t
              .widget<SegmentedButton<ReaderSearchMode>>(
                  find.byType(SegmentedButton<ReaderSearchMode>))
              .segments
              .last
              .enabled,
          isFalse);
    }

    await check('Install a local model');
    await (await SharedPreferences.getInstance())
        .setBool(localSemanticKey, false);
    await check('Keyword only is on');
    await t.runAsync(() => File(book.fileFullPath).delete());
    await check('Download the book');
  });

  final modelRoot = Platform.environment['ANX_TEST_MODELS'];
  for (final model in LocalModel.values) {
    testWidgets(
        '${model.name} closing the index page detaches its view and releases the real worker after the requested build',
        (t) async {
      final job = LocalIndex.instance;
      final index = BookIndex.instance;
      final before = ProcessInfo.currentRss;
      await t.runAsync(() async {
        final modelDir = await ModelInstall.instance.directory(model);
        await modelDir.create(recursive: true);
        for (final name in ['model.onnx', 'tokenizer.json']) {
          await File('$modelRoot/${model.name}/$name')
              .copy('${modelDir.path}/$name');
        }
        writeEpub(book.fileFullPath, '<p>${"雨夜河边的人们回想起旧事。" * 600}</p>');
        book.id = await bookDao.save(book.copyWith(id: -1));
      });
      await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: Builder(
                builder: (context) => TextButton(
                    onPressed: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                            builder: (_) => BookIndexesPage(model: model))),
                    child: const Text('Shelf')))),
      ));
      await t.pumpAndSettle();
      await t.tap(find.text('Shelf'));
      Future<void> until(bool Function() finished) async {
        for (int i = 0; i < 2000 && !finished(); i++) {
          await t.pump(const Duration(milliseconds: 20));
          await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)));
        }
        expect(finished(), isTrue);
      }

      await until(() => find.text('Build index').evaluate().isNotEmpty);
      await t.pumpAndSettle();
      await t.ensureVisible(find.text('Build index'));
      await t.tap(find.text('Build index'));
      await until(() => LocalEncoder.liveWorkers == 1);
      expect(job.busy, isTrue);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byType(BookIndexesPage), findsNothing);
      expect(find.text('Shelf').hitTestable(), findsOneWidget);
      final exit = ProcessInfo.currentRss;
      final live = LocalEncoder.liveWorkers;
      await until(() => !job.busy);
      expect(LocalEncoder.liveWorkers, 0);
      expect(job.failed, isFalse);
      final ready = await t.runAsync(() => ReaderMatches.semanticReady(book));
      expect(ready, isTrue);
      expect(job.done, job.total);
      expect(job.total, greaterThan(0));
      expect(
          (await t.runAsync(() => index.inventory(bookId: book.id)))![book.id]!
              .models[model.key],
          job.total);
      String mib(int n) => (n / 1048576).toStringAsFixed(1);
      stdout.writeln(
          '${model.name} page RSS (MiB) before=${mib(before)} closed=${mib(exit)} active=$live released=${mib(ProcessInfo.currentRss)} active=${LocalEncoder.liveWorkers}');
      expect(t.takeException(), isNull);
    }, timeout: const Timeout(Duration(minutes: 2)), skip: modelRoot == null);
  }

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
