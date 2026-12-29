import 'dart:async';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_selection.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/widgets/context_menu/search_menu.dart';
import 'package:anx_reader/widgets/context_menu/translation_menu.dart';
import 'package:anx_reader/widgets/reading_page/reader_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:pdfrx/pdfrx.dart';
import 'pdf_motion_fixture.dart';
import 'reader_history_fixture.dart';

// Exercise the real popup controls without starting a browser or sending a query.
class _WebPlatform extends InAppWebViewPlatform {
  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
          PlatformInAppWebViewWidgetCreationParams params) =>
      _WebView(params);
}

class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

void main() {
  final fixture = PdfMotionFixture(page: 2, secondPage: '''
BT /F1 30 Tf 90 600 Td (ALPHA) Tj ET
BT /F1 30 Tf 90 400 Td (BRAVO) Tj ET
BT /F1 30 Tf 90 180 Td (CHARLIE) Tj ET
''');
  final viewer = find.byType(PdfViewer);
  final menu = find.byType(PdfContextMenuOverlay);
  final field = find.descendant(of: menu, matching: find.byType(TextField));
  final translate = find.byType(TranslationMenu);
  final search = find.byType(SearchMenu);
  final save = find.descendant(
      of: menu, matching: find.byIcon(EvaIcons.checkmark_circle_2_outline));
  const ocrLine =
      OcrLine(text: 'Synthetic OCR', box: Rect.fromLTRB(.43, .48, .86, .54));
  const region = Rect.fromLTRB(.46, .29, .72, .36);
  const hash = 'synthetic-selection';

  Future<PdfViewerController> open(WidgetTester t, {bool auto = false}) async {
    (await fixture.mountReader(t, const Size(1250, 900))).value = true;
    final original = InAppWebViewPlatform.instance;
    InAppWebViewPlatform.instance = _WebPlatform();
    addTearDown(() {
      if (original != null) InAppWebViewPlatform.instance = original;
    });
    final book = fixture.book
        .copyWith(md5: hash, lastReadPosition: PdfLocator.encodePageCfi(2));
    Prefs().autoMarkSelection = auto;
    // Model an unavailable translation service. TranslationMenu renders the
    // real failure panel immediately, without configuring any credentials.
    Prefs().translateService = TranslateService.bingWeb;
    expect(Prefs().removeTranslationService(TranslateService.deepl), isTrue);
    await Prefs().prefs.setString('translateService', 'deepl');
    expect(Prefs().translateService.isRemoved, isTrue);
    Prefs().savePdfConfigForBook(
        book.id, const PdfConfig(viewMode: PdfViewMode.horizontalScroll));
    navigatorKey.currentState!.push(ReaderRoute<void>(
        cover: null,
        paper: Colors.white,
        builder: (_) => PdfReadingPage(book: book, initialThemes: const [])));
    await t.pump();
    PdfViewerController c() => t.widget<PdfViewer>(viewer).controller!;
    await waitForPdf(
        t,
        () =>
            viewer.evaluate().isNotEmpty &&
            c().isReady &&
            c().pageNumber == 2 &&
            c().visibleRenderState.value == PdfVisibleRenderState.ready);
    await t.pump(const Duration(milliseconds: 400));
    await t.pump();
    expect(find.byType(PdfTopAppBar), findsNothing);
    return c();
  }

  Future<void> close(WidgetTester t) async {
    await disposePdfReader(t);
    await settleReaderHistory(t);
  }

  Offset screen(WidgetTester t, PdfViewerController c, Offset relative) {
    final box = c.layout.pageLayouts[1];
    return t.renderObject<RenderBox>(viewer).localToGlobal(
        c.documentToLocal(box.topLeft + relative.scale(box.width, box.height)));
  }

  Future<void> select(
      WidgetTester t, PdfViewerController c, String word) async {
    final page = c.pages[1];
    final text =
        (await t.runAsync(() => page.loadStructuredText(ensureLoaded: true)))!;
    final fragment = text.fragments.singleWhere((f) => f.text.trim() == word);
    final rect = fragment.bounds
        .toRectInDocument(page: page, pageRect: c.layout.pageLayouts[1]);
    await t.longPressAt(t
        .renderObject<RenderBox>(viewer)
        .localToGlobal(c.documentToLocal(rect.center)));
    await waitForPdf(t, () => menu.evaluate().isNotEmpty);
    expect(t.widget<PdfContextMenuOverlay>(menu).selectedText, word);
    expect(c.textSelectionDelegate.hasSelectedText, isTrue);
  }

  Future<void> action(WidgetTester t, String label) async {
    final button = find.descendant(of: menu, matching: find.text(label));
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await t.pump();
  }

  Future<void> back(WidgetTester t, {bool escape = false}) async {
    if (escape) {
      await t.sendKeyEvent(LogicalKeyboardKey.escape);
    } else {
      await t.binding.handlePopRoute();
    }
    await t.pump();
    await t.pump(const Duration(milliseconds: 320));
  }

  Future<void> verifyLayers(WidgetTester t, PdfViewerController c,
      {bool escape = false}) async {
    final first = t.widget<PdfContextMenuOverlay>(menu);
    final initial = t.getRect(viewer);
    final l = L10n.of(t.element(menu));
    await action(t, l.selectionTranslate);
    expect(translate, findsOneWidget);
    await back(t, escape: escape);
    expect(translate, findsNothing);
    expect(menu, findsOneWidget,
        reason: 'First Back should keep the selected text and its menu');
    expect(t.widget<PdfContextMenuOverlay>(menu).anchorCfi, first.anchorCfi);
    await action(t, l.contextMenuSearch);
    expect(t.widget<SearchMenu>(search).query, first.selectedText);
    await back(t, escape: escape);
    expect(search, findsNothing);
    expect(t.widget<PdfContextMenuOverlay>(menu).anchorCfi, first.anchorCfi);
    await action(t, l.selectionExplain);
    expect(translate, findsOneWidget);
    // Go back before the deferred explanation request can start.
    await back(t, escape: escape);
    expect(translate, findsNothing);
    expect(t.widget<PdfContextMenuOverlay>(menu).anchorCfi, first.anchorCfi);
    expect(t.getRect(viewer), initial);
    expect(c.pageNumber, 2);
  }

  for (final windows in [false, true]) {
    testWidgets(
        'PDF text selection keeps the original range after ${windows ? "Escape" : "Back"}',
        (t) async {
      final c = await open(t);
      try {
        await select(t, c, 'ALPHA');
        await verifyLayers(t, c, escape: windows);
        expect(c.textSelectionDelegate.hasSelectedText, isTrue);
        if (!windows) {
          await t.drag(find.byKey(const Key('anchorB')), const Offset(-48, 0));
          await waitForPdf(
              t,
              () =>
                  menu.evaluate().isNotEmpty &&
                  t.widget<PdfContextMenuOverlay>(menu).selectedText !=
                      'ALPHA');
          expect(c.textSelectionDelegate.hasSelectedText, isTrue);
        }
        await back(t, escape: windows);
        expect(menu, findsNothing);
        expect(c.textSelectionDelegate.hasSelectedText, isFalse);
        expect(c.pageNumber, 2);
      } finally {
        await close(t);
      }
    },
        variant: TargetPlatformVariant.only(
            windows ? TargetPlatform.windows : TargetPlatform.android));
  }

  testWidgets('PDF OCR handles remain draggable after a result is dismissed',
      (t) async {
    final c = await open(t);
    try {
      await t.runAsync(() async {
        // Match the actual fixture bytes even if stale metadata accompanies it.
        final key = await BookIndex.instance.fileKey(fixture.book);
        await OcrStore(key.split(':').last).save(2, const [ocrLine]);
      });
      await t.longPressAt(screen(t, c, ocrLine.box.center));
      await waitForPdf(t, () => menu.evaluate().isNotEmpty);
      expect(t.widget<PdfContextMenuOverlay>(menu).isOcr, isTrue);
      await verifyLayers(t, c);
      final handle = find.descendant(
          of: find.byType(PdfOcrSelectionOverlay),
          matching: find.byKey(const ValueKey(false)));
      await t.drag(handle, const Offset(-100, 0));
      await t.pump();
      expect(t.widget<PdfContextMenuOverlay>(menu).selectedText,
          isNot(ocrLine.text));
      await back(t);
      expect(menu, findsNothing);
      expect(c.pageNumber, 2);
    } finally {
      await close(t);
    }
  });

  testWidgets(
      'PDF existing annotation survives result switches without writing the draft',
      (t) async {
    final now = DateTime(2024);
    final anchor = PdfLocator.encodeRegionAnchor(
        pageNumber: 2,
        left: region.left,
        top: region.top,
        right: region.right,
        bottom: region.bottom);
    final note = BookNote(
        bookId: fixture.book.id,
        content: 'Existing label',
        cfi: anchor,
        chapter: 'Two',
        type: 'underline',
        color: '00FF00',
        readerNote: 'Existing text',
        createTime: now,
        updateTime: now);
    final id = (await t.runAsync(() => bookNoteDao.save(note)))!;
    final c = await open(t);
    try {
      await t.tapAt(screen(t, c, region.center));
      await waitForPdf(t, () => field.evaluate().isNotEmpty);
      expect(t.widget<PdfContextMenuOverlay>(menu).existingNoteId, id);
      await t.enterText(field, 'Draft for this range');
      await verifyLayers(t, c);
      expect(
          t.widget<TextField>(field).controller!.text, 'Draft for this range');
      await action(t, L10n.of(t.element(menu)).pdfWriteAnnotation);
      await t.pump(const Duration(milliseconds: 350));
      expect(
          t.widget<TextField>(field).controller!.text, 'Draft for this range');
      final stored =
          (await t.runAsync(() => bookNoteDao.selectBookNoteById(id)))!;
      expect(stored.readerNote, 'Existing text');
      expect(stored.updateTime, now);
      await back(t);
      expect(menu, findsNothing);
      await t.tapAt(screen(t, c, region.center));
      await waitForPdf(t, () => field.evaluate().isNotEmpty);
      expect(t.widget<TextField>(field).controller!.text, 'Existing text');
      await t.enterText(field, 'Confirmed edit');
      await verifyLayers(t, c, escape: true);
      await t.tap(save);
      await waitForPdf(t, () => menu.evaluate().isEmpty);
      final updated = (await t.runAsync(() => bookNoteDao
              .selectBookNoteByCfiAndBookId(anchor, fixture.book.id)))!
          .single;
      expect(updated.id, id);
      expect(updated.readerNote, 'Confirmed edit');
      expect(updated.type, 'underline');
      expect(updated.color, '00FF00');
    } finally {
      await close(t);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('PDF waits for save before creating a handwritten annotation',
      (t) async {
    final c = await open(t);
    try {
      await select(t, c, 'BRAVO');
      final anchor = t.widget<PdfContextMenuOverlay>(menu).anchorCfi;
      final l = L10n.of(t.element(menu));
      Future<List<BookNote>> records() async => (await t.runAsync(() =>
          bookNoteDao.selectBookNoteByCfiAndBookId(anchor, fixture.book.id)))!;
      await action(t, l.pdfWriteAnnotation);
      await waitForPdf(t, () => field.evaluate().isNotEmpty);
      expect(await records(), isEmpty,
          reason: 'Opening an editor must not create a highlight');
      await t.enterText(field, '   ');
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pump();
      expect(await records(), isEmpty);
      await t.enterText(field, 'Draft BRAVO');
      await action(t, l.selectionTranslate);
      await action(t, l.contextMenuSearch);
      await action(t, l.pdfWriteAnnotation);
      await waitForPdf(t, () => field.evaluate().isNotEmpty);
      expect(t.widget<TextField>(field).controller!.text, 'Draft BRAVO');
      expect(await records(), isEmpty);
      await t.tap(save);
      await waitForPdf(t, () => menu.evaluate().isEmpty);
      expect((await records()).single.readerNote, 'Draft BRAVO');
      expect(c.pageNumber, 2);
    } finally {
      await close(t);
    }
  });

  testWidgets(
      'PDF explicit save survives closing selection before the database is ready',
      (t) async {
    final c = await open(t);
    var locked = false;
    var released = false;
    final release = Completer<void>();
    try {
      await select(t, c, 'ALPHA');
      final anchor = t.widget<PdfContextMenuOverlay>(menu).anchorCfi;
      await action(t, L10n.of(t.element(menu)).pdfWriteAnnotation);
      await waitForPdf(t, () => field.evaluate().isNotEmpty);
      await t.enterText(field, 'Confirmed before closing');
      await t.pump();
      unawaited(bookNoteDao.transaction<void>((_) async {
        locked = true;
        await release.future;
      }).whenComplete(() => released = true));
      await waitForPdf(t, () => locked);
      await t.tap(save);
      await back(t);
      expect(menu, findsNothing);
      release.complete();
      await waitForPdf(t, () => released);
      await t.pump();
      final rows = (await t.runAsync(() =>
          bookNoteDao.selectBookNoteByCfiAndBookId(anchor, fixture.book.id)))!;
      expect(rows.single.readerNote, 'Confirmed before closing');
    } finally {
      if (!release.isCompleted) release.complete();
      await close(t);
    }
  });

  testWidgets('PDF automatic selection marking still writes before editing',
      (t) async {
    final c = await open(t, auto: true);
    try {
      Prefs().autoTranslateSelection = true;
      addTearDown(() => Prefs().autoTranslateSelection = false);
      await select(t, c, 'CHARLIE');
      expect(translate, findsOneWidget);
      await back(t);
      expect(translate, findsNothing);
      expect(menu, findsOneWidget);
      final anchor = t.widget<PdfContextMenuOverlay>(menu).anchorCfi;
      await waitForPdf(
          t,
          () => find
              .descendant(of: menu, matching: find.byIcon(Icons.delete_outline))
              .evaluate()
              .isNotEmpty);
      final marks = (await t.runAsync(() =>
          bookNoteDao.selectBookNoteByCfiAndBookId(anchor, fixture.book.id)))!;
      expect(marks.single.readerNote, isNull);
      await back(t);
    } finally {
      await close(t);
    }
  });
}
