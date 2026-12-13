import 'dart:io';

import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/recall.dart';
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
    final earlier = await index.recall(
        book, end.locator, RecallQuery(RecallKind.concept, 'letter'));
    expect(earlier!.passages.single.text, contains('sealed'));
    expect(
        (await index.recall(book, end.locator,
                RecallQuery(RecallKind.concept, 'midnight')))!
            .count,
        0);
    expect(
        await index.recall(
            book, 'invalid', RecallQuery(RecallKind.person, 'letter')),
        isNull);
    final oldMark = (locator: before.single.locator, text: 'still sealed');
    final newMark = (locator: end.locator, text: 'opened at midnight');
    final guide = await index
        .guideContext(book, end.locator, PassageScope.read, anchors: [
      (id: 1, locator: oldMark.locator, text: oldMark.text),
      (id: 2, locator: newMark.locator, text: newMark.text),
      (id: 3, locator: oldMark.locator, text: 'different text')
    ]);
    expect(guide.passages.single.locator, oldMark.locator);
    expect(guide.marked.keys, [1]);
    expect(
        (await index.guideContext(book, 'invalid', PassageScope.read)).passages,
        isEmpty);
    expect(
        (await index.guideContext(book, end.locator, PassageScope.chapter))
            .passages
            .single
            .locator,
        newMark.locator);
    expect((await index.guideContext(book, '', PassageScope.whole)).passages,
        hasLength(2));
    final pair = await index.comparison(book, oldMark, newMark);
    expect(pair.map((p) => p.locator), [oldMark.locator, newMark.locator]);
    expect(
        await index.comparison(
            book, oldMark, (locator: end.locator, text: 'still sealed')),
        isEmpty);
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
