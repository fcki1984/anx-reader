import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/book_evidence_view.dart';
import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart' as provider;

Future<Book> _epub() async {
  final book = Book.mock().copyWith(
      id: -1,
      title: 'Footnote and resume',
      readingPercentage: 0,
      filePath: 'file/ci-citation.epub');
  final zip = Archive();
  for (final entry in {
    'mimetype': 'application/epub+zip',
    'META-INF/container.xml':
        '<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles></container>',
    'book.opf':
        '<package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
    'a.xhtml':
        '<html xmlns="http://www.w3.org/1999/xhtml"><body><p>The letter was sealed. <a role="doc-noteref" href="b.xhtml#note">[1]</a></p></body></html>',
    'b.xhtml':
        '<html xmlns="http://www.w3.org/1999/xhtml"><body><p id="note">The letter was opened at midnight.</p></body></html>',
  }.entries) {
    zip.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  await File(book.fileFullPath).writeAsBytes(ZipEncoder().encode(zip));
  book.id = await bookDao.insertBook(book);
  return book;
}

// Runs after the background audio test initializes the app's audio service.
// Both readers use the real database, platform views and reader routes.
void registerReaderResumeTest(Book Function() pdfBook) {
  testWidgets('Reader Back, cross-book citation, explicit resume and reopen',
      (t) async {
    final server = Server();
    await server.start(portOverride: 0);
    addTearDown(server.stop);
    final epub = await _epub();
    final pdf = (await bookDao.selectBookById(pdfBook().id)).copyWith(
        lastReadPosition: PdfLocator.encodePageCfi(1), readingPercentage: 0);
    await bookDao.updateBook(pdf);

    WidgetRef? mountedShelf;
    await t.pumpWidget(ProviderScope(
        child: provider.ChangeNotifierProvider<Prefs>.value(
            value: Prefs(),
            child: MaterialApp(
              navigatorKey: navigatorKey,
              navigatorObservers: [FlutterSmartDialog.observer],
              builder: FlutterSmartDialog.init(),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              locale: const Locale('en'),
              home: Consumer(builder: (ctx, ref, _) {
                mountedShelf = ref;
                AnxToast.init(ctx);
                return const Scaffold(body: Text('Test shelf'));
              }),
            ))));
    Future<void> wait(String label, FutureOr<bool> Function() ready) async {
      for (var i = 0; i < 120; i++) {
        await t.pump(const Duration(milliseconds: 150));
        if (await ready()) return;
      }
      fail('Timed out waiting for $label');
    }

    // MaterialApp loads the deferred locale before mounting its home route.
    // A pumpWidget alone can return while the first frame is still empty.
    await wait(
        'mounted shelf',
        () =>
            mountedShelf != null &&
            find.text('Test shelf').evaluate().isNotEmpty);
    final shelf = mountedShelf!;

    Future<void> open(Book book) async {
      final current = await bookDao.selectBookById(book.id);
      unawaited(pushToReadingPage(shelf, shelf.context, current));
      await wait(
          'open ${book.title}',
          () => book.isPdf
              ? find.byType(PdfReadingPage).evaluate().isNotEmpty &&
                  shelf.read(currentReadingProvider).chapterTotalPages == 3
              : epubPlayerKey.currentState?.ready == true);
    }

    Future<void> close() async {
      await navigatorKey.currentState!.maybePop();
      await wait(
          'return to shelf',
          () =>
              find.text('Test shelf').evaluate().isNotEmpty &&
              epubPlayerKey.currentState == null &&
              find.byType(PdfReadingPage).evaluate().isEmpty);
      await t.pump(const Duration(milliseconds: 400));
    }

    Future<void> tapText(String label) async {
      await wait(label, () => find.text(label).evaluate().isNotEmpty);
      final button = find.text(label).first;
      await t.pump(const Duration(milliseconds: 500));
      await t.ensureVisible(button);
      await wait(label, () => button.hitTestable().evaluate().isNotEmpty);
      await t.tap(button);
      await t.pump(const Duration(milliseconds: 500));
    }

    Future<void> cite(Book book, String needle, {bool chapter = false}) async {
      final matches = await BookIndex.instance.search(book, needle);
      final passage = matches.firstWhere((p) => p.text.contains(needle));
      final citation = BookCitation.match(1, passage, needle, source: (
        title: book.title,
        fingerprint: await topicFingerprint(book)
      ));
      final before = (await bookDao.selectBookById(book.id)).lastReadPosition;
      unawaited(showModalBottomSheet<void>(
          context: navigatorKey.currentContext!,
          builder: (_) =>
              SafeArea(child: TopicCitationButton(citation: citation))));
      await wait(
          'citation button',
          () => find
              .byType(TopicCitationButton)
              .hitTestable()
              .evaluate()
              .isNotEmpty);
      await t.pump(const Duration(milliseconds: 600));
      await t.tap(find.byType(TopicCitationButton));
      if (chapter) {
        await tapText('View chapter');
        await wait('chapter sheet',
            () => find.byType(SourceChapter).evaluate().isNotEmpty);
      }
      await wait('citation preview',
          () => find.text('Continue reading here').evaluate().isNotEmpty);
      expect((await bookDao.selectBookById(book.id)).lastReadPosition, before);
      await tapText('Continue reading here');
    }

    await open(epub);
    final reader = epubPlayerKey.currentState!;
    final web = reader.webViewController;
    await wait('first EPUB section', () => reader.cfi.isNotEmpty);
    final original = reader.cfi;
    await web.execute(
        'reader.view.renderer.getContents()[0].doc.querySelector("a").click()');
    await wait(
        'visible footnote',
        () async =>
            await web.evaluate(
                'document.getElementById("footnote-dialog").style.display === "block"') ==
            true);
    await t.pump(const Duration(milliseconds: 400));
    debugPrint('ANX_FOOTNOTE_BACK');
    await wait('Back dismisses only footnote',
        () async => reader.mounted && !await reader.isFootNoteOpen());
    expect(reader.cfi, original);
    expect(epubPlayerKey.currentState, same(reader));
    debugPrint(
        'Android reader: PASS Back closes the footnote and keeps the EPUB position');

    await cite(pdf, 'LEFT_COL_SECOND_LINE');
    Future<bool> pageTwoSaved() async =>
        PdfLocator.extractPageNumber(
            (await bookDao.selectBookById(pdf.id)).lastReadPosition) ==
        2;
    await wait('native PDF saved at citation', pageTwoSaved);
    expect((await bookDao.selectBookById(epub.id)).lastReadPosition, original);
    await close();
    await open(pdf);
    expect(shelf.read(currentReadingProvider).chapterCurrentPage, 2);
    debugPrint(
        'Android reader: PASS EPUB to PDF citation and reopen at page 2');

    await cite(epub, 'midnight', chapter: true);
    Future<bool> secondChapter() async {
      final state = epubPlayerKey.currentState;
      return state != null &&
          state.ready &&
          await state.webViewController.evaluate(
                  'reader.view.renderer.getContents()[0].index === 1') ==
              true;
    }

    await wait('EPUB second chapter', secondChapter);
    await wait('EPUB saved at citation', () async {
      final saved = (await bookDao.selectBookById(epub.id)).lastReadPosition;
      return saved.isNotEmpty && saved != original;
    });
    await close();
    expect((await bookDao.selectBookById(epub.id)).lastReadPosition,
        isNot(original));
    expect(await pageTwoSaved(), isTrue);
    await open(epub);
    await wait('reopen second chapter', secondChapter);
    await close();
    debugPrint(
        'Android reader: PASS PDF to EPUB chapter preview, resume and reopen');
    await t.pumpWidget(const SizedBox.shrink());
  });
}
