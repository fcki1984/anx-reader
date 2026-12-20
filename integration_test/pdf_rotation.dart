import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_capture_overlay.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart' as provider;
import 'pdf_fixture.dart';

void registerPdfRotationTests() {
  for (var turn = 0; turn < 4; turn++) {
    final turns = turn;
    testWidgets('native PDF selection and area after ${turns * 90} degrees',
        (t) async {
      if (t.binding is AutomatedTestWidgetsFlutterBinding) {
        await t.binding.setSurfaceSize(const Size(430, 825));
      }
      final book = Book.mock().copyWith(
          id: -1,
          title: 'Corners $turns',
          filePath: 'file/corners-$turns.pdf',
          lastReadPosition: PdfLocator.encodePageCfi(2));
      await t.runAsync(() async {
        final file = File(book.fileFullPath);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(buildThreePageTestPdf(secondPage: '''
BT /F1 30 Tf 90 690 Td (ALPHA) Tj ET
BT /F1 30 Tf 400 690 Td (BRAVO) Tj ET
BT /F1 30 Tf 90 120 Td (CHARLIE) Tj ET
BT /F1 30 Tf 400 120 Td (DELTA) Tj ET
'''));
        book.id = await bookDao.insertBook(book);
      });
      final old = Prefs().autoMarkSelection;
      Prefs().autoMarkSelection = true;
      addTearDown(() => Prefs().autoMarkSelection = old);
      Future<void> wait(String label, bool Function() check) async {
        for (var i = 0; i < 130; i++) {
          await t.pump(const Duration(milliseconds: 65));
          if (check()) return;
          await t
              .runAsync(() => Future.delayed(const Duration(milliseconds: 15)));
        }
        fail('timeout $label ($turns turns)');
      }

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final viewer = find.byType(PdfViewer);
      PdfViewerController controller() =>
          t.widget<PdfViewer>(viewer).controller!;
      Future<void> open() async {
        await t.pumpWidget(UncontrolledProviderScope(
            container: container,
            child: provider.ChangeNotifierProvider<Prefs>.value(
                value: Prefs(),
                child: MaterialApp(
                  navigatorKey: navigatorKey,
                  navigatorObservers: [FlutterSmartDialog.observer],
                  builder: FlutterSmartDialog.init(),
                  localizationsDelegates: L10n.localizationsDelegates,
                  supportedLocales: L10n.supportedLocales,
                  locale: const Locale('en'),
                  home: Builder(builder: (context) {
                    AnxToast.init(context);
                    return PdfReadingPage(book: book, initialThemes: const []);
                  }),
                ))));
        await wait(
            'PDF page two',
            () =>
                viewer.evaluate().isNotEmpty &&
                controller().isReady &&
                controller().pageNumber == 2);
        await t.pump(const Duration(milliseconds: 400));
      }

      Future<void> close() async {
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 2));
        for (var i = 0; i < 8; i++) {
          await t
              .runAsync(() => Future.delayed(const Duration(milliseconds: 30)));
          await t.pump();
        }
      }

      await open();
      final bar = find.byType(PdfTopAppBar, skipOffstage: false);
      for (var i = 0; i < turns; i++) {
        t.widget<PdfTopAppBar>(bar).onRotateClockwise();
        await t.pump();
        await t.pump(const Duration(milliseconds: 300));
      }
      expect(Prefs().pdfConfigForBook(book.id).rotationQuarterTurns, turns);
      Future<Rect> target(String label) async {
        final c = controller();
        final page = c.pages[1];
        final loading = page.loadStructuredText(ensureLoaded: true);
        var ready = false;
        loading.then((_) {
          ready = true;
        });
        await wait('structured text', () => ready);
        final text = await loading;
        final fragment =
            text.fragments.firstWhere((f) => f.text.trim() == label);
        var located = false;
        final doc = fragment.bounds
            .toRectInDocument(page: page, pageRect: c.layout.pageLayouts[1]);
        final viewport = c.visibleRect;
        c
            .goToPosition(
                documentOffset: Offset(
                    c.layout.pageLayouts[1].center.dx - viewport.width / 2,
                    doc.center.dy - viewport.height / 2))
            .then((_) {
          located = true;
        });
        await wait('position', () => located);
        await t.pump();
        await t.pump(const Duration(milliseconds: 400));
        final box = t.renderObject<RenderBox>(viewer);
        Offset screen(Offset d) => box.localToGlobal(c.documentToLocal(d));
        final rect =
            Rect.fromPoints(screen(doc.topLeft), screen(doc.bottomRight));
        expect(t.getRect(find.byType(PdfReadingPage)).contains(rect.center),
            isTrue,
            reason: '$rect $label');
        return rect;
      }

      final menu = find.byType(PdfContextMenuOverlay);
      void checkMenu(Rect region) {
        final widget = t.widget<PdfContextMenuOverlay>(menu);
        final copy = find.descendant(of: menu, matching: find.text('Copy'));
        final box = t.renderObject<RenderBox>(copy.first);
        final dx = box.localToGlobal(const Offset(1, 0)) -
            box.localToGlobal(Offset.zero);
        expect(dx.dx, closeTo(1, .001), reason: 'toolbar stays upright');
        expect(dx.dy, closeTo(0, .001));
        final origin = t.getTopLeft(find.byType(PdfReadingPage));
        final expected =
            widget.existingNoteId != null && widget.selectedText == 'ALPHA'
                ? region.center
                : region.topCenter;
        expect((widget.anchorPoint + origin - expected).distance, lessThan(8));
      }

      final word = await target('ALPHA');
      await t.longPressAt(word.center);
      await wait('word menu', () => menu.evaluate().isNotEmpty);
      final selection = t.widget<PdfContextMenuOverlay>(menu);
      expect(selection.selectedText, 'ALPHA');
      expect(
          PdfLocator.decodeSelectionAnchor(selection.anchorCfi)!.startPage, 2);
      checkMenu(word);
      await wait(
          'marked',
          () => find
              .descendant(of: menu, matching: find.byIcon(Icons.delete_outline))
              .evaluate()
              .isNotEmpty);
      selection.onDismiss();
      await t.pump();
      final area = (await target('DELTA')).inflate(5);
      t.widget<PdfTopAppBar>(bar).onStartRegionCapture();
      await t.pump();
      final overlay = t.widget<PdfRegionCaptureOverlay>(
          find.byType(PdfRegionCaptureOverlay));
      final local =
          area.shift(-t.getTopLeft(find.byType(PdfRegionCaptureOverlay)));
      final anchor = overlay.resolveRegionAnchor!(local)!;
      expect(anchor.pageNumber, 2);
      expect(anchor.left, greaterThan(.5));
      expect(anchor.top, greaterThan(.6));
      String? extracted;
      overlay
          .extractTextInViewportRect(local)
          .then((value) => extracted = value);
      await wait('marquee text', () => extracted != null);
      final excerpt = extracted;
      expect(excerpt, 'DELTA');
      await t.runAsync(() => overlay.onSaveRegionNote!(
          content: excerpt!,
          readerNote: '',
          pageNumber: 2,
          color: 'ff8800',
          regionAnchor: anchor));
      overlay.onClose();
      await t.pump();
      await close();
      final notes = (await t
          .runAsync(() => bookNoteDao.selectBookNotesByBookId(book.id)))!;
      expect(notes.map((n) => n.content), unorderedEquals(['ALPHA', 'DELTA']));
      await open();
      expect(
          t
              .widget<PdfBottomPageIndicator>(
                  find.byType(PdfBottomPageIndicator))
              .rotationQuarterTurns,
          turns);
      for (final name in ['ALPHA', 'DELTA']) {
        final rect = await target(name);
        await t.tapAt(rect.center);
        await wait('reopen $name', () => menu.evaluate().isNotEmpty);
        final saved = t.widget<PdfContextMenuOverlay>(menu);
        expect(saved.existingNoteId,
            notes.firstWhere((n) => n.content == name).id);
        expect(controller().pageNumber, 2);
        checkMenu(rect);
        saved.onDismiss();
        await t.pump(const Duration(milliseconds: 400));
      }
      await close();
      debugPrint(
          'PDF rotation: PASS ${turns * 90} degrees, word, region and reopen on page 2');
    });
  }
}
