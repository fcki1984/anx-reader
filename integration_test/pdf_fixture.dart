import 'dart:convert';

/// Builds a valid 3-page PDF 1.4 binary with exact xref offsets:
/// - Page 1: text layer with wide horizontal margins (tests search & auto-crop)
/// - Page 2: two-column text layout (tests 2-column reflow ordering)
/// - Page 3: pure vector/image-only content with ZERO text layer (tests scanned PDF notes)
List<int> buildThreePageTestPdf({String? secondPage}) {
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
  addObj(7, streamObj(secondPage ?? page2Content));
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
