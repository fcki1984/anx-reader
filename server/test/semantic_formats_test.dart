import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/search/fts_service.dart';
import 'package:anx_cloud_server/search/index_schedule.dart';
import 'package:anx_cloud_server/search/local_semantic.dart';
import 'package:anx_cloud_server/search/semantic_index.dart';
import 'package:anx_cloud_server/search/search_read.dart';
import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/book_text_extractor.dart';
import 'package:anx_cloud_server/storage/pdf_tools.dart';
import 'package:anx_sync_core/epub_extractor.dart';
import 'package:archive/archive.dart';
import 'package:test/test.dart';

import 'mobi_fixture.dart';
import 'pdf_fixture.dart' show pdfFixture;

// Exercise the real database, extractor, scheduling, ranking and edition
// checks even on hosts without ONNX. Identical scores force ties across pages.
class _UnitEncoder extends LocalSemantic {
  bool failNext = false;
  _UnitEncoder() : super(model: 'bge', directory: '', script: '');
  @override
  Future<List<Uint8List>> encode(List<String> texts,
      {bool query = false, Future<void>? abort}) async {
    if (failNext) {
      failNext = false;
      throw const FormatException('simulated invalid vector');
    }
    return [
      for (final text in texts)
        (Float32List(512)..[0] = text == '负例' ? -1 : 1).buffer.asUint8List()
    ];
  }
}

class _UnitFiles extends ModelFiles {
  _UnitFiles(super.dataDir);
  final encoder = _UnitEncoder();
  @override
  Future<bool> available(SemanticModel model) async => true;
  @override
  LocalSemantic worker(SemanticModel model) => encoder;
}

class _UnitIndex extends SemanticIndex {
  _UnitIndex(FtsSearchService service)
      : super(service.db, service.blobStore, service.indexBookIfNeeded,
            () => service.building);
  @override
  late final files = _UnitFiles(blobs.dataDir);
}

class _UnitSearch extends FtsSearchService {
  _UnitSearch({required super.db, required super.blobStore});
  @override
  late final semantics = _UnitIndex(this);
}

void main() {
  late Directory dir;
  late CloudDatabase db;
  late FtsSearchService fts;
  late SemanticIndex index;
  const model = SemanticModel.bge;
  final modelKey = model.key;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('semantic_formats_');
    db = CloudDatabase.open(dir.path);
    fts = _UnitSearch(db: db, blobStore: BlobStore(dir.path));
    index = fts.semantics;
    await index.change('select', modelKey);
  });
  tearDown(() async {
    await fts.close();
    db.close();
    await dir.delete(recursive: true);
  });
  Future<String> add(String key, String format, List<int> data) async {
    final blob = await fts.blobStore.putBytes(Uint8List.fromList(data),
        kind: 'book', originalFileName: 'book.$format');
    db.registerBlob(blob);
    db.db.execute('''
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,
        create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?,?,?,?,?,'','','','','',1)
    ''', [key, '合成$key', blob.md5, blob.sha256, format]);
    return blob.sha256;
  }

  Future<void> build([String? key]) async {
    await index.change('build', modelKey, book: key);
    await index.idle;
  }

  test('cancellation after encoding leaves the vector edition available',
      () async {
    await add('a', 'txt', utf8.encode('未完成的检索'));
    await build();
    await expectLater(
        index.searchPage('检索', modelKey, abort: Future<void>.value()),
        throwsA(isA<SearchCancelled>()));
    expect((await index.searchPage('检索', modelKey)).byBook, {'a': 1});
  });

  test('hybrid windows preserve rank, bridge text and every edition count',
      () async {
    final text = '${('灯塔附近${'风' * 1150}\n' * 13)}${'甲' * 1199}灯塔越界🦉\n'
        '${'乙' * 1196}段末的灯\n塔之后\n无关段落';
    await add('a', 'txt', utf8.encode(text));
    await add('b', 'txt', utf8.encode('另一座灯塔\n保持原貌'));
    await build();
    await add('pending', 'txt', utf8.encode('等待语义更新的灯塔'));
    await fts.indexBookIfNeeded('pending');

    for (final book in [null, 'a', 'pending']) {
      const query = '灯塔';
      final words = await fts.passagePage(query, book: book, limit: 100);
      final vectors = book == 'pending'
          ? <SearchHit>[]
          : (await fts.semanticPage(query, modelKey,
                  book: book, offset: 0, limit: 100))
              .hits;
      final expected = FtsSearchService.fusePassages(words.hits, vectors);
      final results = <SearchHit>[];
      String? fingerprint;
      List<Map<String, dynamic>>? counts;
      for (var offset = 0; offset <= expected.length + 1; offset += 2) {
        final page = await fts.passagePage(query,
            book: book, model: modelKey, offset: offset, limit: 2);
        fingerprint ??= page.ranking;
        counts ??= page.coverage;
        expect(page.ranking, fingerprint);
        expect(page.coverage, counts);
        expect(page.total, expected.length);
        expect(
            page.nextOffset, offset + 2 < expected.length ? offset + 2 : null);
        for (final row in page.coverage) {
          final key = row['bookKey'];
          expect(row['keywordHits'],
              words.hits.where((h) => h.bookKey == key).length);
          expect(row['semanticHits'],
              vectors.where((h) => h.bookKey == key).length);
          expect(row['hits'], expected.where((h) => h.bookKey == key).length);
        }
        results.addAll(page.hits);
      }
      expect(results.map((h) => h.toJson()), expected.map((h) => h.toJson()));
      expect(results.map((h) => h.preview), expected.map((h) => h.preview));
      expect(results.map((h) => h.anchor).toSet().length, expected.length);
      if (book == 'a') {
        expect(
            results.any((h) => h.preview?.endsWith('灯塔越界🦉') == true), isTrue);
        expect(results.any((h) => h.snippetMatch == '灯\n塔'), isTrue);
      }
    }
  });

  test('a hybrid search detects a vector edition change during keyword ranking',
      () async {
    await add('a', 'txt', utf8.encode('匹配的正文'));
    await build();
    final current = index.watchEditions('a');
    expect(current(), isTrue);
    await index.change('clear', modelKey, book: 'a');
    expect(current(), isFalse);
  });

  test('FB2 ZIP illustrations larger than 128 MiB do not enter semantic passages', () async {
    final path = Platform.environment['ANX_TEST_FB2'];
    await add('large', 'fb2.zip', await File('$path/Voyage-next.fb2.zip').readAsBytes());
    await build();
    expect(index.bookStates(model)['large']!.state, 'current');
    final matches = await index.searchPage('深层定位', modelKey, book: 'large');
    expect(matches.hits.single.text, contains('深层定位乙'));
    expect(matches.hits.single.text, isNot(contains('not-in-index')));
    expect(matches.hits.single.sectionIndex, 0);
  }, skip: Platform.environment['ANX_TEST_FB2'] == null ? 'Requires large FB2 fixtures' : false);

  test(
      'long plain text and FB2 keep searchable semantic tails beyond 2.5 million characters',
      () async {
    final raw = '${'a' * 2502000}末尾独有';
    await add('txt', 'txt', utf8.encode(raw));
    await add(
        'fb2',
        'fb2',
        utf8.encode(
            '<FictionBook><body><section><p>$raw</p></section></body></FictionBook>'));
    await index.change('batch', modelKey, batch: 16);
    await build();
    expect(index.hasErrors, isFalse);
    for (final key in ['txt', 'fb2']) {
      final state = index.bookStates(model, key)[key]!;
      expect(state.state, 'current');
      expect(state.done, greaterThan(4100));
      final last = await index.searchPage('相同分值', modelKey,
          book: key, offset: state.total - 1, limit: 1);
      expect(last.hits.single.text, endsWith('末尾独有'));
      expect(last.total, state.total);
    }
    expect(fts.getStatus()['limitedBooks'], 0);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a large PDF retries by physical page and preserves the final page',
      () async {
    const pages = 100;
    final line = 'a' * 340;
    final bytes = pdfFixture(
        pages: pages,
        pageContent: (page) =>
            'BT /A 1 Tf 3 620 Td 1.4 TL (PAGE$page) Tj T* ${"($line) Tj T* " * 400} (ENDPAGE$page) Tj ET');
    final file = File('${dir.path}/large.pdf');
    await file.writeAsBytes(bytes);
    var count = 0, size = 0;
    await for (final batch in PdfTools.textBatches(file.path)) {
      expect(batch.total, pages);
      expect(batch.first, count + 1);
      for (final page in batch.pages) {
        count++;
        expect(page.contains('ENDPAGE$count'), isTrue,
            reason: 'page=$count characters=${page.length}');
        expect('a'.allMatches(page).length, 136000);
        size += page.length;
      }
    }
    expect(size, greaterThan(12 << 20));
    expect(count, pages);
    print('physical pages=$count, extracted characters=$size');
  },
      skip: Platform.environment['ANX_LARGE_PDF_TEST'] == '1'
          ? false
          : 'Requires Poppler large-document checks',
      timeout: const Timeout(Duration(minutes: 3)));

  test(
      'a legacy truncated edition is refreshed before encoding and an indented Markdown quote reopens',
      () async {
    const key = 'legacy';
    await add(key, 'md', utf8.encode('    保留末段位置  \r\n'));
    await fts.indexBookIfNeeded(key);
    db.db.execute('DELETE FROM fts_boundaries WHERE book_key=?', [key]);
    db.db.execute(
        "UPDATE fts_sources SET limited=1 WHERE kind='passage' AND id=?",
        [key]);
    expect(index.pending(model).keys, [key]);
    await build();
    expect(index.bookStates(model)[key]!.state, 'current');
    expect(fts.getStatus()['limitedBooks'], 0);
    final hit = (await index.searchPage('末段', modelKey)).hits.single;
    expect(hit.start, 4);
    expect(hit.text, '保留末段位置');
    final anchor = 'semantic:${hit.id}:${hit.n}';
    final preview = fts.preview(
        key: key,
        sha: hit.sha,
        id: anchor,
        query: '末段',
        anchor: anchor,
        beforeOffset: 0,
        afterOffset: 0)!;
    expect(preview['quote'], hit.text);
    expect(preview['occurrence'], 0);
    expect(preview['totalOccurrences'], 1);
  });

  test(
      'a transient invalid vector is retried while permanent source gaps stay visible',
      () async {
    var now = DateTime.utc(2027, 1, 1, 1);
    final schedule = IndexSchedule(fts, clock: () => now);
    addTearDown(schedule.stop);
    await add('book', 'txt', utf8.encode('暂时中断的向量'));
    await add('empty', 'txt', utf8.encode('   '));
    schedule.configure({
      'revision': 0,
      'mode': 'semantic',
      'enabled': true,
      'time': '03:00',
      'utcOffsetMinutes': 0
    });
    (index.files as _UnitFiles).encoder.failNext = true;
    now = DateTime.utc(2027, 1, 1, 3);
    await schedule.check();
    expect(schedule.status['last']['state'], 'failed');
    expect(schedule.status['nextRunMs'],
        now.add(const Duration(minutes: 1)).millisecondsSinceEpoch);
    now = now.add(const Duration(minutes: 1));
    await schedule.check();
    expect(index.bookStates(model)['book']!.state, 'current');
    expect(index.bookStates(model)['empty']!.state, 'empty');
    expect(schedule.status.containsKey('dueAtMs'), isFalse);
  });

  test('a hard split is distinct from a paragraph and preserves UTF-16', () {
    final text = '${'甲' * 1199}🦉${'尾' * 1198}';
    final rows = BookTextExtractor.extractPlainText('$text\n新段');
    expect(rows.map((r) => r.continuesPrevious), [false, true, false]);
    expect(rows.map((r) => r.body), ['甲' * 1199, '🦉${'尾' * 1198}', '新段']);
    for (final row in rows) {
      expect(utf8.decode(utf8.encode(row.body)), row.body);
    }
  });

  test('large chapter names survive indexed, semantic and direct EPUB reads',
      () async {
    final title = '${'航' * 255}𠀀长标题末端';
    final body = '${'a' * 69000}月光尽头';
    final xml = '<FictionBook><body><section><title><p>$title</p></title>'
        '<p>$body</p></section></body></FictionBook>';
    final epub = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml',
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>'))
      ..addFile(ArchiveFile.string(
          'main.opf',
          '<package><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest>'
              '<spine><itemref idref="a"/></spine></package>'))
      ..addFile(ArchiveFile.string(
          'a.xhtml', '<html><body><h1>$title</h1><p>$body</p></body></html>')));
    final file = await File('${dir.path}/long-title.epub').writeAsBytes(epub);
    expect((await extractEpub(file.path, spineIndex: 0)).last.chapter, title);
    final data = {
      'epub': epub,
      if (hasMobiTool())
        for (final format in ['mobi', 'azw3'])
          format: mobiFixture(
              kf8: format == 'azw3',
              chapter: title,
              content: "${'a' * 1700}月光尽头"),
      'fb2': utf8.encode(xml),
      'fb2.zip': ZipEncoder()
          .encode(Archive()..addFile(ArchiveFile.string('book.fb2', xml))),
    };
    for (final entry in data.entries) {
      final key = entry.key;
      await add(key, key, entry.value);
      await fts.indexBookIfNeeded(key);
      final page = await fts.passagePage('月光尽头', book: key, exact: true);
      expect(page.hits.single.chapter, title, reason: key);
      expect(fts.search(query: '月光尽头', bookKey: key).single.chapter, title);
      await build(key);
      final state = index.bookStates(model, key)[key]!;
      final last = await index.searchPage('相同分值', modelKey,
          book: key, offset: state.total - 1, limit: 1);
      expect(last.hits.single.chapter, title, reason: key);
    }
  });

  test(
      'section identity, pending legacy labels, resumed vectors and replacement keep exact titles',
      () async {
    final prefix = '${'航' * 254}𠀀';
    final a = '${prefix}甲卷', b = '${prefix}乙卷';
    String section(String heading, String marker) =>
        '<section><title><p>$heading</p></title><p>${'a' * 3800}$marker</p></section>';
    List<int> book(String first, String second) => utf8.encode(
        '<FictionBook><body>'
        '${section(first, '第一标')}${section(second, '第二标')}${section(first, '第三标')}'
        '</body></FictionBook>');
    const key = 'group';
    final sha = await add(key, 'fb2', book(a, b));
    await fts.indexBookIfNeeded(key);
    final raw = db.db.select(
        "SELECT section_index,chapter_raw FROM fts_passages WHERE entity_type='passage' AND book_key=? ORDER BY rowid",
        [key]);
    expect(raw.where((r) => r['chapter_raw'] == a), hasLength(2));
    expect(raw.where((r) => r['chapter_raw'] == b), hasLength(1));
    expect(raw.last['chapter_raw'], '$prefix…');
    for (final (marker, heading) in [('第一标', a), ('第二标', b), ('第三标', a)]) {
      final hit =
          (await fts.passagePage(marker, book: key, exact: true)).hits.single;
      expect(hit.chapter, heading);
      expect(fts.selectedPassage(key, sha, hit.entityKey, hit.anchor!)!.chapter,
          heading);
    }
    await index.change('build', modelKey,
        book: key,
        active: () => (index.bookStates(model, key)[key]?.done ?? 0) < 2);
    await index.idle;
    expect(index.bookStates(model, key)[key]!.state, 'partial');
    await build(key);
    final semantic =
        await index.searchPage('相同分值', modelKey, book: key, limit: 100);
    expect(semantic.hits.map((h) => h.sectionIndex).toSet(), {0, 1, 2});
    for (final h in semantic.hits) {
      expect(h.chapter, h.sectionIndex == 1 ? b : a);
    }
    await add(key, 'fb2', book(b, a));
    await fts.indexBookIfNeeded(key);
    await build(key);
    expect(
        (await fts.passagePage('第二标', book: key, exact: true))
            .hits
            .single
            .chapter,
        a);
    final state = index.bookStates(model, key)[key]!;
    expect(
        (await index.searchPage('相同分值', modelKey,
                book: key, offset: state.total - 1, limit: 1))
            .hits
            .single
            .chapter,
        b);
    // Simulate an older index with a label that stops at exactly 256 code points.
    final legacy = '${'章' * 256}';
    await add('old', 'fb2', book(legacy, legacy));
    await fts.indexBookIfNeeded('old');
    await fts.close();
    db.setMeta('fts_full_headings', '');
    fts = _UnitSearch(db: db, blobStore: BlobStore(dir.path));
    index = fts.semantics;
    expect(fts.pendingBooks().map((row) => row['bookKey']), ['old']);
    expect(
        (await fts.passagePage('第一标', book: 'old', exact: true))
            .hits
            .single
            .chapter,
        legacy);
    expect((await fts.reindexLibrary())['booksProcessed'], 1);
    expect((await fts.reindexLibrary())['booksProcessed'], 0);
  });

  test(
      'large EPUB keeps the same final text in native CFIs, keywords and semantic results',
      () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml',
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>'))
      ..addFile(ArchiveFile.string(
          'main.opf',
          '<package><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest>'
              '<spine><itemref idref="a"/></spine></package>'))
      ..addFile(ArchiveFile.string('a.xhtml',
          '<html><body><p>${'青' * 1198}分区乘潮</p><img src="data:image/png;base64,${'A' * (9 << 20)}"/><p>末端金丝</p></body></html>'));
    final bytes = ZipEncoder().encode(archive);
    final file = await File('${dir.path}/large.epub').writeAsBytes(bytes);
    final native = await extractEpub(file.path, bounded: true);
    await add('large', 'epub', bytes);
    await fts.indexBookIfNeeded('large');
    for (final query in ['分区乘潮', '末端金丝']) {
      final result = await fts.passagePage(query, book: 'large', exact: true);
      expect(result.complete, isTrue);
      expect(result.total, 1);
    }
    await build();
    final state = index.bookStates(model, 'large')['large']!;
    expect(state.state, 'current');
    expect(state.done, native.length);
    final last = await index.searchPage('相同分值', modelKey,
        book: 'large', offset: state.total - 1, limit: 1);
    expect(last.hits.single.text, endsWith('末端金丝'));
    expect(last.hits.single.locator, native.last.locator);
  });

  test(
      'a corrupt EPUB chapter is reported without trusting its bytes or losing the next one',
      () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml',
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>'))
      ..addFile(ArchiveFile.string(
          'main.opf',
          '<package><manifest><item id="a" href="a.xhtml"/><item id="b" href="b.xhtml"/></manifest>'
              '<spine><itemref idref="a"/><itemref idref="b"/></spine></package>'))
      ..addFile(ArchiveFile.string(
          'a.xhtml', '<html><body>broken-chapter</body></html>')
        ..compression = CompressionType.none)
      ..addFile(
          ArchiveFile.string('b.xhtml', '<html><body>完好的后文</body></html>'));
    final bytes = ZipEncoder().encode(archive);
    final offset = latin1.decode(bytes).indexOf('broken-chapter');
    expect(offset, isNonNegative);
    bytes[offset] ^= 1;
    await add('broken', 'epub', bytes);
    await fts.indexBookIfNeeded('broken');
    final result = await fts.passagePage('完好的后文', book: 'broken', exact: true);
    expect(result.total, 1);
    expect(result.complete, isFalse);
    expect(result.coverage.single['reason'], contains('第 1 节'));
    expect(fts.search(query: 'chapter'), isEmpty);
    await build();
    expect(
        index.bookStates(model, 'broken')['broken']!.state, isNot('current'));
    expect(Directory(fts.blobStore.tmpRoot).listSync(), isEmpty);
  });

  test(
      'bounded EPUB refuses missing spine text while normal reads keep valid sections',
      () async {
    for (final missing in ['item', 'href', 'entry', 'body']) {
      final file = File('${dir.path}/$missing.epub');
      final archive = Archive()
        ..addFile(ArchiveFile.string('META-INF/container.xml',
            '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>'))
        ..addFile(ArchiveFile.string(
            'main.opf',
            '<package><manifest><item id="a" href="a.xhtml"/>'
                '${missing == 'item' ? '' : missing == 'href' ? '<item id="b"/>' : '<item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>'}'
                '</manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>'))
        ..addFile(
            ArchiveFile.string('a.xhtml', '<html><body>可核实章节</body></html>'));
      if (missing == 'body') {
        archive.addFile(ArchiveFile.string('b.xhtml',
            '<html xmlns="http://www.w3.org/1999/xhtml"><head/></html>'));
      }
      final bytes = ZipEncoder().encode(archive);
      await file.writeAsBytes(bytes);
      expect((await extractEpub(file.path)).first.text, '可核实章节');
      await expectLater(
          extractEpub(file.path, bounded: true), throwsFormatException);
      await add(missing, 'epub', bytes);
    }
    await build();
    expect(index.bookStates(model).values.map((s) => s.state),
        everyElement('limited'));
    expect(index.pending(model), isEmpty);
  });

  test(
      'plain text, Markdown and FB2 share verified rows, tails and exact pagination',
      () async {
    final text = '${'甲' * 599}🦉${'乙' * 12400}末尾独有';
    final fb2 =
        '<FictionBook><body><section><title><p>潮水</p></title><p>$text</p></section></body></FictionBook>';
    final keys = {
      for (final format in ['txt', 'md', 'markdown'])
        format: await add(format, format, utf8.encode(text)),
      'fb2': await add('fb2', 'fb2', utf8.encode(fb2)),
      'fb2.zip': await add(
          'fb2.zip',
          'fb2.zip',
          ZipEncoder()
              .encode(Archive()..addFile(ArchiveFile.string('a.FB2', fb2)))),
    };
    await add('negative', 'txt', utf8.encode('负例'));
    expect(index.pending(model).length, 6);
    await build();
    expect(index.hasErrors, isFalse);
    expect(index.pending(model), isEmpty);
    final all = await index.searchPage('相同分值', modelKey);
    expect(all.byBook.keys.toSet(), keys.keys.toSet());
    expect(all.total, all.hits.length);
    final metadata =
        await index.searchPage('相同分值', modelKey, metadataOnly: true);
    expect(metadata.hits.map((h) => h.text), everyElement(isEmpty));
    expect(
        metadata.hits.map((h) => h.length), all.hits.map((h) => h.text.length));
    expect(index.hydrate(metadata.hits.skip(20).take(7).toList()),
        all.hits.skip(20).take(7));

    final ids = <String>[];
    for (var offset = 0; offset < all.total + 7; offset += 7) {
      final page =
          await index.searchPage('相同分值', modelKey, offset: offset, limit: 7);
      expect(page.total, all.total);
      expect(page.byBook, all.byBook);
      ids.addAll(page.hits.map((h) => '${h.book}:${h.n}'));
    }
    expect(ids, all.hits.map((h) => '${h.book}:${h.n}'));
    expect(ids.toSet(), hasLength(ids.length));
    for (final key in keys.keys) {
      final matches = all.hits.where((h) => h.book == key).toList();
      expect(matches.length, greaterThan(20));
      expect(matches.map((h) => h.text).join(), text);
      expect(matches.last.text, endsWith('末尾独有'));
      for (final h in matches) {
        expect(h.sha, keys[key]);
        final row = db.db.select(
            'SELECT body_raw,section_index,section_total FROM fts_passages WHERE entity_key=?',
            [h.entityKey]).single;
        final raw = row['body_raw'] as String;
        expect(raw.substring(h.start, h.start + h.text.length), h.text);
        expect(h.sectionIndex, row['section_index']);
        expect(h.sectionTotal, row['section_total']);
      }
      final last = matches.last;
      final anchor = 'semantic:${last.id}:${last.n}';
      expect(index.passage(key, anchor)?.text, last.text);
      final choice =
          fts.selectedPassage(key, last.sha, anchor, anchor, paragraph: true)!;
      expect(choice.preview, last.text);
      expect(choice.locator, last.locator);
      expect(fts.selectedPassage('negative', last.sha, anchor, anchor), isNull);
      expect(fts.selectedPassage(key, last.sha, anchor, 'other'), isNull);
      expect(fts.selectedPassage(key, 'other', anchor, anchor), isNull);
      expect(index.passage(key, anchor, offset: -1)?.n, last.n - 1);
      expect(index.passage(key, anchor, offset: 1), isNull);
      expect(index.passage('negative', anchor), isNull);
      expect(
          index.passage(key, 'semantic:${last.id}:${last.n + 1}', offset: -1),
          isNull);
    }
    final first = all.hits.first;
    final key = first.book;
    final anchor = 'semantic:${first.id}:${first.n}';
    db.db.execute(
        'UPDATE fts_book_status SET indexed_at_ms=indexed_at_ms+1 WHERE book_key=?',
        [key]);
    expect(index.bookStates(model)[key]!.state, 'stale');
    expect(fts.selectedPassage(key, first.sha, anchor, anchor), isNull);
    expect(index.passage(key, anchor), isNull);
    await build(key);
    expect(index.bookStates(model)[key]!.state, 'current');
    expect(index.passage(key, anchor), isNull);
    await add(key, key, utf8.encode('替换原件'));
    expect(index.bookStates(model)[key]!.state, 'stale');
    await expectLater(index.searchPage('末尾', modelKey, book: key),
        throwsA(isA<SemanticUnavailable>()));
    await expectLater(
        index.change('build', modelKey, selection: {key: keys[key]!}),
        throwsA(isA<SemanticUnavailable>()));
  });

  test(
      'coverage partitions unavailable, failed, empty, unbuilt and current editions',
      () async {
    await add('missing', 'txt', utf8.encode('没有原件'));
    db.db.execute("UPDATE books SET file_sha256=NULL WHERE book_key='missing'");
    await add('broken', 'fb2', utf8.encode('格式不正确'));
    await add('none', 'txt', utf8.encode('   '));
    await add('protected', 'mobi', mobiFixture(protected: true));
    await add('good', 'txt', utf8.encode('山外青山'));
    await add('unsupported', 'cbz', utf8.encode('漫画'));
    await build();
    await add('later', 'md', utf8.encode('未建立'));
    final status = await index.status(null);
    expect(status['books'], fts.getStatus()['totalBooks']);
    expect(status['books'], 6);
    final report = status['models'].first;
    expect(report['readyBooks'], 1);
    expect(report['emptyBooks'], 1);
    expect(report['failedBooks'], 2);
    expect(report['unavailableBooks'], 1);
    expect(report['unindexedBooks'], 1);
    expect(index.pending(model).keys, ['later']);
    expect((await index.searchPage('山', modelKey)).byBook, {'good': 1});
  });

  test(
      'Kindle builds on the selected schedule and uses verified excerpts, never converted paths',
      () async {
    for (final format in ['mobi', 'azw3']) {
      await add(format, format, mobiFixture(kf8: format == 'azw3'));
    }
    var now = DateTime.utc(2027, 1, 1);
    final schedule = IndexSchedule(fts, clock: () => now);
    addTearDown(schedule.stop);
    await schedule.check();
    expect(index.pending(model), hasLength(2));
    schedule.configure({
      'enabled': true,
      'time': '01:20',
      'mode': 'semantic',
      'utcOffsetMinutes': 0,
      'revision': 0
    });
    now = DateTime.utc(2027, 1, 1, 1, 20);
    await schedule.check();
    expect(schedule.status['last']['state'], 'complete');
    expect(schedule.status['last']['semantic'], 2);
    final result = await index.searchPage('山巅晨雾', modelKey);
    expect(result.byBook, {'mobi': 1, 'azw3': 1});
    for (final h in result.hits) {
      expect(h.text, contains('山巅晨雾'));
      expect(h.entityKey, '${h.book}#0');
      expect(h.locator, isEmpty);
    }
    now = now.add(const Duration(days: 1));
    await schedule.check();
    expect(schedule.status['last']['semantic'], 0);
  }, skip: hasMobiTool() ? false : 'Requires libmobi-tools');

  test(
      'pinned local BGE ranks actual Kindle, FB2, plain text and Markdown originals',
      () async {
    await fts.close();
    fts = FtsSearchService(db: db, blobStore: BlobStore(dir.path));
    index = fts.semantics;
    await index.change('select', modelKey);
    final text = '山巅晨雾雁群归来。';
    final xml =
        '<FictionBook><body><section><p>$text</p></section></body></FictionBook>';
    for (final format in [
      'txt',
      'md',
      'markdown',
      'mobi',
      'azw3',
      'fb2',
      'fb2.zip'
    ]) {
      final bytes = switch (format) {
        'mobi' || 'azw3' => mobiFixture(kf8: format == 'azw3'),
        'fb2' => utf8.encode(xml),
        'fb2.zip' => ZipEncoder()
            .encode(Archive()..addFile(ArchiveFile.string('a.fb2', xml))),
        _ => utf8.encode(text)
      };
      await add(format, format, bytes);
    }
    await build();
    expect(index.hasErrors, isFalse);
    final matches = await index.searchPage('清晨山峰云雾', modelKey);
    expect(matches.byBook, {
      for (final f in [
        'txt',
        'md',
        'markdown',
        'mobi',
        'azw3',
        'fb2',
        'fb2.zip'
      ])
        f: 1
    });
    expect(matches.hits.map((h) => h.text), everyElement(contains(text)));
  },
      skip: hasMobiTool() &&
              Platform.environment['ANX_LOCAL_MODELS_DIR'] != null &&
              Platform.environment['ANX_LOCAL_WORKER'] != null
          ? false
          : 'Requires mounted BGE and libmobi-tools');
}
