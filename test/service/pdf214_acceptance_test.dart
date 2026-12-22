import 'dart:async';
import 'package:anx_reader/models/book.dart';
import 'package:pdfrx/pdfrx.dart' show PdfDocument, PdfImage, PdfPage;
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_color_filters.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/service/pdf/pdf_region_thumbnail_service.dart';
import 'package:anx_reader/service/pdf/pdf_background_search_service.dart';
import 'package:anx_reader/utils/get_path/get_cache_dir.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  group('PDF color modes and legacy values', () {
    test('original mode removes image filter after tinted modes', () {
      final theme = ReadTheme(
        backgroundColor: 'FFFFF4D6',
        textColor: 'FF303030',
        backgroundImagePath: '',
      );

      expect(
        PdfColorFilters.buildPageImageColorFilter(
          mode: PdfColorMode.darkInvert,
          readTheme: theme,
        ),
        isNotNull,
      );
      expect(
        PdfColorFilters.buildPageImageColorFilter(
          mode: PdfColorMode.sepia,
          readTheme: theme,
        ),
        isNotNull,
      );
      expect(
        PdfColorFilters.buildPageImageColorFilter(
          mode: PdfColorMode.followTheme,
          readTheme: theme,
        ),
        isNotNull,
      );
      expect(
        PdfColorFilters.buildPageImageColorFilter(
          mode: PdfColorMode.original,
          readTheme: theme,
        ),
        isNull,
      );
      expect(
        PdfColorFilters.viewerBackgroundColor(
          mode: PdfColorMode.original,
          theme: ThemeData.light(),
          readTheme: theme,
        ),
        const Color(0xFFE8EAED),
      );
    });

    test('unknown and absent legacy color mode safely restore original', () {
      expect(PdfColorMode.fromName(null), PdfColorMode.original);
      expect(PdfColorMode.fromName('legacyNight'), PdfColorMode.original);
      expect(PdfConfig.fromJson({'colorMode': 'legacyNight'}).colorMode,
          PdfColorMode.original);
      expect(PdfConfig.fromJson(const {}).colorMode, PdfColorMode.original);
    });
  });

  testWidgets('spread mode has no active crop and never fakes an absent page',
      (t) async {
    await t.runAsync(() => L10n.delegate.load(const Locale('en')));
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: PdfPageLayoutControls(
          config: const PdfConfig(
            viewMode: PdfViewMode.facingPages,
            marginCropMode: PdfMarginCropMode.auto,
          ),
          onConfigChanged: (_) {},
          onOpenReflow: null,
        ),
      ),
    ));
    await t.pumpAndSettle();
    expect(find.byType(PdfFacingSpreadCropPreview), findsNothing);
    expect(PdfFacingSpreadCropPreview.pages(1, 1, cover: true), [1]);
    expect(PdfFacingSpreadCropPreview.pages(3, 5, cover: true), [2, 3]);
    expect(PdfFacingSpreadCropPreview.pages(3, 5, cover: false), [3, 4]);
    expect(PdfFacingSpreadCropPreview.pages(5, 5, cover: false), [4, 5]);
    expect(find.textContaining('Switch to single-page'), findsOneWidget);
  });

  testWidgets('reflow warns about layout loss and offers original comparison',
      (t) async {
    await t.runAsync(() => L10n.delegate.load(const Locale('en')));
    var comparisons = 0;
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
        body: PdfReflowSheet(
          initialPage: 3,
          totalPages: 8,
          colorMode: PdfColorMode.original,
          initialFontSize: 18,
          loadPageParagraphs: (_) async => const ['A reflowed paragraph'],
          onFontSizeChanged: (_) {},
          onPageChanged: (_) async {},
          onCompareOriginal: () async => comparisons++,
        ),
      ),
    ));
    await t.pumpAndSettle();
    expect(
        find.textContaining('Tables, footnotes and equations'), findsOneWidget);
    await t.tap(find.byTooltip('Compare original page'));
    expect(comparisons, 1);
  });

  test('truncated note thumbnail cache is discarded for regeneration',
      () async {
    final root = await Directory.systemTemp.createTemp('pdf-thumb-invalid-');
    final previous = testCacheDirOverride;
    testCacheDirOverride = root;
    addTearDown(() async {
      testCacheDirOverride = previous;
      await root.delete(recursive: true);
    });
    const region = PdfRegionAnchor(
      pageNumber: 2,
      left: .1,
      top: .2,
      right: .8,
      bottom: .7,
    );
    final sample = img.Image(width: 2000, height: 1250);
    img.fill(sample, color: img.ColorRgb8(20, 90, 150));
    final cache = await PdfRegionThumbnailService.cacheThumbnailFromImageBytes(
      bookId: 24014,
      region: region,
      imageBytes: Uint8List.fromList(img.encodePng(sample)),
    );
    expect(cache, isNotNull);
    final decoded = img.decodeJpg(await cache!.readAsBytes())!;
    expect((decoded.width, decoded.height), (640, 400));
    await cache.writeAsBytes([0xFF, 0xD8, 0x01, 0x02]);

    expect(
      await PdfRegionThumbnailService.getCachedThumbnail(
        bookId: 24014,
        region: region,
      ),
      isNull,
    );
    expect(await cache.exists(), isFalse);
  });

  test('hybrid PDF search identifies text and scanned page numbers', () async {
    final result = await PdfBackgroundSearchService.searchPageTexts(
      bookId: 14,
      bookTitle: 'Hybrid',
      keyword: 'needle',
      totalPages: 4,
      loadPageText: (index) async => switch (index) {
        0 => '',
        1 => 'needle on page two',
        2 => '   ',
        _ => 'text on page four',
      },
      maxResults: 10,
      maxSnippets: 2,
      maxCharacters: null,
      timeout: const Duration(seconds: 5),
    );
    expect(result['completed'], isTrue);
    expect(result['searchablePages'], [2, 4]);
    expect(result['noTextLayerPages'], [1, 3]);
  });

  test('cancel a 1200-page scan at page 24, then finish a fresh scan',
      () async {
    final body = 'a sentence about spring. ' * 100;
    for (final stop in [true, false]) {
      final token = PdfSearchCancelToken();
      var requests = 0;
      final watch = Stopwatch()..start();
      final result = await PdfBackgroundSearchService.searchPageTexts(
        bookId: 1,
        bookTitle: 'Seasons',
        keyword: 'winter',
        totalPages: 1200,
        loadPageText: (i) async {
          if (++requests == 24 && stop) token.cancel();
          return i == 1199 ? 'winter' : body;
        },
        maxResults: 10,
        maxSnippets: 2,
        maxCharacters: null,
        timeout: const Duration(seconds: 15),
        cancelToken: token,
      );
      expect(result['completed'], !stop);
      expect(requests, stop ? 24 : 1200);
      if (stop) expect(result['status'], 'cancelled');
      if (!stop) expect(result['results'], hasLength(1));
      print('PDF scan pages=$requests elapsedMs=${watch.elapsedMilliseconds}');
    }
  });
  test(
      'two bad page renders can be retried, simultaneous thumbnails share and release a frame',
      () async {
    final root = await Directory.systemTemp.createTemp('reader-pdf-late');
    final old = testCacheDirOverride;
    testCacheDirOverride = root;
    addTearDown(() async {
      testCacheDirOverride = old;
      await root.delete(recursive: true);
    });
    final doc = _Doc();
    final book = Book.mock().copyWith(id: 712);
    const region =
        PdfRegionAnchor(pageNumber: 1, left: 0, top: 0, right: 1, bottom: 1);
    Future<File?> get() => PdfRegionThumbnailService.getOrRenderThumbnail(
        book: book, region: region, openDocument: doc);
    for (var i = 0; i < 2; i++) {
      expect(await get(), isNull);
    }
    final first = get(), second = get();
    await doc.page.started.future.timeout(const Duration(seconds: 3));
    final frame = _Image();
    doc.page.gate.complete(frame);
    final files = await Future.wait([first, second]);
    expect(files.first, isNotNull);
    expect(files.last!.path, files.first!.path);
    expect(frame.disposed, 1);
    expect(await get(), isNotNull);
    expect(doc.page.calls, 3);
  });
}

class _Image implements PdfImage {
  int disposed = 0;
  @override
  final int width = 40, height = 40;
  @override
  final pixels = Uint8List(40 * 40 * 4);
  @override
  void dispose() {
    disposed++;
  }
}

class _Page implements PdfPage {
  final started = Completer<void>();
  final gate = Completer<PdfImage?>();
  int calls = 0;
  @override
  double get width => 40;
  @override
  double get height => 40;
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #render) {
      if (++calls <= 2) return Future<PdfImage?>.error(StateError('bad page'));
      started.complete();
      return gate.future;
    }
    return super.noSuchMethod(i);
  }
}

class _Doc implements PdfDocument {
  final page = _Page();
  @override
  List<PdfPage> get pages => [page];
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
