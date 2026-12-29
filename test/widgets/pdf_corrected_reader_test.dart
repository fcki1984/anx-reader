import 'dart:io';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/book_index/cloud_library_search.dart';
import 'package:crypto/crypto.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_drawer.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'pdf_motion_fixture.dart';

void main() {
  final fixture = PdfMotionFixture();
  testWidgets(
      'one correction drives in-book search, reflow, quoted text and return to the OCR page',
      (t) async {
    (await fixture.mountReader(t, const Size(800, 600))).value = true;
    final book = fixture.book;
    final key = (await t.runAsync(() => BookIndex.instance.ensure(book)))!;
    final hash = key.split(':').last;
    final store = OcrStore(hash);
    await t
        .runAsync(() => bookDao.backfillBookMd5(book.id, book.filePath, hash));
    book.md5 = hash;
    const fixed = '江上云影清晰可见';
    const newer = '江上新月清晰可见';
    const crop = '框选识别的片段';
    Future<void> save(int page, String text, {bool partial = false}) async {
      await t.runAsync(() => store.save(
          page, [OcrLine(text: text, box: Rect.zero)],
          corrected: true, partial: partial));
    }

    await save(1, fixed);
    await save(3, crop, partial: true);
    final target = (await t.runAsync(() async {
      final sha = (await sha256.bind(File(book.fileFullPath).openRead()).first)
          .toString();
      final hit = CloudPassage.parse({
        'entityType': 'passage',
        'bookKey': 'md5:$hash',
        'fileSha256': sha,
        'title': book.title,
        'chapter': '第 3 页',
        'format': 'pdf',
        'locator': PdfLocator.encodePageCfi(3),
        'preview': crop,
      }, literal: crop)!;
      final edition = (await hit.localBook())!;
      expect(edition.id, book.id);
      return hit.resolve(edition);
    }))!;
    expect(PdfLocator.decodeOcrAnchor(target.locator)?.partial, true);
    try {
      navigatorKey.currentState!.push(ReaderRoute<void>(
          cover: null,
          paper: Colors.white,
          builder: (_) => PdfReadingPage(book: book, initialThemes: const [])));
      final viewer = find.byType(PdfViewer);
      PdfViewerController pdf() => t.widget<PdfViewer>(viewer).controller!;
      await waitForPdf(
          t,
          () =>
              viewer.evaluate().isNotEmpty &&
              pdf().isReady &&
              pdf().visibleRenderState.value == PdfVisibleRenderState.ready);
      Future<void> settle() async {
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        await t.pump();
      }

      await settle();
      await t.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle();
      await t.tap(find.byIcon(Icons.toc));
      await settle();
      final drawer = t.widget<PdfDrawer>(find.byType(PdfDrawer));
      drawer.onStartSearch('江上云影');
      await waitForPdf(t, () => drawer.searchSession.isSearchComplete);
      final match = drawer.searchSession.matches.single;
      expect(match.pageNumber, 1);
      expect(match.text, '江上云影');
      expect(match.bounds.isEmpty, true);
      drawer.onStartSearch('E2E_SEARCH_TOKEN');
      await waitForPdf(t, () => drawer.searchSession.isSearchComplete);
      expect(drawer.searchSession.matches, isEmpty);
      drawer.onStartSearch(crop);
      await waitForPdf(t, () => drawer.searchSession.isSearchComplete);
      expect(drawer.searchSession.matches.single.pageNumber, 3);
      await t.binding.handlePopRoute();
      await settle();
      if (find.byIcon(Icons.color_lens).evaluate().isEmpty) {
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await settle();
      }
      await t.tap(find.byIcon(Icons.color_lens));
      await settle();
      t.widget<PdfStylePanel>(find.byType(PdfStylePanel)).onOpenReflow();
      await waitForPdf(
          t,
          () => find
              .textContaining(fixed, findRichText: true)
              .evaluate()
              .isNotEmpty);
      final reflow = find.byType(PdfReflowSheet);
      expect(
          await t.runAsync(
              () => t.widget<PdfReflowSheet>(reflow).loadPageParagraphs(3)),
          isEmpty);
      await save(1, newer);
      await waitForPdf(
          t,
          () => find
              .textContaining(newer, findRichText: true)
              .evaluate()
              .isNotEmpty);
      expect(find.textContaining(fixed, findRichText: true), findsNothing);
      final ask = find.descendant(
          of: reflow, matching: find.byIcon(Icons.auto_awesome));
      await t.tap(ask);
      await settle();
      final chat = t.widget<AiChatStream>(find.byType(AiChatStream));
      expect(chat.initialQuoteContext?.selectedText, contains(newer));
      chat.onOpenPassage!(target);
      await waitForPdf(
          t, () => pdf().pageNumber == 3 && reflow.evaluate().isEmpty);
      expect(t.takeException(), isNull);
    } finally {
      await disposePdfReader(t);
    }
  });
}
