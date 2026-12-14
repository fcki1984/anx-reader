import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_annotation_manager.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reader_overlays.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';

class _Page extends Fake implements PdfPage {
  _Page(this.pageNumber);
  @override
  final int pageNumber;
  @override
  double get width => 100;
  @override
  double get height => 100;
  @override
  PdfPageRotation get rotation => PdfPageRotation.none;
}

class _Canvas extends Fake implements Canvas {
  final rects = <Rect>[];
  @override
  void drawRect(Rect rect, Paint paint) => rects.add(rect);
}

class _Annotations extends PdfAnnotationManager {
  @override
  Future<PdfPageText> loadPageStructuredText(int pageNumber) async {
    const text = 'left word right';
    return PdfPageText(
      pageNumber: pageNumber,
      fullText: text,
      charRects: List.generate(
        text.length,
        (i) => PdfRect(i.toDouble(), 90, i + 1.0, 80),
      ),
      fragments: const [],
    );
  }
}

void main() {
  testWidgets('a PDF citation marks only verified text and expires',
      (tester) async {
    final manager = _Annotations();
    addTearDown(manager.dispose);
    final location = PdfLocator.encodeSelectionAnchor(
      startPage: 2,
      startOffset: 0,
      endOffset: 4,
    );
    final stale = await manager.resolveLocationForJump(
      location,
      expectedContent: 'missing',
    );
    expect(stale.isResolved, isFalse);
    final passage = await manager.resolveLocationForJump(
      location,
      expectedContent: 'word',
    );
    expect(passage.status, PdfAnnotationResolveStatus.reanchored);
    manager.showPassage(passage);
    expect(manager.findNoteByCfi(location), isNull);
    List<Rect> marks(int pageNumber) {
      final canvas = _Canvas();
      manager.paintPage(
          canvas, const Rect.fromLTWH(0, 0, 100, 100), _Page(pageNumber));
      return canvas.rects;
    }

    expect(marks(1), isEmpty);
    expect(marks(2), [const Rect.fromLTRB(5, 10, 9, 20)]);
    await tester.pump(const Duration(seconds: 4));
    final next = await manager.resolveLocationForJump(
      location,
      expectedContent: 'left',
    );
    manager.showPassage(next);
    await tester.pump(const Duration(seconds: 3));
    expect(marks(2), [const Rect.fromLTRB(0, 10, 4, 20)]);
    await tester.pump(const Duration(seconds: 3));
    expect(marks(2), isEmpty);
  });

  for (final width in [320.0, 800.0]) {
    testWidgets('PDF toolbar exposes local search and one AI action at width $width',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final calls = <String>[];
      await tester.pumpWidget(MaterialApp(
        localizationsDelegates: L10n.localizationsDelegates,
        supportedLocales: L10n.supportedLocales,
        home: Scaffold(
          body: Column(children: [
            PdfTopAppBar(
              title: 'Book with a long title',
              isDocumentReady: true,
              currentZoom: 1,
              currentBookmarkExists: false,
              onBack: () {},
              onZoomOut: () {},
              onResetZoom: () {},
              onZoomIn: () {},
              onRotateClockwise: () {},
              onOpenThumbnails: () {},
              onStartRegionCapture: () {},
              onFindInBook: () => calls.add('book'),
              onToggleAiChat: () => calls.add('chat'),
              onCopyChapterContent: () {},
              onToggleBookmark: () {},
              onOpenBookDetails: () {},
            ),
          ]),
        ),
      ));
      await tester.pumpAndSettle();
      final l10n = L10n.of(tester.element(find.byType(PdfTopAppBar)));
      await tester.tap(find.byTooltip(l10n.readerFind));
      await tester.tap(find.byTooltip(l10n.aiChat));
      expect(calls, ['book', 'chat']);
      expect(tester.takeException(), isNull);
    });
  }
}
