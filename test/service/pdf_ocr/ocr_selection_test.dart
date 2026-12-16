import 'package:anx_reader/page/book_player/pdf/pdf_ocr_selection.dart';
import 'package:anx_reader/service/pdf_ocr/ocr_types.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const lines = [
    OcrLine(text: '🌙春夏', box: Rect.fromLTRB(.1, .2, .7, .25), charBoxes: [
      Rect.fromLTRB(.1, .2, .45, .25),
      Rect.fromLTRB(.45, .2, .55, .25),
      Rect.fromLTRB(.55, .2, .7, .25),
    ]),
    OcrLine(text: '秋冬', box: Rect.fromLTRB(.1, .3, .5, .35)),
  ];
  test(
      'selection tracks exact rune boxes and corrected-line fallback, including reversed drags',
      () {
    expect(OcrSelection.hitTest(2, lines, Offset.zero), isNull);
    final selection = OcrSelection.hitTest(2, lines, const Offset(.2, .22))!;
    expect(selection.text, '🌙春夏');
    const page = Size(400, 800);
    selection.move(leading: true, point: const Offset(.5, .22), pageSize: page);
    expect(selection.text, '春夏');
    selection.move(
        leading: false, point: const Offset(.21, .32), pageSize: page);
    expect(selection.text, '春夏\n秋');
    expect(selection.boxes.first, const Rect.fromLTRB(.45, .2, .7, .25));
    expect(selection.boxes.last.right, closeTo(.3, 1e-6));
    selection.move(
        leading: false, point: const Offset(.1, .22), pageSize: page);
    expect(selection.text, '春');
  });

  testWidgets('overlay projects page boxes after zoom and 90 degree rotation',
      (tester) async {
    final selection = OcrSelection.hitTest(2, lines, const Offset(.2, .22))!;
    Rect? projected;
    String? text;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
          body: PdfOcrSelectionOverlay(
        selection: selection,
        pageSize: const Size(400, 800),
        toScreen: (p) => Offset(700 - p.dy * 1000, 40 + p.dx * 500),
        toPage: (p) => Offset((p.dy - 40) / 500, (700 - p.dx) / 1000),
        onDismiss: () {},
        buildMenu: (value, page, screen) {
          text = value;
          projected = screen;
          return const SizedBox.shrink();
        },
      )),
    ));
    expect(projected, const Rect.fromLTRB(450, 90, 500, 390));
    expect(text, '🌙春夏');
    await tester.drag(find.byKey(const ValueKey(false)), const Offset(0, -180));
    await tester.pumpAndSettle();
    expect(text, '🌙');
  });
}
