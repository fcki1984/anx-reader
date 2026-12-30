import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Synthetic Chinese CID font, repeated text, empty page, English OCR target
/// and a large unused object to require byte ranges. No downloaded book data.
Uint8List pdfFixture(
    {int pages = 3, String? image, String Function(int page)? pageContent}) {
  final objects = <String>[];
  String stream(String value) =>
      '<< /Length ${value.length} >>\nstream\n$value\nendstream';
  String hex(String s) =>
      s.codeUnits.map((n) => n.toRadixString(16).padLeft(4, '0')).join();
  objects.add('<< /Type /Catalog /Pages 2 0 R /Outlines 7 0 R >>');
  objects.add(
      '<< /Type /Pages /Count $pages /Kids [${List.generate(pages, (i) => "${9 + 2 * i} 0 R").join(' ')}] >>');
  objects.add(
      '<< /Type /Font /Subtype /Type0 /BaseFont /STSong-Light /Encoding /UniGB-UCS2-H /DescendantFonts [4 0 R] >>');
  objects.add(
      '<< /Type /Font /Subtype /CIDFontType0 /BaseFont /STSong-Light /CIDSystemInfo << /Registry (Adobe) /Ordering (GB1) /Supplement 4 >> /DW 1000 >>');
  objects.add('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>');
  objects.add(stream(' ' * 200000));
  objects.add('<< /Type /Outlines /First 8 0 R /Last 8 0 R /Count 1 >>');
  objects.add('<< /Title (Chinese) /Parent 7 0 R /Dest [11 0 R /Fit] >>');
  for (var i = 0; i < pages; i++) {
    objects.add(
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 480 640] /Resources << /Font << /C 3 0 R /A 5 0 R >> >> /Contents ${10 + 2 * i} 0 R >>');
    objects.add(stream(pageContent?.call(i + 1) ??
        switch (i) {
          0 => '0.2 0.4 0.6 rg 0 200 480 440 re f',
          2 => image ??
              'BT /A 36 Tf 55 490 Td (READ THIS PAGE) Tj 0 -80 Td (LOCAL READER) Tj ET',
          _ =>
            'BT /C 24 Tf 30 560 Td <${hex("海上明月海上明月")}> Tj 0 -60 Td <${hex("中文检索第三节")}> Tj ET'
        }));
  }
  final pdf = StringBuffer('%PDF-1.6\n');
  final xref =
      StringBuffer('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final (i, obj) in objects.indexed) {
    xref.writeln('${pdf.length.toString().padLeft(10, '0')} 00000 n ');
    pdf.writeln('${i + 1} 0 obj\n$obj\nendobj');
  }
  final xrefPos = pdf.length;
  pdf.write(
      '${xref}trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xrefPos\n%%EOF\n');
  return ascii.encode(pdf.toString());
}

// The browser uses a genuinely image-only third page. Rasterize the synthetic
// text locally, then embed a grayscale bitmap with no searchable text layer.
void main(List<String> args) {
  if (args.length == 2) {
    File(args.first).writeAsBytesSync(pdfFixture(pages: int.parse(args.last)));
    return;
  }
  final file = File(args.single)..writeAsBytesSync(pdfFixture());
  final raster = Process.runSync(
      'pdftoppm',
      [
        '-f',
        '3',
        '-l',
        '3',
        '-singlefile',
        '-gray',
        '-scale-to',
        '1280',
        file.path
      ],
      stdoutEncoding: null);
  if (raster.exitCode != 0) throw StateError('Unable to render synthetic scan');
  final bytes = raster.stdout as Uint8List;
  final header = ascii.encode('P5\n960 1280\n255\n');
  if (ascii.decode(bytes.sublist(0, header.length)) != ascii.decode(header))
    throw StateError('Unexpected PGM');
  final pixels = zlib.encode(Uint8List.sublistView(bytes, header.length));
  final hex = pixels.map((n) => n.toRadixString(16).padLeft(2, '0')).join();
  final image =
      'q 480 0 0 640 0 0 cm BI /W 960 /H 1280 /CS /G /BPC 8 /F [/AHx /Fl] ID\n$hex>\nEI Q';
  file.writeAsBytesSync(pdfFixture(image: image));
}
