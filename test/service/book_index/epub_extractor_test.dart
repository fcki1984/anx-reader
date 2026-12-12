import 'dart:io';

import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('anx-epub-'));
  tearDown(() => temp.deleteSync(recursive: true));

  String writeBook(Map<String, String> resources) {
    final archive = Archive();
    resources.forEach((name, data) {
      archive.addFile(ArchiveFile.string(name, data));
    });
    final file = File('${temp.path}/sample.epub');
    file.writeAsBytesSync(ZipEncoder().encode(archive));
    return file.path;
  }

  String oneChapter(String body) => writeBook({
        'META-INF/container.xml': _container,
        'EPUB/content.opf': _package,
        'EPUB/text/a.xhtml': '<html xmlns="http://www.w3.org/1999/xhtml">'
            '<head><title>测试章节</title></head><body>$body</body></html>',
      });

  test('follows spine order and skips nav and images without renumbering',
      () async {
    final path = writeBook({
      'META-INF/container.xml': _container,
      'EPUB/content.opf': '''
        <opf:package xmlns:opf="http://www.idpf.org/2007/opf">
          <opf:metadata/><opf:manifest>
            <opf:item id="a" href="text/a.xhtml" media-type="application/xhtml+xml"/>
            <opf:item id="b" href="../%E4%B9%A6%20B.xhtml" media-type="application/xhtml+xml"/>
            <opf:item id="img" href="image.png" media-type="image/png"/>
            <opf:item id="toc" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>
          </opf:manifest>
          <opf:spine>
            <opf:itemref idref="toc"/><opf:itemref idref="b"/>
            <opf:itemref idref="img"/><opf:itemref idref="a"/>
          </opf:spine>
        </opf:package>
      ''',
      'EPUB/nav.xhtml': '''
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="page-list"><a href="text/a.xhtml#start">99</a></nav>
          <nav epub:type="toc"><a href="text/a.xhtml#start">第一章</a></nav>
        </body></html>
      ''',
      '书 B.xhtml': '''
        <html xmlns="http://www.w3.org/1999/xhtml">
          <head/><body><h1>序</h1>
          <section><p>乙<strong>中</strong>文。</p></section></body>
        </html>
      ''',
      'EPUB/text/a.xhtml': '<html><title>书名</title><body>'
          '<script>ignored</script><div hidden>hidden</div>'
          '<p id="start">  甲&amp;乙<br>正文</p></body></html>',
    });
    final passages = await extractEpub(path);
    expect(passages.map((e) => e.chapter), ['序', '第一章']);
    expect(passages.map((e) => e.text), ['序\n乙中文。', '甲&乙\n正文']);
    expect(passages.map((e) => e.locator), [
      'epubcfi(/6/4!/4,/2/1:0,/4/2/3:2)',
      'epubcfi(/6/8!/4/6,/1:2,/3:2)',
    ]);
  });

  test('preserves XML element paths, character offsets and heading changes',
      () async {
    final path = oneChapter(
      '<p><i>  甲</i>乙<!--note-->丙<![CDATA[丁]]>😀\r\n戊  </p>'
      '<h2>二</h2><table><tr><td>终</td></tr></table>',
    );
    final passages = await extractEpub(path);
    expect(passages.map((e) => e.chapter), ['测试章节', '二']);
    expect(passages.map((e) => e.text), ['甲乙丙丁😀 戊', '二\n终']);
    expect(passages.map((e) => e.locator), [
      'epubcfi(/6/2!/4/2,/2/1:2,/3:7)',
      'epubcfi(/6/2!/4,/4/1:0,/6/2/2/1:1)',
    ]);
  });

  test('groups paragraphs and keeps UTF-16 boundaries inside a long run',
      () async {
    final a = '甲' * 310;
    final b = '乙' * 260;
    final c = '${'丙' * 599}😀${'丁' * 500}';
    final path = oneChapter('<p>$a</p><p>$b</p><p>$c</p>');
    final passages = await extractEpub(path);
    expect(passages.map((e) => e.text),
        ['$a\n$b', c.substring(0, 599), c.substring(599)]);
    expect(passages.map((e) => e.locator), [
      'epubcfi(/6/2!/4,/2/1:0,/4/1:260)',
      'epubcfi(/6/2!/4/6,/1:0,/1:599)',
      'epubcfi(/6/2!/4/6,/1:599,/1:1101)',
    ]);
  });

  test('follows EPUB 2 NCX fragments within one HTML document', () async {
    final path = writeBook({
      'META-INF/container.xml': _container,
      'EPUB/content.opf': _package,
      'EPUB/toc.ncx': '''
        <ncx><navMap><navPoint>
          <navLabel><text>目录章节</text></navLabel>
          <content src="text/a.xhtml#start"/>
        </navPoint><navPoint>
          <navLabel><text>第二章</text></navLabel>
          <content src="text/a.xhtml#%E4%BA%8C"/>
        </navPoint></navMap></ncx>
      ''',
      'EPUB/text/a.xhtml': '<html><body><p id="start">正文<p id="二">下一段',
    });
    final passages = await extractEpub(path);
    expect(passages.map((e) => e.chapter), ['目录章节', '第二章']);
    expect(passages.map((e) => e.text), ['正文', '下一段']);
    expect(passages.map((e) => e.locator), [
      'epubcfi(/6/2!/4/2,/1:0,/1:2)',
      'epubcfi(/6/2!/4/4,/1:0,/1:3)',
    ]);
  });

  test('reports missing package, skips image-only chapters', () async {
    await expectLater(
        extractEpub(writeBook({'other': ''})), throwsA(isA<FormatException>()));
    expect(await extractEpub(oneChapter('<p><img src="x"/></p>')), isEmpty);
  });
}

const _container = '''
<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="EPUB/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>
''';

const _package = '''
<package xmlns="http://www.idpf.org/2007/opf">
  <metadata/>
  <manifest>
    <item id="a" href="text/a.xhtml" media-type="application/xhtml+xml"/>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
  </manifest>
  <spine toc="ncx"><itemref idref="a"/></spine>
</package>
''';
