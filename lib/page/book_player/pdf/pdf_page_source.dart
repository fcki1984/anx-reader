import 'dart:ui';

import 'package:anx_reader/service/pdf_ocr/ocr_store.dart';
import 'package:pdfrx/pdfrx.dart';

/// The native text layer and OCR lines use independent UTF-16 offsets.
/// Only search may append a cropped region to the end of the page.
String pdfSearchText(String native, OcrPage? source) {
  if (source == null) return native;
  final full = source.replaces(native) ? source.text : native;
  final crop = source.crop;
  return crop != null && crop.text.trim().isNotEmpty
      ? '$full\n${crop.text}'
      : full;
}

/// A missing box is deliberately empty. Opening the page is still possible,
/// but never highlight characters at offsets from a different text layer.
List<PdfRect> ocrCharacterRects(OcrPage source, PdfPage page) {
  PdfRect toPdf(Rect box) => box.isEmpty
      ? PdfRect.empty
      : Rect.fromLTRB(box.left * page.width, box.top * page.height,
              box.right * page.width, box.bottom * page.height)
          .toPdfRect(page: page, scaledPageSize: Size(page.width, page.height));
  final result = <PdfRect>[];
  for (final (index, line) in source.lines.indexed) {
    if (index > 0) result.add(PdfRect.empty);
    if (line.charBoxes.isEmpty ||
        line.charBoxes.length != line.text.runes.length) {
      result.addAll(List.filled(line.text.length, toPdf(line.box)));
      continue;
    }
    for (final (i, rune) in line.text.runes.indexed) {
      final rect = toPdf(line.charBoxes[i]);
      result.add(rect);
      if (rune > 0xffff) result.add(rect);
    }
  }
  return result;
}

PdfPageText pdfSearchPage(PdfPageText native, OcrPage? source, PdfPage page) {
  if (source == null) return native;
  final replace = source.replaces(native.fullText);
  final crop = source.crop;
  final append = crop != null && crop.text.trim().isNotEmpty;
  if (!replace && !append) return native;
  return PdfPageText(
    pageNumber: native.pageNumber,
    fullText: pdfSearchText(native.fullText, source),
    charRects: [
      if (replace) ...ocrCharacterRects(source, page) else ...native.charRects,
      if (append) ...[PdfRect.empty, ...ocrCharacterRects(crop, page)],
    ],
    fragments: const [],
  );
}
