import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

/// Two spine items, one keyword on both sides of the reader's current CFI.
/// Exercise the platform SQLite build without requiring a configured AI service.
Future<void> verifyBookSources() async {
  final index = BookIndex.instance;
  final book =
      Book.mock().copyWith(id: -1701, filePath: 'anx-ci-171-sources.epub');
  final file = File(book.fileFullPath);
  final zip = Archive();
  for (final entry in {
    'META-INF/container.xml':
        '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
    'package.opf':
        '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
    'a.xhtml':
        '<html><head><title>Beginning</title></head><body><p>The old letter was still sealed.</p></body></html>',
    'b.xhtml':
        '<html><head><title>Later</title></head><body><p>The letter was opened at midnight.</p></body></html>',
  }.entries) {
    zip.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  await file.writeAsBytes(ZipEncoder().encode(zip));
  try {
    final end = (await index.search(book, 'midnight')).single;
    final before = await index.search(book, 'letter',
        scope: PassageScope.read, locator: end.locator);
    expect(before.single.text, contains('still sealed'));
    final chapter = await index.search(book, 'letter',
        scope: PassageScope.chapter, locator: end.locator);
    expect(chapter.single.locator, end.locator);
    expect(
        (await index.selection(book, before.single.locator, 'still sealed'))
            ?.locator,
        before.single.locator);
    expect(await index.selection(book, end.locator, 'still sealed'), isNull);
    expect((await index.search(book, 'letter')).map((p) => p.locator),
        unorderedEquals([before.single.locator, end.locator]));
    expect(
        (await index.recent(book, end.locator)).first.text, before.single.text);
    final citation = BookCitation.match(1, before.single, 'still sealed');
    await index.remove(book.id);
    final restored =
        await index.resolve(book, citation.locator, citation.digest);
    expect(citation.quote(restored!), 'still sealed');

    // A receiving library has unrelated database IDs for the same file.
    final peer = book.copyWith(id: -1794);
    final sourceKey = await index.ensure(book);
    const model = 'fixture-local';
    final batch = await index.pending(sourceKey, model);
    expect(batch.length, 2);
    await index.cacheVectors(sourceKey, model, batch, [
      [1, 0],
      [0, 1]
    ]);
    final data = await index.packVectors(sourceKey, model, 2);
    try {
      final targetKey = await index.ensure(peer);
      expect(await index.unpackVectors(targetKey, model, 2, data), 2);
      expect(await index.unpackVectors(targetKey, model, 2, data), 0);
      final matches = await index.related(targetKey, model, [1, 0], []);
      expect(matches.single.passage.locator, before.single.locator);
      // ignore: avoid_print
      print('EPUB vector import: PASS');
    } finally {
      await index.remove(peer.id);
    }
  } finally {
    await index.remove(book.id);
    await file.delete();
  }
}
