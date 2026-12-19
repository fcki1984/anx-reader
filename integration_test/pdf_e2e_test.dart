import 'comic_smoke.dart';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_context_menu.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_session.dart';
import 'package:image/image.dart' as img;
import 'package:anx_reader/page/book_player/pdf/pdf_reading_page.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_region_capture_overlay.dart';
import 'package:anx_reader/service/pdf/pdf_background_search_service.dart';
import 'package:anx_reader/service/pdf/pdf_import_service.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/network/http_proxy_overrides.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:anx_reader/service/pdf/pdf_margin_cropper.dart';
import 'package:anx_reader/service/pdf/pdf_persistence_coordinator.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:provider/provider.dart' as provider;

import 'book_sources.dart';
import 'epub_page_curl.dart';
import 'reader_resume.dart';
import 'markdown_editing.dart';
import 'selection_panes.dart';
import 'provider_settings.dart';
import 'statistics_settings.dart';
import 'tts_playback.dart';

/// Builds a valid 3-page PDF 1.4 binary with exact xref offsets:
/// - Page 1: text layer with wide horizontal margins (tests search & auto-crop)
/// - Page 2: two-column text layout (tests 2-column reflow ordering)
/// - Page 3: pure vector/image-only content with ZERO text layer (tests scanned PDF notes)
List<int> _buildThreePageTestPdf() {
  final buf = StringBuffer();
  final offsets = <int>[];

  void addObj(int num, String body) {
    offsets.add(buf.length);
    buf.write('$num 0 obj\n$body\nendobj\n');
  }

  String streamObj(String content) =>
      '<< /Length ${content.length} >>\nstream\n$content\nendstream';

  // Page 1: centered text block with generous left/right white margins.
  const page1Content = '''
q
0.2 0.2 0.2 rg
150 650 300 40 re f
0 0 0 rg
BT
/F1 18 Tf
160 560 Td
(Anx Reader Native PDFium Page One) Tj
0 -32 Td
(Search token: E2E_SEARCH_TOKEN) Tj
ET
Q
''';

  // Page 2: two-column layout (left x=60..240, right x=340..520).
  const page2Content = '''
BT
/F1 14 Tf
60 720 Td
(LEFT_COL_FIRST_LINE) Tj
0 -26 Td
(LEFT_COL_SECOND_LINE) Tj
ET
BT
/F1 14 Tf
340 720 Td
(RIGHT_COL_FIRST_LINE) Tj
0 -26 Td
(RIGHT_COL_SECOND_LINE) Tj
ET
''';

  // Page 3: scanned/image-only simulation — dark figure box with NO text ops.
  const page3Content = '''
q
0.15 0.35 0.65 rg
120 420 360 220 re f
0.85 0.2 0.2 rg
180 200 240 120 re f
Q
''';

  buf.write('%PDF-1.4\n');
  addObj(1, '<< /Type /Catalog /Pages 2 0 R >>');
  addObj(2, '<< /Type /Pages /Kids [4 0 R 6 0 R 8 0 R] /Count 3 >>');
  addObj(3, '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  addObj(
    4,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 840] '
    '/Resources << /Font << /F1 3 0 R >> >> /Contents 5 0 R >>',
  );
  addObj(5, streamObj(page1Content));
  addObj(
    6,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 840] '
    '/Resources << /Font << /F1 3 0 R >> >> /Contents 7 0 R >>',
  );
  addObj(7, streamObj(page2Content));
  addObj(
    8,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 600 840] '
    '/Resources << >> /Contents 9 0 R >>',
  );
  addObj(9, streamObj(page3Content));

  final xrefOffset = buf.length;
  buf.write('xref\n0 ${offsets.length + 1}\n');
  buf.write('0000000000 65535 f \n');
  for (final off in offsets) {
    buf.write('${off.toString().padLeft(10, '0')} 00000 n \n');
  }
  buf.write(
    'trailer\n<< /Size ${offsets.length + 1} /Root 1 0 R >>\n'
    'startxref\n$xrefOffset\n%%EOF\n',
  );
  return latin1.encode(buf.toString());
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  late String pdfFilePath;
  late Book testBook;

  setUpAll(() async {
    await initBasePath();
    await Prefs().initPrefs();
    await AnxLog.init();
    await DBHelper().initDB();
    await pdfrxFlutterInitialize();

    final pdfRelPath = 'file/e2e_native_pdf_test.pdf';
    pdfFilePath = p.join(documentPath, pdfRelPath);
    final file = File(pdfFilePath);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(_buildThreePageTestPdf(), flush: true);

    final now = DateTime.now();
    testBook = Book(
      id: -1,
      title: 'E2E PDF Test Book',
      coverPath: '',
      filePath: pdfRelPath,
      lastReadPosition: '',
      readingPercentage: 0.0,
      author: 'Anx CI',
      isDeleted: false,
      rating: 0.0,
      createTime: now,
      updateTime: now,
    );
    final insertedId = await bookDao.insertBook(testBook);
    testBook.id = insertedId;
  });

  if (const bool.fromEnvironment('TEST_MODEL_DOWNLOAD')) {
    testWidgets('BGE download and verify on Android', (tester) async {
      final directory = await Directory.systemTemp.createTemp('reader_bge_');
      final timer = Stopwatch()..start();
      try {
        final installer = ModelInstall(supportDirectory: () async => directory);
        final network = await Connectivity().checkConnectivity();
        final wifi = network.contains(ConnectivityResult.wifi);
        var received = 0;
        await HttpOverrides.runWithHttpOverrides(
          () => installer.download(LocalModel.bge, cancel: CancelToken(),
              wifiOnly: wifi, progress: (bytes) {
            if (received == 0) {
              debugPrint('BGE first bytes after ${timer.elapsedMilliseconds} ms, Wi-Fi only: $wifi');
            }
            received = bytes;
          }),
          AnxHttpProxyOverrides(),
        );
        expect(received, LocalModel.bge.bytes);
        expect(await installer.installed(LocalModel.bge), isTrue);
        debugPrint('BGE verified $received bytes in ${timer.elapsedMilliseconds} ms');
      } finally {
        await directory.delete(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  testWidgets(
    'Native PDFium engine: cover render, structured text, 2-col reflow, margin crop & scanned region note',
    (tester) async {
      // 1. Metadata + Cover render via native libpdfium.so
      final importResult = await PdfImportService.extractImportData(
        File(pdfFilePath),
      );
      expect(importResult.isEncrypted, isFalse);
      expect(importResult.coverRenderFailed, isFalse);
      expect(importResult.coverBytes, isNotNull);
      expect(importResult.coverBytes!.length, greaterThan(500));
      expect(importResult.coverBytes![0], 0xFF);
      expect(importResult.coverBytes![1], 0xD8);

      // 2. Open with PDFium and verify 3 pages
      final doc = await PdfDocument.openFile(pdfFilePath);
      try {
        expect(doc.pages.length, 3);

        // Page 1 text extraction
        final p1Text = await doc.pages[0].loadStructuredText(ensureLoaded: true);
        expect(p1Text.fullText, contains('E2E_SEARCH_TOKEN'));

        // Page 1 auto margin crop detects wide white margins (ink sits in x=150..450 / 600)
        final bounds = await PdfMarginCropper.probePageContentBounds(doc.pages[0]);
        expect(bounds.left, greaterThan(0.15));
        expect(bounds.right, lessThan(0.85));

        // Page 2 two-column reflow preserves left column before right column
        final p2Text = await doc.pages[1].loadStructuredText(ensureLoaded: true);
        final paragraphs = PdfReflowFormatter.formatPdfPageText(
          p2Text,
          pageWidth: doc.pages[1].width,
        );
        final joined = paragraphs.join('\n');
        expect(joined, contains('LEFT_COL_FIRST_LINE'));
        expect(joined, contains('RIGHT_COL_FIRST_LINE'));
        expect(
          joined.indexOf('LEFT_COL_SECOND_LINE'),
          lessThan(joined.indexOf('RIGHT_COL_FIRST_LINE')),
        );

        // Page 3 has NO text layer (scanned/image-only PDF simulation)
        final p3Text = await doc.pages[2].loadStructuredText(ensureLoaded: true);
        expect(p3Text.fullText.trim(), isEmpty);

        // Exercise the same native renderer that prepares the OCR payload.
        // Only the blue rectangle should be visible inside this crop.
        final ocr = await PdfOcrSession.open('ocr-region-smoke', doc);
        try {
          final png = await ocr.render(3,
              area: const Rect.fromLTRB(.3, .3, .7, .45));
          final crop = img.decodePng(png)!;
          expect(crop.width, closeTo(549, 2));
          expect(crop.height, closeTo(288, 2));
          for (final pixel in [
            crop.getPixel(1, 1),
            crop.getPixel(crop.width - 2, crop.height - 2)
          ]) {
            expect(pixel.b, greaterThan(pixel.g));
            expect(pixel.g, greaterThan(pixel.r));
          }
          debugPrint('PDF OCR: PASS isolated native crop and dimensions');
        } finally {
          ocr.dispose();
        }

        // Scanned-PDF region anchor resolves, hits, and jumps without text layer
        final manager = PdfAnnotationManager()..attachDocument(doc);
        addTearDown(manager.dispose);

        final regionCfi = PdfLocator.encodeRegionAnchor(
          pageNumber: 3,
          left: 0.2,
          top: 0.25,
          right: 0.8,
          bottom: 0.55,
        );
        final regionNote = BookNote(
          bookId: testBook.id,
          content: 'Scanned chart note',
          cfi: regionCfi,
          chapter: 'Page 3',
          type: 'highlight',
          color: 'FFD700',
          readerNote: 'Verified on Android emulator',
          createTime: DateTime.now(),
          updateTime: DateTime.now(),
        );
        final noteId = await bookNoteDao.save(regionNote);
        regionNote.id = noteId;
        manager.upsertNote(regionNote);

        final hit = manager.hitTest(
          3,
          const PdfPoint(0, 0),
          normalizedPagePoint: const Offset(0.5, 0.4),
        );
        expect(hit, isNotNull);
        expect(hit!.note.id, noteId);

        final jumpResolution = await manager.resolveLocationForJump(regionCfi);
        expect(jumpResolution.isResolved, isTrue);
        expect(jumpResolution.pageNumber, 3);
        expect(jumpResolution.rects, isNotEmpty);

        // Verify lazy PDFium region thumbnail rendering & disk caching on scanned page 3.
        final regionAnchor = PdfLocator.decodeRegionAnchor(regionCfi)!;
        final thumbFile = await PdfRegionThumbnailService.getOrRenderThumbnail(
          book: testBook,
          region: regionAnchor,
          openDocument: doc,
        );
        expect(thumbFile, isNotNull);
        expect(await thumbFile!.exists(), isTrue);
        final thumbBytes = await thumbFile.readAsBytes();
        expect(thumbBytes.length, greaterThan(200));
        expect(thumbBytes[0], 0xFF);
        expect(thumbBytes[1], 0xD8);
      } finally {
        await doc.dispose();
      }
    },
  );

  testWidgets(
    'PdfReadingPage end-to-end: open, render, chrome, region capture overlay & selection menu placement',
    (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          child: provider.ChangeNotifierProvider<Prefs>.value(
            value: Prefs(),
            child: MaterialApp(
              navigatorKey: navigatorKey,
              navigatorObservers: [FlutterSmartDialog.observer],
              builder: FlutterSmartDialog.init(),
              localizationsDelegates: L10n.localizationsDelegates,
              supportedLocales: L10n.supportedLocales,
              locale: const Locale('en'),
              home: Builder(
                builder: (ctx) {
                  AnxToast.init(ctx);
                  return PdfReadingPage(
                    book: testBook,
                    initialThemes: const [],
                  );
                },
              ),
            ),
          ),
        ),
      );

      // Wait for PDFium document open & first render (up to 15 seconds).
      bool ready = false;
      for (int i = 0; i < 75; i++) {
        await tester.pump(const Duration(milliseconds: 200));
        if (find.textContaining('1 / 3').evaluate().isNotEmpty) {
          ready = true;
          break;
        }
      }
      expect(ready, isTrue, reason: 'PdfReadingPage should display 1 / 3 indicator');

      // Tap center of viewport to reveal top & bottom chrome.
      final center = tester.getCenter(find.byType(PdfReadingPage));
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 400));

      expect(find.byIcon(Icons.crop), findsWidgets);
      expect(find.byIcon(EvaIcons.edit), findsOneWidget);
      expect(find.byIcon(Icons.color_lens), findsOneWidget);

      // Open Notes bottom panel and verify Area Note / Capture to AI action is present.
      await tester.tap(find.byIcon(EvaIcons.edit));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Area Note / Capture to AI'), findsOneWidget);

      // Launch region capture overlay from Notes panel, drag marquee, and open preview sheet.
      await tester.tap(find.text('Area Note / Capture to AI'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(PdfRegionCaptureOverlay), findsOneWidget);

      final gesture = await tester.startGesture(
        Offset(center.dx - 90, center.dy - 80),
      );
      await gesture.moveTo(Offset(center.dx + 90, center.dy + 80));
      await gesture.up();
      await tester.pump(const Duration(milliseconds: 300));

      // Confirm capture -> preview sheet with Save Note & AI buttons.
      await tester.tap(find.text('Confirm'));
      for (int i = 0; i < 25; i++) {
        await tester.pump(const Duration(milliseconds: 200));
        if (find.text('Save Note').evaluate().isNotEmpty) break;
      }
      expect(find.text('Save Note'), findsOneWidget);

      // Save region note on-device (persists pdf-rect:v1:... to SQLite & paints box).
      await tester.ensureVisible(find.text('Save Note'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('Save Note'));
      await tester.pump(const Duration(milliseconds: 600));

      final savedNotes = await bookNoteDao.selectBookNotesByBookId(testBook.id);
      expect(
        savedNotes.any((n) => PdfLocator.decodeRegionAnchor(n.cfi) != null),
        isTrue,
        reason: 'Region capture should persist a pdf-rect:v1:... highlight note',
      );

      // Verify PdfContextMenuOverlay positions beside selection (NOT stuck at screen top y=0).
      final menuCardKey = GlobalKey();
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            localizationsDelegates: L10n.localizationsDelegates,
            supportedLocales: L10n.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 800,
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: PdfContextMenuOverlay(
                        key: menuCardKey,
                        book: testBook,
                        chapterTitle: 'Page 1',
                        selectedText: 'E2E_SEARCH_TOKEN',
                        anchorCfi: PdfLocator.encodeSelectionAnchor(
                          startPage: 1,
                          startOffset: 0,
                          endOffset: 16,
                        ),
                        anchorPoint: const Offset(200, 480),
                        selectionBottomY: 504,
                        viewportSize: const Size(400, 800),
                        dismissOnBackgroundTap: false,
                        onNoteSaved: (_) {},
                        onNoteDeleted: (_) {},
                        onAskAi: (_) {},
                        onNarrateFromHere: (_) async {},
                        onDismiss: () {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      final copyActionRect = tester.getRect(find.byIcon(EvaIcons.copy));
      expect(
        copyActionRect.top,
        greaterThan(260),
        reason: 'Selection popup must hug beside selection (y≈480), not float at screen top',
      );
      expect(
        copyActionRect.bottom,
        lessThan(480),
        reason: 'Selection popup should sit cleanly above selection top edge (y=480)',
      );

      // Ensure pending SQLite writes flush cleanly.
      await PdfPersistenceCoordinator.instance.flushAll();
    },
  );

  testWidgets('Shelf search returns a verified native PDF page', (tester) async {
    final search = LibrarySearch('LEFT_COL_SECOND_LINE');
    await search.run(() {}).timeout(const Duration(seconds: 45));
    expect(search.failed, isFalse);
    final hit = search.results.singleWhere((r) => r.book.id == testBook.id);
    final excerpt = hit.shown.single;
    expect(excerpt.passage.text, contains('LEFT_COL_SECOND_LINE'));
    expect(
        PdfLocator.decodeSelectionAnchor(excerpt.passage.locator)?.startPage, 2);
    expect((await excerpt.currentBook())?.id, testBook.id);
    expect(search.semanticBooks, 0);
    debugPrint('Library PDF search: PASS');

    final background = await PdfBackgroundSearchService.search(
      book: testBook,
      keyword: 'LEFT_COL_SECOND_LINE',
      maxResults: 4,
      maxSnippets: 2,
      maxCharacters: null,
      timeout: const Duration(seconds: 30),
    ).timeout(const Duration(seconds: 45));
    expect(background['scannedPages'], 3);
    expect((background['results'] as List).single['chapterTitle'], 'Page 2');
    debugPrint('Background PDF search: PASS');
  });

  testWidgets('EPUB reading boundary and citation rebuild', (tester) async {
    await verifyBookSources();
    debugPrint('EPUB scoped references: PASS');
  });
  registerPageCurlTest();
  registerSelectionPaneTest();
  registerProviderSettingsTest();
  registerStatisticsSettingsTest(() => testBook.id);
  registerComicSmoke();
  if (const bool.fromEnvironment('TEST_MARKDOWN_ADB')) {
    registerMarkdownTest(() => testBook);
  }
  if (const bool.fromEnvironment('TEST_TTS_BACKGROUND')) {
    registerTtsPlaybackTest();
    registerReaderResumeTest(() => testBook);
  }
}
