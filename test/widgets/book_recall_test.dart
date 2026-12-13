import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:anx_reader/widgets/ai/book_recall.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late Book book;
  late String boundary;
  final index = BookIndex.instance;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    dir = await Directory.systemTemp.createTemp('book-recall-');
    final old = documentPath;
    documentPath = dir.path;
    testCacheDirOverride = dir;
    addTearDown(() async {
      await index.remove(book.id);
      testCacheDirOverride = null;
      documentPath = old;
      await dir.delete(recursive: true);
    });
    book = Book.mock().copyWith(filePath: 'story.epub');
    final archive = Archive();
    for (final (name, value) in [
      (
        'META-INF/container.xml',
        '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>'
      ),
      (
        'package.opf',
        '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/><itemref idref="c"/></spine></package>'
      ),
      (
        'a.xhtml',
        '<html><head><title>First</title></head><body><p>Ann was a bookseller.</p></body></html>'
      ),
      (
        'b.xhtml',
        '<html><head><title>Second</title></head><body><p>Ann was a different woman.</p></body></html>'
      ),
      (
        'c.xhtml',
        '<html><head><title>Ending</title></head><body><p>Ann left at midnight.</p></body></html>'
      ),
    ]) {
      archive.addFile(ArchiveFile.string(name, value));
    }
    await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(archive));
    boundary = (await index.search(book, 'midnight')).single.locator;
  });
  final asked = <List<BookPassage>>[];
  Future<void> wait(WidgetTester t) async {
    for (var i = 0; i < 60; i++) {
      await t.pump(const Duration(milliseconds: 80));
      await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      if (i > 2 && find.byType(LinearProgressIndicator).evaluate().isEmpty)
        break;
    }
    await t.pumpAndSettle();
  }

  Future<void> show(WidgetTester t, String locator) async {
    asked.clear();
    await t.binding.setSurfaceSize(const Size(320, 680));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        locale: const Locale('en'),
        home: Scaffold(
            body: ListView(padding: const EdgeInsets.all(20), children: [
          BookRecallPanel(
              book: book,
              locator: locator,
              initialTerm: 'Ann',
              busy: false,
              onReset: () {},
              onAsk: (q, p) => asked.add(p)),
        ]))));
    await wait(t);
  }

  testWidgets('review local matches and exclude a namesake before asking',
      (t) async {
    await show(t, boundary);
    expect(asked, isEmpty);
    expect(find.byType(Checkbox), findsNWidgets(2));
    await t.tap(find.byType(Checkbox).last);
    await t.pumpAndSettle();
    final action = find.text('Review this person');
    await t.ensureVisible(action);
    await t.pumpAndSettle();
    await t.tap(action);
    await t.pumpAndSettle();
    expect(asked.single.single.text, 'Ann was a bookseller.');
    await t.enterText(find.byType(TextField), 'New');
    await t.pumpAndSettle();
    expect(find.byType(Checkbox), findsNothing);
    expect(t.takeException(), isNull);
  });
  testWidgets('invalid location does not search beyond the reader', (t) async {
    await show(t, 'bad');
    expect(find.textContaining('Reading position unavailable'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(asked, isEmpty);
  });
}
