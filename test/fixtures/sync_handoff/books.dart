import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:image/image.dart' as img;

import '../../../integration_test/pdf_fixture.dart';

const epubPath = 'file/夜航.epub';
const pdfPath = 'file/Corners.pdf';
const comicPath = 'file/Sea.cbz';

const firstText = '渡船靠岸时，天还没亮。';
const secondText = '灯塔里传来钟声，海面慢慢亮了。';
const firstPosition = 'epubcfi(/6/2!/4/2/1:0)';
const secondPosition = 'epubcfi(/6/4!/4/2/1:0)';
final selection = 'epubcfi(/6/2!/4/2,/1:0,/1:${firstText.length})';

Map<String, dynamic> get readingSample => {
      'file': epubPath,
      'resume': [
        {'cfi': firstPosition, 'text': firstText},
        {'cfi': secondPosition, 'text': secondText},
      ],
      'selection': {'cfi': selection, 'text': firstText},
    };

List<int> _epub() {
  const mime = 'application/epub+zip';
  final zip = Archive()
    ..addFile(
        ArchiveFile.noCompress('mimetype', mime.length, ascii.encode(mime)));
  for (final entry in {
    'META-INF/container.xml': '''
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="book.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>''',
    'book.opf': '''
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="id">urn:uuid:bc013f46-025f-4619-bf63-3d3f99a5c709</dc:identifier>
    <dc:title>夜航</dc:title><dc:language>zh</dc:language>
    <meta property="dcterms:modified">2026-01-01T00:00:00Z</meta>
  </metadata>
  <manifest>
    <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
    <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
  </manifest>
  <spine><itemref idref="a"/><itemref idref="b"/></spine>
</package>''',
    'nav.xhtml': '''
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>目录</title></head>
  <body><nav epub:type="toc"><ol><li><a href="a.xhtml">码头</a></li><li><a href="b.xhtml">灯塔</a></li></ol></nav></body>
</html>''',
    for (final (name, title, text) in [
      ('a', '码头', firstText),
      ('b', '灯塔', secondText)
    ])
      '$name.xhtml':
          '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>$title</title></head><body><p>$text</p></body></html>',
  }.entries) {
    zip.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  return ZipEncoder().encodeBytes(zip);
}

List<int> _comic() {
  final zip = Archive();
  for (final n in [10, 1, 2]) {
    final page = img.Image(width: 128, height: 192)
      ..clear(img.ColorRgb8(20 * n, 70, 50));
    img.drawString(page, '$n', font: img.arial24, x: 30, y: 30);
    zip.addFile(ArchiveFile.bytes('book/$n.png', img.encodePng(page)));
  }
  return ZipEncoder().encodeBytes(zip);
}

// Only the first device creates originals. Other devices consume the bytes
// carried by the WebDAV client, including the archive's original timestamps.
Map<String, List<int>> makeBooks() => {
      epubPath: _epub(),
      pdfPath: buildThreePageTestPdf(secondPage: '''
BT /F1 30 Tf 90 690 Td (ALPHA) Tj ET
BT /F1 30 Tf 400 120 Td (DELTA) Tj ET
'''),
      comicPath: _comic(),
    };
