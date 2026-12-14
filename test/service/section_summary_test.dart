import 'dart:io';
import 'package:anx_reader/models/toc_item.dart';
import 'package:anx_reader/service/ai/section_summary.dart';
import 'package:anx_reader/service/book_index/epub_extractor.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('volume covers descendant sections, not a similarly named next volume',
      () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final book = File('${dir.path}/test.epub');
    final zip = Archive();
    void add(String file, String text) =>
        zip.addFile(ArchiveFile.string(file, text));
    add('META-INF/container.xml',
        '<container><rootfile full-path="O/package.opf"/></container>');
    add('O/package.opf',
        '<package><manifest><item id="x" href="x.html"/><item id="y" href="y.html"/></manifest><spine><itemref idref="x"/><itemref idref="y"/></spine></package>');
    add('O/x.html',
        '<html><body><p>Front</p><p id="a">Alpha</p><p id="b">Beta</p></body></html>');
    add('O/y.html',
        '<html><body><p>Gamma</p><p id="c">Delta</p></body></html>');
    await book.writeAsBytes(ZipEncoder().encode(zip));
    TocItem item(String href, [List<TocItem> children = const []]) => TocItem(
        id: href,
        href: href,
        label: 'Section',
        level: 0,
        startPage: 0,
        startPercentage: 0,
        subitems: children);
    final a = item('O/x.html#a'),
        b = item('O/x.html#b'),
        c = item('O/y.html#c');
    final volume = item('', [a, b]);
    final targets = ChapterTarget.fromToc([volume, c]);
    Future<String> read(TocItem n) =>
        epubTextRange(book.path, targets[n]!.start, targets[n]!.end);
    expect(await read(a), 'Alpha');
    expect(await read(b), matches(RegExp(r'Beta\s+Gamma')));
    expect(await read(volume), matches(RegExp(r'^Alpha\s+Beta\s+Gamma$')));
    expect(await read(c), 'Delta');
    expect(targets[volume]!.key, isNot(targets[a]!.key));
    await expectLater(epubTextRange(book.path, a.href, 'O/x.html#wrong'),
        throwsFormatException);
    final text = 'a' * 11999 + '🎵' + 'b' * 100;
    final request = SectionSummary(targets[a]!, 'short', text);
    expect(request.parts.join(), text);
    expect(request.parts.first.length, 11999);
    expect(request.requests, 3);
  });
}
