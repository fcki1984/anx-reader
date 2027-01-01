import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/db/cloud_database.dart';
import 'package:anx_cloud_server/search/fts_service.dart';
import 'package:anx_cloud_server/search/index_schedule.dart';
import 'package:anx_cloud_server/search/local_semantic.dart';
import 'package:anx_cloud_server/search/semantic_index.dart';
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
