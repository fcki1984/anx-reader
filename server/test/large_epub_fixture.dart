import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

const largeEpubChapters = 3203;
const largeEpubTextChars = 900 * largeEpubChapters;

/// Synthetic EPUB with a unique phrase in the final paragraph of chapter 3203.
/// The bulk of the ZIP consists of stored, opaque resources outside the spine.
void writeLargeEpub(File outputFile, {int imageMiB = 129}) {
  const chapters = largeEpubChapters;
  final content = '江畔星光映着潮汐。' * 100;
  assert(content.length * chapters == largeEpubTextChars);
  final output = OutputFileStream(outputFile.path);
  try {
    final zip = ZipEncoder()..startEncode(output);
    zip.add(ArchiveFile.string('mimetype', 'application/epub+zip')
      ..compression = CompressionType.none);
    zip.add(ArchiveFile.string('META-INF/container.xml', _container));
    final manifest = StringBuffer(), spine = StringBuffer();
    // Stored ballast stands in for opaque image bytes. Never allocate a
    // complete archive or a single multi-hundred-MiB byte array in the test.
    final image = Uint8List(1 << 20);
    for (var i = 0; i < imageMiB; i++) {
      zip.add(ArchiveFile.bytes('OPS/$i.jpg', image)
        ..compression = CompressionType.none);
      manifest.write('<item id="i$i" href="$i.jpg" media-type="image/jpeg"/>');
    }
    for (var i = 1; i <= chapters; i++) {
      manifest.write(
          '<item id="c$i" href="ch%20$i.xhtml" media-type="application/xhtml+xml"/>');
      spine.write('<itemref idref="c$i"/>');
      final end = i == chapters ? '<p>海面上，末章潮声响起。</p>' : '';
      zip.add(ArchiveFile.string(
          'OPS/ch $i.xhtml',
          '<html xmlns="http://www.w3.org/1999/xhtml"><head><title>测试</title></head>'
              '<body><h1>第$i章</h1><p>$content</p>$end</body></html>'));
    }
    zip.add(ArchiveFile.string('OPS/main.opf',
        '<package xmlns="http://www.idpf.org/2007/opf"><metadata/><manifest>$manifest</manifest><spine>$spine</spine></package>'));
    zip.endEncode();
  } finally {
    output.closeSync();
  }
}

const _container =
    '<container><rootfiles><rootfile full-path="OPS/main.opf" media-type="application/oebps-package+xml"/></rootfiles></container>';
