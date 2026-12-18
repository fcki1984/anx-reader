import 'dart:io';

import 'package:archive/archive.dart';

void writeEpub(String path, String content, {String toc = ''}) {
  final archive = Archive();
  for (final entry in {
    'META-INF/container.xml': '<container><rootfiles>'
        '<rootfile full-path="package.opf"/></rootfiles></container>',
    'package.opf': '''
      <package><metadata/><manifest>
        <item id="part" href="part.xhtml" media-type="application/xhtml+xml"/>
        <item id="nav" href="toc.xhtml" properties="nav"/>
      </manifest><spine><itemref idref="part"/></spine></package>
    ''',
    if (toc.isNotEmpty)
      'toc.xhtml': '<html><body><nav>$toc</nav></body></html>',
    'part.xhtml': '<html xmlns="http://www.w3.org/1999/xhtml">'
        '<head><title>文档标题</title></head><body>$content</body></html>',
  }.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  File(path).writeAsBytesSync(ZipEncoder().encode(archive));
}

List<List<String>> writeAdjacentBook(String path,
    {String fixture = 'adjacent'}) {
  final rows = File('test/fixtures/embedding_bench/$fixture.tsv')
      .readAsLinesSync()
      .skip(1)
      .map((s) => s.split('\t'))
      .toList();
  final body = StringBuffer(), toc = StringBuffer();
  for (final (i, row) in rows.indexed) {
    final (first, last) = i.isEven ? (row[2], row[3]) : (row[3], row[2]);
    body.write('<h1 id="a$i">记录</h1><p>$first</p><h2>附录</h2><p>$last</p>'
        '<h1 id="b$i">记录</h1><p>${row[4]}</p>');
    toc.write('<a href="part.xhtml#a$i">记录</a><a href="part.xhtml#b$i">记录</a>');
  }
  writeEpub(path, body.toString(), toc: toc.toString());
  return rows;
}
