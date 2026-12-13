import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/thematic_reading_page.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/thematic_reading.dart';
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
      'equal chapter names and locations resolve in the right file or fail closed',
      () async {
    final left = await findTopicPassages(a, 'personal');
    final right = await findTopicPassages(b, 'hearing');
    expect(left.passages.single.locator, right.passages.single.locator);
    expect((await resolveTopicBook(left.book))!.id, a.id);
    expect((await resolveTopicBook(right.book))!.id, b.id);
    await File(a.fileFullPath).copy(b.fileFullPath);
    expect(await resolveTopicBook(right.book), isNull);
    expect((await resolveTopicBook(left.book))!.id, a.id);
  });

  testWidgets(
      'phone: keyword search, explicit consent, paired answer and history',
      (t) async {
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final previous = HttpOverrides.current;
    HttpOverrides.global = null;
    final server = (await t
        .runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });
    final calls = <String>[];
    server.listen((req) async {
      calls.add(await utf8.decoder.bind(req).join());
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'status': 'completed',
        'output_text': jsonEncode({
          'points': [
            {
              'text': 'Each author values a different guarantee.',
              'a': 1,
              'b': 1,
              'quoteA': 'personal choice',
              'quoteB': 'fair hearing'
            }
          ]
        })
      }));
      await req.response.close();
    });
    Prefs().saveAiProviders([
      AiProvider(
          id: 'local',
          title: 'Local',
          protocol: AiProtocol.responses,
          model: 'test',
          url: 'http://127.0.0.1:${server.port}/v1',
          apiKeys: const [AiApiKey(id: 'k', key: 'test')])
    ]);
    await t.pumpWidget(const ProviderScope(
        child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: Locale('en'),
            home: ThematicReadingPage())));
    Future<void> wait([int n = 5]) async {
      for (int i = 0; i < n; i++) {
        await t.pump(const Duration(milliseconds: 120));
        await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 12)));
      }
    }

    Future<void> tap(Finder f) async {
      await t.ensureVisible(f);
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(f);
      await wait();
    }

    await wait();
    await t.enterText(find.byType(TextField).first, 'Freedom');
    await tap(find.text('Choose the first book'));
    await tap(find.text('Liberty').last);
    await tap(find.text('Choose the second book'));
    expect(
        find.descendant(
            of: find.byType(ListView), matching: find.text('Liberty')),
        findsNothing);
    await tap(find.text('Citizens').last);
    await tap(find.text('Use different search terms'));
    await t.enterText(find.byType(TextField).at(1), 'personal');
    await t.enterText(find.byType(TextField).last, 'hearing');
    await tap(find.text('Find passages locally'));
    for (int i = 0; i < 15 && find.byType(Checkbox).evaluate().isEmpty; i++) {
      await wait();
    }
    expect(find.byType(Checkbox), findsNWidgets(2));
    await tap(find.byType(Checkbox).first);
    expect(
        t
            .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Compare with AI'))
            .onPressed,
        isNull);
    await tap(find.byType(Checkbox).first);
    await tap(find.text('Compare with AI'));
    expect(calls, isEmpty);
    await tap(find.descendant(
        of: find.byType(AlertDialog), matching: find.text('Cancel')));
    expect(calls, isEmpty);
    await tap(find.text('Compare with AI'));
    await tap(find.text(
        L10n.of(t.element(find.byType(AlertDialog))).inlineCompanionSend));
    for (int i = 0;
        i < 30 &&
            find.textContaining('Saved to your AI chats').evaluate().isEmpty;
        i++) {
      await wait();
    }
    expect(calls, hasLength(1));
    expect(calls.single, contains('personal choice'));
    expect(calls.single, contains('fair hearing'));
    expect(calls.single, isNot(contains('Liberty.epub')));
    expect(find.textContaining('Saved to your AI chats'), findsOneWidget);
    final history = await t.runAsync(AiHistoryStore.readHistory);
    expect(history!.single.evidence[1]!.citations, hasLength(2));
    await tap(find.textContaining('[2] Citizens'));
    await wait(12);
    expect(find.text('Go to source'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
}
