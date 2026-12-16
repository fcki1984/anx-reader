import 'dart:io';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_bottom_panels.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_ocr_selection.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_reflow_view.dart';
import 'package:anx_reader/service/pdf/pdf_margin_cropper.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:anx_reader/service/pdf_ocr/rapid_ocr.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
      'legacy symmetric crop is retained. New controls stick to one book and reset independently',
      () async {
    SharedPreferences.setMockInitialValues({});
    await Prefs().initPrefs();
    final config = PdfConfig.fromJson(
        {'manualCropPercent': .12, 'marginCropMode': 'manual'});
    expect(config.rightCropPercent, .12);
    final next = config.copyWith(
        rightCropPercent: .04, columnOrder: PdfColumnOrder.rightFirst);
    Prefs().savePdfConfigForBook(24, next);
    final stored = Prefs().pdfConfigForBook(24);
    expect(stored.rightCropPercent, .04);
    expect(stored.manualCropPercent, .12);
    expect(stored.columnOrder, PdfColumnOrder.rightFirst);
    expect(Prefs().pdfConfigForBook(25).columnOrder, PdfColumnOrder.auto);
    Prefs().resetPdfConfigForBook(24);
    expect(Prefs().pdfConfigForBook(24).marginCropMode, PdfMarginCropMode.off);
    expect(Prefs().pdfConfigForBook(24).columnOrder, PdfColumnOrder.auto);
  });

  test(
      'asymmetric crop centers the remaining width and preserves normalized positions',
      () {
    final t =
        PdfMarginCropper.computeManualCropTransform(.17, rightMargin: .03);
    expect(t.zoomFactor, closeTo(1.25, 1e-8));
    expect(t.centerXRatio, closeTo(.57, 1e-8));
    double project(double x) => (x - t.centerXRatio) * t.zoomFactor + .5;
    expect(project(.17), closeTo(0, 1e-8));
    expect(project(.97), closeTo(1, 1e-8));
    final cache = PdfOddEvenCropCache();
    cache.recordPageBounds(1, const Rect.fromLTRB(.18, .1, .84, .9));
    cache.recordPageBounds(3, const Rect.fromLTRB(.04, .1, .93, .9));
    expect(cache.boundsForPage(3, useOddEven: true),
        const Rect.fromLTRB(.04, .1, .93, .9));
  });

  const lines = [
    OcrLine(text: 'A', box: Rect.fromLTRB(.08, .2, .44, .23)),
    OcrLine(text: 'X', box: Rect.fromLTRB(.55, .2, .91, .23)),
    OcrLine(text: 'B', box: Rect.fromLTRB(.08, .24, .44, .27)),
    OcrLine(text: 'Y', box: Rect.fromLTRB(.55, .24, .91, .27)),
    OcrLine(text: 'Chapter', box: Rect.fromLTRB(.12, .32, .88, .36)),
    OcrLine(text: 'C', box: Rect.fromLTRB(.08, .42, .44, .45)),
    OcrLine(text: 'Z', box: Rect.fromLTRB(.55, .42, .91, .45)),
  ];
  test(
      'interleaved OCR lines split at a mid-page heading and keep original selection geometry',
      () {
    List<String> flow(PdfColumnOrder order) =>
        PdfReflowFormatter.formatOcrPage(lines, order: order, aspectRatio: .7);
    expect(flow(PdfColumnOrder.auto), ['A B', 'X Y', 'Chapter', 'C', 'Z']);
    expect(
        flow(PdfColumnOrder.rightFirst), ['X Y', 'A B', 'Chapter', 'Z', 'C']);
    expect(flow(PdfColumnOrder.original).join(' '), 'A X B Y Chapter C Z');
    final sorted =
        PdfReflowFormatter.orderedOcrLines(lines, PdfColumnOrder.leftFirst);
    expect(identical(sorted[1], lines[2]), isTrue);
    final s = OcrSelection.hitTest(1, sorted, lines.first.box.center)!;
    s.move(
        leading: false,
        point: lines[2].box.center,
        pageSize: const Size(300, 480));
    expect(s.text, 'A\nB');
    expect(s.boxes, [lines.first.box, lines[2].box]);
    expect(lines[1].text, 'X');
  });

  test('a page with missing coordinates preserves all text in source order',
      () {
    final mixed = [...lines, const OcrLine(text: 'caption', box: Rect.zero)];
    final page = PdfReflowFormatter.formatOcrPage(mixed,
        order: PdfColumnOrder.auto, aspectRatio: .7);
    expect(page.join(' '), 'A X B Y Chapter C Z caption');
  });

  testWidgets(
      'manual trim, spread safety and original reading order are reversible',
      (t) async {
    await t.binding.setSurfaceSize(const Size(340, 740));
    addTearDown(() => t.binding.setSurfaceSize(null));
    var config = const PdfConfig();
    await t.pumpWidget(MaterialApp(
      localizationsDelegates: L10n.localizationsDelegates,
      supportedLocales: L10n.supportedLocales,
      home: Scaffold(
          body: StatefulBuilder(
              builder: (_, update) => PdfPageLayoutControls(
                    config: config,
                    onConfigChanged: (v) => update(() => config = v),
                    onOpenReflow: () => update(() => config =
                        config.copyWith(viewMode: PdfViewMode.facingPages)),
                  ))),
    ));
    await t.pumpAndSettle();
    final l = L10n.of(t.element(find.byType(PdfPageLayoutControls)));
    await t.tap(find.text(l.pdfMarginCropManual));
    await t.pumpAndSettle();
    expect(find.byType(Slider), findsNWidgets(2));
    await t.tap(find.text(l.pdfColumnRight));
    await t.pumpAndSettle();
    expect(config.columnOrder, PdfColumnOrder.rightFirst);
    await t.tap(find.text(l.pdfColumnOriginal));
    await t.pumpAndSettle();
    expect(config.columnOrder, PdfColumnOrder.original);
    await t.tap(find.text(l.pdfMarginCropOff));
    await t.pumpAndSettle();
    expect(find.byType(Slider), findsNothing);
    await t.tap(find.text(l.pdfReflowMode));
    await t.pumpAndSettle();
    expect(find.text(l.pdfCropSpread), findsOneWidget);
  });

  final model = Platform.environment['ANX_TEST_RAPIDOCR'];
  test('real local OCR on a two-column scan with wide margins', () async {
    final root = await Directory.systemTemp.createTemp('reader-layout-');
    addTearDown(() => root.delete(recursive: true));
    final engine = RapidOcr(
        supportDirectory: () async => root,
        client: () => MockClient((_) async =>
            http.Response.bytes(await File(model!).readAsBytes(), 200)));
    addTearDown(engine.dispose);
    await engine.install();
    final scan = img.Image(width: 1240, height: 1460)
      ..clear(img.ColorUint8.rgb(255, 255, 255));
    for (var i = 0; i < 5; i++) {
      for (final (label, x) in [('Left', 200), ('Right', 700)]) {
        img.drawString(scan, '$label line ${i + 1}',
            font: img.arial48,
            x: x,
            y: 220 + i * 70,
            color: img.ColorUint8.rgb(0, 0, 0));
      }
    }
    final thumbnail = img.copyResize(scan,
        width: 240, interpolation: img.Interpolation.average);
    final bounds = PdfMarginCropper.detectContentBoundsFromBgra(
        thumbnail.getBytes(order: img.ChannelOrder.bgra),
        thumbnail.width,
        thumbnail.height);
    expect(bounds.left, inInclusiveRange(.12, .17));
    expect(bounds.right, inInclusiveRange(.74, .87));
    final result = await engine.recognize(img.encodePng(scan));
    expect(result.length, 10);
    final texts =
        PdfReflowFormatter.orderedOcrLines(result, PdfColumnOrder.auto);
    expect(texts.take(5).every((l) => l.box.center.dx < .5), isTrue);
    expect(texts.skip(5).every((l) => l.box.center.dx > .5), isTrue);
    final reversed =
        PdfReflowFormatter.orderedOcrLines(result, PdfColumnOrder.rightFirst);
    expect(reversed.take(5).every((l) => l.box.center.dx > .5), isTrue);
  }, skip: model == null);
}
