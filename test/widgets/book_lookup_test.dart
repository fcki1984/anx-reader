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
