import 'dart:convert';
import 'dart:io';

import 'generate_toc.dart';
import 'section.dart';
import 'package:archive/archive_io.dart';
import 'package:uuid/uuid.dart';

String _escapeXml(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

Future<File> writeEpub(
  Directory cacheDir,
  String titleString,
  String authorString,
  List<Section> sections, {
  String? sourceMd5,
}) async {
  return writeEpubSections(
      cacheDir, titleString, authorString, Stream.fromIterable(sections),
      sourceMd5: sourceMd5);
}

Future<File> writeEpubSections(
  Directory cacheDir,
  String titleString,
  String authorString,
  Stream<Section> input, {
  String? sourceMd5,
}) async {
  // create epub
  final epubDir = await cacheDir.createTemp('anx-convert-');
  try {
    // mimetype
    final mimetypeFile = File('${epubDir.path}/mimetype');
    mimetypeFile.createSync();
    mimetypeFile.writeAsStringSync('application/epub+zip');

    // META-INF/container.xml
    final metainfDir = Directory('${epubDir.path}/META-INF');
    metainfDir.createSync();
    // The library identifies TXT imports by the original text's digest.
    // Retain that identity even though the EPUB contains generated UUIDs.
    if (sourceMd5 != null) {
      File('${metainfDir.path}/anx-txt.md5').writeAsStringSync(sourceMd5);
    }
    final containerFile = File('${epubDir.path}/META-INF/container.xml');
    containerFile.createSync();
    containerFile.writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''');

    // OEBPS
    final oebpsDir = Directory('${epubDir.path}/OEBPS');
    oebpsDir.createSync();

    // xhtml
    final xhtmlDir = Directory('${oebpsDir.path}/xhtml');
    xhtmlDir.createSync();
    final sections = <Section>[];
    await for (final section in input) {
      final i = sections.length;
      final xhtmlFile = File('${xhtmlDir.path}/$i.xhtml');
      xhtmlFile.createSync();

      final rawTitle = section.title.trim();
      final level = section.level.clamp(1, 6);
      final content = section.content;

      // Keep just the table of contents while writing one resource at a time.
      final fallback = rawTitle.isEmpty && !section.continuation
          ? const LineSplitter()
              .convert(content)
              .firstWhere((line) => line.trim().isNotEmpty, orElse: () => '')
          : '';
      sections.add(Section(rawTitle, fallback, section.level,
          continuation: section.continuation));
      final heading = rawTitle.isEmpty
          ? ''
          : '    <h$level>${_escapeXml(rawTitle)}</h$level>';

      final paragraphLines = content
          .split('\n')
          .map((e) => e.trim())
          .where((line) => line.isNotEmpty)
          .map((line) => '    <p>${_escapeXml(line)}</p>')
          .toList();

      final bodyBuffer = StringBuffer();
      if (heading.isNotEmpty) {
        bodyBuffer.writeln(heading);
      }
      for (final line in paragraphLines) {
        bodyBuffer.writeln(line);
      }

      final bodyContent = bodyBuffer.toString().trimRight();

      xhtmlFile.writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head>
    <title>${_escapeXml(rawTitle.isEmpty ? titleString : rawTitle)}</title>
  </head>
  <body>
${bodyContent.isEmpty ? '' : '$bodyContent\n'}
  </body>
</html>''');
    }

    // content.opf
    final contentFile = File('${oebpsDir.path}/content.opf');
    contentFile.createSync();
    final manifestItems = List.generate(
            sections.length,
            (index) =>
                '    <item id="item$index" href="xhtml/$index.xhtml" media-type="application/xhtml+xml"/>')
        .join('\n');
    final spineItems = List.generate(
            sections.length, (index) => '    <itemref idref="item$index"/>')
        .join('\n');

    contentFile.writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="pub-id">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>${_escapeXml(titleString)}</dc:title>
    <dc:creator>${_escapeXml(authorString)}</dc:creator>
    <dc:identifier id="pub-id">urn:uuid:${const Uuid().v4()}</dc:identifier>
  </metadata>

  <manifest>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="css" href="style.css" media-type="text/css"/>
    $manifestItems
  </manifest>

  <spine toc="ncx">
    $spineItems
  </spine>
</package>''');

    // toc.ncx
    final tocFile = File('${oebpsDir.path}/toc.ncx');
    tocFile.createSync();
    tocFile.writeAsStringSync('''<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1" xml:lang="zh-CN">
  <head>
    <meta name="dtb:uid" content="urn:uuid:${const Uuid().v4()}"/>
    <meta name="dtb:depth" content="1"/>
    <meta name="dtb:totalPageCount" content="${sections.length}"/>
  </head>
  <docTitle>
    <text>${_escapeXml(titleString)}</text>
  </docTitle>
  <navMap>
    ${generateNestedToc(sections)}
  </navMap>
</ncx>''');

    // style.css
    final styleFile = File('${oebpsDir.path}/style.css');
    styleFile.createSync();
    styleFile.writeAsStringSync('''body {

}
''');
    // zip
    final zipFile = File('${epubDir.path}.epub');
    try {
      final encoder = ZipFileEncoder();
      encoder.create(zipFile.path);
      try {
        await encoder.addFile(mimetypeFile, 'mimetype', ZipFileEncoder.store);
        await encoder.addDirectory(metainfDir);
        await encoder.addDirectory(oebpsDir);
      } finally {
        await encoder.close();
      }
      return zipFile;
    } catch (e) {
      if (await zipFile.exists()) await zipFile.delete();
      rethrow;
    }
  } finally {
    await epubDir.delete(recursive: true);
  }
}
