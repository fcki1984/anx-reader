import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/db/schema.dart' show ftsCurrentView;
import 'package:anx_cloud_server/search/fts_service.dart';
import 'package:anx_cloud_server/search/semantic_index.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_cloud_server/storage/pdf_recognition.dart';
import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:anx_cloud_server/storage/pdf_corrections.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import 'pdf_fixture.dart';

// Fix only the semantic ranking. The PDF, FTS rows, page locators, current
// edition checks, and combined ranking still use their production paths.
class _RankedPdf extends SemanticIndex {
  _RankedPdf(AnxCloudApp app, this.hits)
      : super(app.db, app.blobStore, app.fts.indexBookIfNeeded, () => false);
  final List<SemanticHit> hits;

  @override
  SemanticModel get selected => SemanticModel.bge;

  @override
  Future<List<SemanticHit>> search(String query, String key,
          {String? book, int limit = 20, Future<void>? abort}) async =>
      hits.take(limit).toList();

  @override
  Map<String, SemanticBookState> bookStates(SemanticModel model,
          [String? book]) =>
      {'sample': (state: 'current', done: hits.length, total: hits.length)};

  @override
  List<SemanticHit> hydrate(List<SemanticHit> hits) => hits;

  @override
  Future<SemanticPage> searchPage(String query, String key,
          {String? book,
          int offset = 0,
          int? limit,
          bool metadataOnly = false,
          Future<void>? abort}) async =>
      (
        hits: hits.skip(offset).take(limit ?? hits.length).toList(),
        total: hits.length,
        byBook: {'sample': hits.length}
      );
}

class _HybridSearch extends FtsSearchService {
  _HybridSearch(AnxCloudApp app, List<SemanticHit> hits)
      : semantics = _RankedPdf(app, hits),
        super(db: app.db, blobStore: app.blobStore);

  @override
  final SemanticIndex semantics;
}

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late StoredBlob pdf;
  late Database db;
  const key = 'sample';
  Future<StoredBlob> store(String id, Uint8List bytes) async {
    final blob = await app.blobStore
        .putBytes(bytes, kind: 'book', originalFileName: 'book.pdf');
    app.db.registerBlob(blob);
    db.execute('''
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,
        create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?, 'fixture', ?, ?, 'pdf', '', '', '', '', '', 1)
    ''', [id, blob.md5, blob.sha256]);
    return blob;
  }

  void work({String revision = '', String? job}) {
    db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_work
        (book_key,file_sha256,revision,job_json,text_revision)
      VALUES (?,?,?,?,?)
    ''', [key, pdf.sha256, job == null ? 'done' : 'active', job, revision]);
  }

  Map<String, dynamic> data(String text, {bool partial = false}) => {
        if (partial) 'partial': true,
        'lines': [
          for (final line in text.split('\n'))
            {
              'text': line,
              'box': [0.0, 0.0, 1.0, 1.0]
            }
        ]
      };

  void machine(int page, String text, {bool partial = false, String? sha}) {
    db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_pages
        (book_key,file_sha256,page,revision,partial,data_json)
      VALUES (?,?,?, 'page',?,?)
    ''', [
      key,
      sha ?? pdf.sha256,
      page,
      partial ? 1 : 0,
      jsonEncode(data(text, partial: partial))
    ]);
  }

  Future<void> correct(int page, String? text, {bool partial = false}) =>
      app.db.writeTxn(() {
        final id = '${PdfCorrections.bookId(pdf.md5)}/$page';
        final row = db.select("""
          SELECT payload_json FROM reading_data_items
          WHERE kind='corrections' AND item_key=?
        """, [id]).firstOrNull;
        final version = app.db.nextServerHlc(nodeId: 'editor');
        final value =
            text == null ? null : jsonEncode(data(text, partial: partial));
        final item = row == null
            ? ThoughtVersions.initial(version, value!)
            : ThoughtVersions.fromJson(jsonDecode(row['payload_json']))
                .write(version, value);
        app.db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {id: item.toJson()},
          sourceDevice: 'editor',
        );
      });

  _HybridSearch hybrid(List<(int, String)> ranked) {
    final service = _HybridSearch(app, [
      for (final (n, (page, text)) in ranked.indexed)
        (
          id: 'ranked',
          length: text.length,
          entityKey: null,
          sectionIndex: page - 1,
          sectionTotal: 3,
          start: 0,
          n: n,
          book: key,
          sha: pdf.sha256,
          title: 'fixture',
          format: 'pdf',
          chapter: '第 $page 页',
          locator: 'epubcfi(/6/${page * 2})',
          text: text,
          score: 1.0 / (n + 1),
        ),
    ]);
    addTearDown(service.close);
    return service;
  }

  Future<String> read(int page) async {
    final tools = <String, ReaderTool>{};
    addLibraryTools(tools,
        fts: app.fts,
        grants: {'current_chapter_content'},
        bookKey: key,
        currentCfi: 'epubcfi(/6/${page * 2})',
        fileSha256: pdf.sha256);
    return (await tools['read_chapter']!.invoke({}))['content'] as String;
  }

  List<SearchHit> hits(String query) =>
      app.fts.search(query: query, scope: 'passages', bookKey: key);
  String? revision() => db.select(
      'SELECT revision FROM fts_current WHERE book_key=?',
      [key]).firstOrNull?['revision'] as String?;
  Future<void> idle() async {
    for (var i = 0; i < 500 && app.fts.getStatus()['indexing'] == true; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(app.fts.getStatus()['indexing'], false);
    expect(app.fts.getStatus()['indexError'], false);
  }

  bool poppler;
  try {
    poppler = Process.runSync('pdftotext', ['-v']).exitCode == 0;
  } on ProcessException {
    poppler = false;
  }
  group('PDF reading text', () {
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('reader_text_');
      app = AnxCloudApp(dataDir: dir.path);
      db = app.db.db;
      pdf = await store(key, pdfFixture());
    });
    tearDown(() async {
      await app.close();
      await dir.delete(recursive: true);
    });

    test(
        'a confirmed page uses the current edition and rejects stale OCR and grants',
        () async {
      work();
      machine(2, '机器整页');
      machine(4, '超出原页');
      await correct(2, '校正后整页');
      Future<PdfPageRead> page(int n, {String? sha}) async => confirmedPdfPage(
          fts: app.fts,
          bookKey: key,
          fileSha256: sha ?? pdf.sha256,
          grants: {'current_chapter_content'},
          page: n,
          currentCfi: 'epubcfi(/6/4)');
      final result = await page(2);
      expect(result.image!.take(2), [0xff, 0xd8]);
      expect(result.data['content'], '校正后整页');
      expect(result.data['locator'], 'epubcfi(/6/4)');
      expect(result.current(), isTrue);
      await expectLater(page(1), throwsFormatException);
      await expectLater(page(2, sha: 'other-edition'), throwsFormatException);
      await expectLater(read(4), throwsFormatException);
      await correct(2, '另一处变更');
      expect(result.current(), isFalse);
    });

    test(
        'only one complete layer per physical page reaches search and chapter tools',
        () async {
      work();
      machine(1, '扫描封面完整结果可检索\n下一行');
      machine(2, '机器整页优先来源可检索');
      machine(3, '局部机器', partial: true);
      machine(2, '不同原件', sha: 'other-edition');
      machine(4, '超出原页');
      await correct(1, '局部人工', partial: true);
      expect(await app.fts.indexBookIfNeeded(key), 3);
      final cover = hits('扫描封面').single;
      expect(cover.locator, 'epubcfi(/6/2)');
      expect(cover.sectionIndex, 0);
      expect(cover.sectionTotal, 3);
      expect(cover.preview, await read(1));
      final selected = app.fts.selectedPassage(
          key, pdf.sha256, cover.entityKey, cover.anchor!,
          paragraph: true)!;
      expect(selected.preview, '扫描封面完整结果可检索');
      expect(selected.toJson()['pdfRevision'], isNotNull);
      expect(selected.pdfRevision, cover.pdfRevision);
      expect(await app.fts.selectedLocator(selected), isNull);
      expect(hits('机器整页').single.preview, await read(2));
      expect(hits('LOCAL READER').single.preview, await read(3));
      for (final excluded in ['局部机器', '局部人工', '不同原件', '超出原页', '中文检索']) {
        expect(hits(excluded), isEmpty, reason: excluded);
      }
      expect(PdfCorrections.read(app.db, pdf.md5).pages[1], '局部人工');
      expect(app.fts.pdfGaps(0)['books'], isEmpty);
      final old = await FtsSearchService.searchPage(app.db.dbPath,
          query: '机器整页',
          scope: 'passages',
          bookKey: key,
          offset: 0,
          limit: 1,
          exact: true);
      expect(app.fts.pdfHitsCurrent(old), true);
      expect(old, hasLength(1));
      machine(2, '机器整页重新识别来源可检索');
      work(revision: 'new');
      expect(app.fts.pdfHitsCurrent(old), false);
      expect(hits('机器整页'), isEmpty);
      expect(await read(2), '机器整页重新识别来源可检索');
      expect(app.fts.search(query: '机器整页', scope: 'passages'), isEmpty);
      expect(await app.fts.searchBook(key, '机器整页'), isEmpty);
      expect(revision(), isNull);
      await app.fts.indexBookIfNeeded(key);
      expect(app.fts.pdfHitsCurrent(old), false);
      expect((await app.fts.searchBook(key, '机器整页')).single.preview,
          await read(2));
      expect(hits('机器整页').single.sectionIndex, 1);
      await correct(2, '人工整页最高优先来源可检索');
      expect(hits('机器整页'), isEmpty);
      await app.fts.indexBookIfNeeded(key);
      expect(hits('人工整页').single.preview, await read(2));
      await correct(2, null);
      expect(await read(2), '机器整页重新识别来源可检索');
      expect(hits('人工整页'), isEmpty);
      expect(hits('机器整页'), isEmpty);
      await app.fts.indexBookIfNeeded(key);
      expect(hits('机器整页').single.preview, await read(2));
      machine(2, '∑ × ≈');
      work(revision: 'symbols');
      await app.fts.indexBookIfNeeded(key);
      expect(await read(2), '∑ × ≈');
      expect(hits('中文检索'), isEmpty);
      machine(2, '  \n ');
      work(revision: 'blank');
      await app.fts.indexBookIfNeeded(key);
      expect(hits('中文检索').single.preview, await read(2));
      db.execute('DELETE FROM pdf_ocr_pages WHERE book_key=?', [key]);
      work(revision: 'cleared');
      expect(hits('扫描封面'), isEmpty);
      await app.fts.indexBookIfNeeded(key);
      await expectLater(read(1), throwsFormatException);
      expect(hits('中文检索').single.locator, 'epubcfi(/6/4)');
      expect(app.fts.pdfGaps(0)['books'].single['ranges'], [
        [1, 1, 'partial']
      ]);
    });

    test(
        'OCR leaves current, stale and missing books distinct until an explicit build',
        () async {
      await store('untouched', pdfFixture(pages: 4));
      await store('no-index', pdfFixture(pages: 5));
      await app.fts.indexBookIfNeeded(key);
      await app.fts.indexBookIfNeeded('untouched');
      final before = revision();
      db.execute('''
        CREATE TEMP TABLE refreshed(book TEXT);
        CREATE TEMP TRIGGER count_refresh AFTER INSERT ON fts_book_status
        BEGIN INSERT INTO refreshed VALUES(NEW.book_key); END;
      ''');
      work(job: '{"pages":[1,2,3]}');
      expect(revision(), before, reason: 'planning alone must not change text');
      for (var i = 1; i <= 3; i++) {
        machine(i, '完成第$i页的整页识别文字');
        work(revision: 'page-$i');
        expect(revision(), isNull);
        expect(db.select('SELECT * FROM refreshed'), isEmpty);
      }
      expect(app.fts.search(query: '完成第'), isEmpty);
      expect(app.fts.search(query: '完成第', scope: 'passages', bookKey: key),
          isEmpty);
      expect(await app.fts.searchBook(key, '完成第'), isEmpty);
      expect(await app.fts.searchBook('no-index', '中文检索'), isEmpty);
      await idle();
      expect(db.select('SELECT * FROM refreshed'), isEmpty);
      expect(app.fts.bookStatuses(),
          {key: 'stale', 'untouched': 'current', 'no-index': 'missing'});
      final summary = app.fts.getStatus();
      expect(summary['unindexedBooks'], 1);
      expect(summary['staleBooks'], 1);
      expect(summary['pendingBooks'], 2);
      expect(summary['indexedBooks'], 1);
      await app.fts.indexBookIfNeeded(key);
      expect(db.select('SELECT * FROM refreshed').single['book'], key);
      expect(hits('完成第'), hasLength(3));
      expect(app.fts.getStatus()['indexedBooks'], 2);
      expect(File('${app.db.dbPath}.semantic').existsSync(), false);
      final published = revision();
      work(revision: 'page-3', job: '{"pages":[3]}');
      expect(revision(), published);
      await idle();
      expect(db.select('SELECT * FROM refreshed'), hasLength(1));
    });

    test('a delayed extractor cannot publish the previous OCR snapshot',
        () async {
      machine(1, '旧文字层');
      work(revision: 'old');
      final inFlight = app.fts.indexBookIfNeeded(key);
      machine(1, '当前文字层');
      work(revision: 'new');
      expect(await inFlight, 0);
      expect(hits('旧文字层'), isEmpty);
      await idle();
      expect(hits('当前文字层'), isEmpty);
      await app.fts.indexBookIfNeeded(key);
      expect(hits('当前文字层').single.preview, await read(1));
      final stale = read(1);
      work(revision: 'newer');
      await expectLater(stale, throwsFormatException);
    });

    test(
        'upgrade retains untouched PDFs and indexes pre-upgrade scan pages without a new job',
        () async {
      await store('unaffected', pdfFixture(pages: 4));
      await app.fts.reindexLibrary();
      db.execute('DROP VIEW fts_current');
      db.execute('ALTER TABLE pdf_ocr_work DROP COLUMN text_revision');
      db.execute('''
        CREATE VIEW fts_current AS SELECT * FROM fts_book_status;
      ''');
      db.execute('INSERT INTO pdf_ocr_work VALUES(?,?,?,NULL)',
          [key, pdf.sha256, 'legacy']);
      machine(1, '升级前扫描封面');
      machine(2, '升级前整页文字');
      app.db.setMeta('fts_sources_version', '5');
      await app.close();
      app = AnxCloudApp(dataDir: dir.path);
      db = app.db.db;
      expect(app.fts.getStatus()['indexedBooks'], 1);
      expect((await app.fts.reindexLibrary())['booksProcessed'], 1);
      expect(hits('升级前扫描封面').single.preview, await read(1));
      expect(hits('升级前整页文字').single.preview, await read(2));
      expect(hits('中文检索'), isEmpty);
      expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    });

    test('a 2.1.6 native-first index expires while OCR-first books stay usable',
        () async {
      final already = await store('already', pdfFixture(pages: 4));
      db.execute(
          'ALTER TABLE pdf_ocr_work ADD COLUMN prefer_ocr INTEGER NOT NULL DEFAULT 0');
      db.execute('''
        INSERT INTO pdf_ocr_work(book_key,file_sha256,revision,text_revision,prefer_ocr)
        VALUES('already',?,'job','published',1)
      ''', [already.sha256]);
      db.execute('''
        INSERT INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
        VALUES('already',?,2,'ocr',0,?)
      ''', [already.sha256, jsonEncode(data('原本就优先使用机器文字'))]);
      await app.fts.reindexLibrary();
      // The old native-first index contains page 2's native text even though
      // the machine layer was available on the server.
      work(
          revision: 'old',
          job:
              '{"engine":"rapid","scope":"local","pages":[3],"total":3,"preferOcr":true}');
      machine(2, '旧库保留的机器文字');
      db.execute(
          "UPDATE fts_sources SET revision='pdf-v2:0:0:old' WHERE kind='passage' AND id=?",
          [key]);
      db.execute('DROP VIEW fts_current');
      db.execute(
          ftsCurrentView.replaceFirst("':1:'", "':' || w.prefer_ocr || ':'"));
      app.db.setMeta('fts_sources_version', '6');
      expect(hits('中文检索'), isNotEmpty);
      expect(app.fts.bookStatuses()['already'], 'current');
      await app.close();
      app = AnxCloudApp(dataDir: dir.path);
      db = app.db.db;
      expect(app.db.getMeta('fts_sources_version'), '7');
      expect(app.fts.bookStatuses(), {key: 'stale', 'already': 'current'});
      expect(await read(2), '旧库保留的机器文字');
      expect(hits('中文检索'), isEmpty);
      expect(hits('旧库保留'), isEmpty);
      expect((await app.fts.searchBook('already', '原本就优先')).single.preview,
          '原本就优先使用机器文字');
      final recognition = PdfRecognition(app.db, key, pdf.sha256);
      expect(recognition.state()['job']['pages'], [3]);
      expect(jsonEncode(recognition.manifest()), isNot(contains('preferOcr')));
      expect(recognition.read(2)!['lines'].single['text'], '旧库保留的机器文字');
      expect((await app.fts.reindexLibrary())['booksProcessed'], 1);
      expect(hits('旧库保留').single.preview, await read(2));
      expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    });

    test(
        'a selection in flight cannot return a superseded citation or adjacent page',
        () async {
      await app.fts.indexBookIfNeeded(key);
      const second = 'epubcfi(/6/4)';
      expect(app.fts.adjacentPassage(key, second, -1), isNull,
          reason: 'page 1 is blank');
      expect(app.fts.adjacentPassage(key, second, 1)!.preview,
          contains('LOCAL READER'));
      expect(app.fts.adjacentPassage(key, second, 2), isNull);
      final citations = <Map<String, dynamic>>[];
      final tool = passageTool(
          fts: app.fts,
          key: key,
          model: null,
          citations: citations,
          abort: Completer<void>().future,
          verify: () {},
          select: (query, lookup, verify) async {
            final previous = await lookup(query);
            expect(previous.single['excerpt'], contains('中文检索'));
            machine(2, '另一浏览器更新的识别文字');
            work(revision: 'changed');
            return previous;
          });
      final result = await tool.invoke({'query': '中文检索'});
      expect(result['indexStatus'], 'stale');
      expect(result['passages'], isEmpty);
      expect(citations, isEmpty);
      expect(app.fts.adjacentPassage(key, second, 1), isNull);
      expect(await read(2), '另一浏览器更新的识别文字');
      await app.fts.indexBookIfNeeded(key);
      expect(app.fts.adjacentPassage(key, 'epubcfi(/6/6)', -1)!.preview,
          await read(2));
    });

    test('PDF semantic hits use physical pages including an empty cover',
        () async {
      await app.fts.indexBookIfNeeded(key);
      final service = hybrid([(3, await read(3))]);
      final hit =
          (await service.searchSemantic('读者', SemanticModel.bge.key, book: key))
              .single;
      expect(hit.sectionIndex, 2);
      expect(hit.sectionTotal, 3);
      expect(hit.locator, 'epubcfi(/6/6)');
      expect(hit.chapter, '第 3 页');
      expect(hit.pdfRevision, revision());
      machine(3, '重识别之后的页面正文');
      work(revision: 'new');
      expect(service.pdfHitsCurrent([hit]), isFalse);
      expect(await service.searchBook(key, '读者', model: SemanticModel.bge.key),
          isEmpty);
      expect(service.building, false);
    });

    test('a PDF word on another page cannot take a semantic hit or its score',
        () async {
      work(revision: 'ports');
      machine(1, 'harbor harbor harbor');
      machine(2, 'dock along the eastern river');
      machine(3, 'ships undocked yesterday');
      await app.fts.indexBookIfNeeded(key);
      final service = hybrid([(3, await read(3))]);
      const query = 'harbor dock';
      final words = await service.searchBook(key, query);
      expect(words.map((h) => h.sectionIndex), [0, 1]);
      final hits =
          await service.searchBook(key, query, model: SemanticModel.bge.key);
      expect(hits.map((h) => h.sectionIndex), [0, 2, 1]);
      expect(hits[1].preview, 'ships undocked yesterday');
      expect(hits[1].locator, 'epubcfi(/6/6)');
      final citations = <Map<String, dynamic>>[];
      final tool = passageTool(
          fts: service,
          key: key,
          model: SemanticModel.bge.key,
          citations: citations,
          verify: () {},
          abort: Completer<void>().future);
      await tool.invoke({'query': query});
      expect(citations.map((c) => c['locator']), hits.map((h) => h.locator));
      expect(citations[1]['excerpt'], 'ships undocked yesterday');
      expect(citations[1]['chapter'], '第 3 页');
    });

    test('merge only the overlapping PDF ranges when a phrase repeats',
        () async {
      work(revision: 'pages');
      machine(1, '清晨渡口的白帆');
      machine(2, '识别后待校正的渡口');
      await correct(2, '清晨渡口的白帆');
      machine(3, '黄昏渡口的晚霞');
      await app.fts.indexBookIfNeeded(key);
      final service = hybrid([(2, await read(2)), (1, await read(1))]);
      final hits =
          await service.searchBook(key, '渡口', model: SemanticModel.bge.key);
      expect(hits.map((h) => h.sectionIndex), [0, 1, 2]);
      expect(hits.map((h) => h.snippetMatch), everyElement('渡口'));
      expect(hits[1].preview, '清晨渡口的白帆');
      expect(hits[1].locator, 'epubcfi(/6/4)');
      expect(hits[2].preview, '黄昏渡口的晚霞');
    });

    test('PDF segments keep separate evidence outside the keyword excerpt',
        () async {
      work(revision: 'ranges');
      final first = '清晨渡口的白帆${'甲' * 593}';
      const second = '黄昏渡口的晚霞';
      machine(2, '$first$second');
      await app.fts.indexBookIfNeeded(key);
      final service = hybrid([(2, first), (2, second)]);
      final hits =
          await service.searchBook(key, '渡口', model: SemanticModel.bge.key);
      expect(hits, hasLength(2));
      expect(hits.first.snippetMatch, '渡口');
      expect(hits.last.preview, second);
      expect(hits.map((h) => h.sectionIndex), everyElement(1));
    });

    test('PDF matching handles collapsed spaces and relaxed CJK queries',
        () async {
      work(revision: 'words');
      machine(2, '渡口边的旧码头\nsmall     boat');
      await app.fts.indexBookIfNeeded(key);
      final service = hybrid([(2, await read(2))]);
      for (final query in ['small boat', '渡口在哪里']) {
        final hits =
            await service.searchBook(key, query, model: SemanticModel.bge.key);
        expect(hits.single.locator, 'epubcfi(/6/4)');
        expect(hits.single.entityKey, startsWith('$key#'));
      }
    });

    test('changing OCR retires previous vectors without requesting a model',
        () async {
      await app.fts.indexBookIfNeeded(key);
      final scope = jsonEncode([app.db.libraryId, app.db.generation]);
      final model = SemanticModel.bge.key;
      final id = sha256
          .convert(utf8.encode(jsonEncode([
            'passages-v1',
            scope,
            key,
            'pdf',
            pdf.sha256,
            revision(),
            model
          ])))
          .toString();
      // Recreate a previously completed local cache. No model or service is called.
      final cache = sqlite3.open('${app.db.dbPath}.semantic');
      try {
        cache.execute('''
          CREATE TABLE editions(id TEXT PRIMARY KEY, scope TEXT NOT NULL, book TEXT NOT NULL,
            model TEXT NOT NULL, total INTEGER NOT NULL, done INTEGER NOT NULL, UNIQUE(book,model));
        ''');
        cache.execute('INSERT INTO editions VALUES(?,?,?,?,1,1)',
            [id, scope, key, model]);
      } finally {
        cache.dispose();
      }
      Future<Map> status() async =>
          (await app.fts.semantics.status(key))['models'].first;
      expect((await status())['readyBooks'], 1);
      machine(2, '语义复用必须依据当前页');
      work(revision: 'changed');
      expect((await status())['readyBooks'], 0);
      await app.fts.indexBookIfNeeded(key);
      expect((await status())['readyBooks'], 0);
      expect((await status())['stored'], 1);
      expect(app.fts.semantics.running, false);
      expect(hits('语义复用').single.preview, await read(2));
    });
  }, skip: poppler ? false : 'Requires Poppler');
}
