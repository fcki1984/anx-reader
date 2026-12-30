import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/search/fts_service.dart';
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

  void work({bool prefer = false, String revision = '', String? job}) {
    db.execute('''
      INSERT OR REPLACE INTO pdf_ocr_work
        (book_key,file_sha256,revision,job_json,prefer_ocr,text_revision)
      VALUES (?,?,?, ?,?,?)
    ''', [key, pdf.sha256, job ?? 'done', job, prefer ? 1 : 0, revision]);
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

  Future<String> read(int page) async {
    final tools = <String, ReaderTool>{};
    addLibraryTools(tools,
        fts: app.fts,
        grants: {'current_chapter_content'},
        readerQuery: '当前页',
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
      expect(hits('中文检索').single.preview, await read(2));
      expect(hits('LOCAL READER').single.preview, await read(3));
      for (final excluded in ['局部机器', '局部人工', '不同原件', '超出原页', '机器整页']) {
        expect(hits(excluded), isEmpty, reason: excluded);
      }
      expect(PdfCorrections.read(app.db, pdf.md5).pages[1], '局部人工');
      expect(app.fts.pdfGaps(0)['books'], isEmpty);
      final old = await FtsSearchService.searchPage(app.db.dbPath,
          query: '中文检索',
          scope: 'passages',
          bookKey: key,
          offset: 0,
          limit: 1,
          exact: true);
      expect(app.fts.pdfHitsCurrent(old), true);
      work(prefer: true, revision: 'new');
      expect(app.fts.pdfHitsCurrent(old), false);
      expect(hits('中文检索'), isEmpty);
      expect(await read(2), '机器整页优先来源可检索');
      await app.fts.prepare('passages', null);
      expect(app.fts.pdfHitsCurrent(old), false);
      expect((await app.fts.searchBook(key, '机器整页')).single.preview,
          await read(2));
      expect(hits('机器整页').single.sectionIndex, 1);
      work(revision: 'new');
      expect(hits('机器整页'), isEmpty);
      await app.fts.prepare('passages', key);
      expect(hits('中文检索').single.preview, await read(2));
      expect(hits('扫描封面').single.preview, await read(1));
      work(prefer: true, revision: 'new');
      expect(hits('中文检索'), isEmpty);
      await app.fts.prepare('passages', key);
      expect(hits('机器整页').single.preview, await read(2));
      await correct(2, '人工整页最高优先来源可检索');
      expect(hits('机器整页'), isEmpty);
      await app.fts.prepare('passages', key);
      expect(hits('人工整页').single.preview, await read(2));
      await correct(2, null);
      await app.fts.prepare('passages', key);
      expect(hits('机器整页').single.preview, await read(2));
      machine(2, '∑ × ≈');
      work(prefer: true, revision: 'symbols');
      await app.fts.prepare('passages', key);
      expect(await read(2), '∑ × ≈');
      expect(hits('中文检索'), isEmpty);
      machine(2, '  \n ');
      work(prefer: true, revision: 'blank');
      await app.fts.prepare('passages', key);
      expect(hits('中文检索').single.preview, await read(2));
      db.execute('DELETE FROM pdf_ocr_pages WHERE book_key=?', [key]);
      work(prefer: true, revision: 'cleared');
      expect(hits('扫描封面'), isEmpty);
      await app.fts.prepare('passages', key);
      await expectLater(read(1), throwsFormatException);
      expect(hits('中文检索').single.locator, 'epubcfi(/6/4)');
      expect(app.fts.pdfGaps(0)['books'].single['ranges'], [
        [1, 1, 'partial']
      ]);
    });

    test('a batch refreshes only an existing index once and creates no vectors',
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
        work(prefer: true, revision: 'page-$i');
        expect(revision(), isNull);
        expect(db.select('SELECT * FROM refreshed'), isEmpty);
      }
      for (var i = 0; i < 20; i++) {
        app.fts.refreshPdf(key);
      }
      app.fts.refreshPdf('no-index');
      await idle();
      expect(db.select('SELECT * FROM refreshed').single['book'], key);
      expect(hits('完成第'), hasLength(3));
      expect(app.fts.getStatus()['indexedBooks'], 2);
      expect(File('${app.db.dbPath}.semantic').existsSync(), false);
      final published = revision();
      work(prefer: true, revision: 'page-3', job: '{"pages":[3]}');
      expect(revision(), published);
      app.fts.refreshPdf(key);
      await idle();
      expect(db.select('SELECT * FROM refreshed'), hasLength(1));
    });

    test('a delayed extractor cannot publish the previous OCR snapshot',
        () async {
      machine(1, '旧文字层');
      work(prefer: true, revision: 'old');
      final inFlight = app.fts.indexBookIfNeeded(key);
      machine(1, '当前文字层');
      work(prefer: true, revision: 'new');
      app.fts.refreshPdf(key);
      expect(await inFlight, 0);
      expect(hits('旧文字层'), isEmpty);
      await idle();
      expect(hits('当前文字层').single.preview, await read(1));
      final stale = read(1);
      work(prefer: true, revision: 'newer');
      await expectLater(stale, throwsFormatException);
    });

    test(
        'upgrade retains untouched PDFs and indexes pre-upgrade scan pages without a new job',
        () async {
      await store('unaffected', pdfFixture(pages: 4));
      await app.fts.reindexLibrary();
      db.execute('DROP VIEW fts_current');
      db.execute('ALTER TABLE pdf_ocr_work DROP COLUMN prefer_ocr');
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
      expect(hits('中文检索').single.preview, await read(2));
      expect(hits('升级前整页文字'), isEmpty);
      expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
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
      work(prefer: true, revision: 'changed');
      expect((await status())['readyBooks'], 0);
      await app.fts.indexBookIfNeeded(key);
      expect((await status())['readyBooks'], 0);
      expect((await status())['stored'], 1);
      expect(app.fts.semantics.running, false);
      expect(hits('语义复用').single.preview, await read(2));
    });
  }, skip: poppler ? false : 'Requires Poppler');
}
