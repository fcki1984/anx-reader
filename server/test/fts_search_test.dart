import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/storage/pdf_recognition.dart';
import 'package:anx_cloud_server/storage/pdf_review.dart';
import 'package:anx_cloud_server/search/fts_service.dart';
import 'package:anx_cloud_server/storage/blob_store.dart';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart' show windows1251;
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'large_epub_fixture.dart';
import 'mobi_fixture.dart';
import 'pdf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server;
  late Map<String, String> headers;
  Uri url(String path) =>
      Uri.parse('http://127.0.0.1:${server.port}/api/$path');
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fts_');
    app = AnxCloudApp(dataDir: dir.path);
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final device =
        await app.auth.issueDeviceToken(deviceName: 'test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
  });
  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });
  Future<StoredBlob> store(String format, Uint8List body) async {
    final blob = await app.blobStore
        .putBytes(body, kind: 'book', originalFileName: 'a.$format');
    app.db.registerBlob(blob);
    return blob;
  }

  void book(String id, StoredBlob blob, {String title = '江边来信'}) {
    app.db.db.execute('''
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?,?,?,?,?,'','','','','',1)
    ''', [id, title, blob.md5, blob.sha256, blob.ext.substring(1)]);
  }

  Future<Map> search(String q,
      {String scope = 'all',
      bool exact = false,
      int offset = 0,
      int limit = 10,
      String? key}) async {
    final res = await http.get(
        url('search').replace(queryParameters: {
          'q': q,
          'scope': scope,
          if (exact) 'exact': '1',
          'offset': '$offset',
          'limit': '$limit',
          if (key != null) 'bookKey': key
        }),
        headers: headers);
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(res.body) as Map;
  }

  test(
      'settings catalogue distinguishes source states and binds manual batches to exact editions',
      () async {
    Future<Map> catalog() async {
      final result = await http.get(url('search/catalog'), headers: headers);
      expect(result.statusCode, 200, reason: result.body);
      return jsonDecode(result.body);
    }

    Future<void> start(Map args, int code) async {
      final result = await http.post(url('search/reindex'),
          headers: headers, body: jsonEncode({'background': true, ...args}));
      expect(result.statusCode, code, reason: result.body);
      while (app.fts.building) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    final ready = await store('txt', utf8.encode('海边微风'));
    book('ready', ready);
    book('old', ready);
    await app.fts.reindexLibrary();
    final before = app.db.db
        .select("SELECT indexed_at_ms FROM fts_current WHERE book_key='ready'")
        .single['indexed_at_ms'];
    final revised = await store('txt', utf8.encode('微风吹拂'));
    book('old', revised);
    book('missing', ready);
    book('gone', ready);
    book('removed', ready);
    book('comic', await store('cbz', utf8.encode('图册')));
    book('empty', await store('txt', utf8.encode('   ')));
    final broken = await store('epub', utf8.encode('broken'));
    book('broken', broken, title: '解析失败的书');
    app.db.db.execute("""
      UPDATE books SET file_sha256=NULL WHERE book_key='gone';
      UPDATE books SET is_deleted=1 WHERE book_key='removed';
    """);
    app.db.setMeta('search_semantic_model', 'off');
    expect((await http.get(url('search/catalog'))).statusCode, 401);
    final first = await catalog();
    final books = first['books'] as List;
    expect(books, hasLength(7));
    expect(books.every((b) => !b.containsKey('semantic')), isTrue);
    expect(books.singleWhere((b) => b['bookKey'] == 'comic')['keywords'],
        'unsupported');
    expect(
        books.singleWhere((b) => b['bookKey'] == 'old')['keywords'], 'stale');
    expect(books.singleWhere((b) => b['bookKey'] == 'gone')['keywords'],
        'unavailable');
    expect(books.singleWhere((b) => b['bookKey'] == 'missing')['keywords'],
        'missing');
    expect(books.singleWhere((b) => b['bookKey'] == 'ready')['keywords'],
        'current');
    expect(app.fts.building, false);
    expect(app.fts.semantics.running, false);
    expect(app.fts.getStatus()['pendingBooks'], 4);

    await start({'selection': {}}, 400);
    await start({
      'selection': {'old': ready.sha256, 'ready': ready.sha256}
    }, 409);
    await start({
      'selection': {'gone': ready.sha256}
    }, 409);
    await start({
      'selection': {'comic': ready.sha256}
    }, 409);
    await start({
      'selection': {'old': revised.sha256},
      'force': true
    }, 400);
    expect(app.fts.getStatus()['pendingBooks'], 4);
    await start({
      'selection': {
        'old': revised.sha256,
        'ready': ready.sha256,
        'broken': broken.sha256
      }
    }, 202);
    expect(app.fts.getStatus()['pendingBooks'], 2);
    expect(
        app.db.db
            .select(
                "SELECT indexed_at_ms FROM fts_current WHERE book_key='ready'")
            .single['indexed_at_ms'],
        before);
    expect((await search('微风吹拂', key: 'old'))['hits'], hasLength(1));
    expect(app.fts.getStatus()['extractionFailedBooks'], 1);
    expect(app.fts.getStatus()['emptyBooks'], 0);
    expect(app.fts.getStatus(bookKey: 'ready')['indexError'], false);
    // Titles remain searchable while the unselected books have no index.
    expect(app.fts.getStatus()['metadataPending'], isTrue);
    expect((await search('解析失败的书', scope: 'books'))['hits'], hasLength(1));
    expect(app.fts.getStatus()['pendingBooks'], 2);
    final next = await catalog();
    final bad =
        (next['books'] as List).singleWhere((b) => b['bookKey'] == 'broken');
    expect(bad['keywords'], 'failed');
    expect(bad['reason'], isNotEmpty);
    expect(next['tasks'].single['failures'].single['bookKey'], 'broken');
    expect(jsonEncode(await search('微风', key: 'ready')),
        isNot(contains('解析失败的书')));
    final retry =
        await app.fts.reindexLibrary(selection: {'broken': broken.sha256});
    expect(retry['booksProcessed'], 1);
    expect((await app.fts.reindexLibrary())['booksProcessed'], 2);
    expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    final ordered = (await catalog())['books'] as List;
    expect(ordered.singleWhere((b) => b['bookKey'] == 'empty')['keywords'],
        'empty');
    expect(app.fts.getStatus()['unavailableBooks'], 1);
    expect(app.fts.getStatus()['emptyBooks'], 1);
    expect(app.fts.getStatus()['extractionFailedBooks'], 1);
    expect(app.fts.getStatus()['failedBooks'], 3);
  });

  test(
      'catalogue and PDF coverage remove only current human confirmations without reindexing',
      () async {
    final pdf = await store(
        'pdf',
        pdfFixture(
            pages: 6,
            pageContent: (page) => page <= 3
                ? '0 0 100 100 re f'
                : 'BT /A 12 Tf 25 500 Td (X) Tj ET'));
    book('pdf', pdf);
    await app.fts.reindexLibrary();
    final review = PdfReview(PdfRecognition(app.db, 'pdf', pdf.sha256));
    final stamp = app.fts.getStatus()['lastIndexedAtMs'];
    Map page(int n) => {
          'page': n,
          'revision': review.read(n)?['revision'] ?? '',
          'source': 'native'
        };
    for (final (action, n) in [
      ('confirmEmpty', 2),
      ('confirm', 4),
      ('confirm', 5)
    ]) {
      review.batch(action, [page(n)], 'fixture');
    }
    final gaps = app.fts.pdfGaps(0)['books'].single;
    expect(gaps['gapPages'], 3);
    expect(gaps['ranges'], [
      [1, 1, 'empty'],
      [3, 3, 'empty'],
      [6, 6, 'sparse']
    ]);
    final row = app.fts.catalog()['books'].single;
    expect(row['keywords'], 'current');
    expect(row['gapPages'], 3);
    expect(row['ranges'], gaps['ranges']);
    expect(app.fts.getStatus(bookKey: 'pdf')['pdfGapPages'], 3);
    expect(app.fts.getStatus()['pdfGapPages'], 3);
    expect(app.fts.getStatus()['pdfGapBooks'], 1);
    for (final n in [1, 3, 6]) {
      review.batch(n == 6 ? 'confirm' : 'confirmEmpty', [page(n)], 'fixture');
    }
    expect(app.fts.pdfGaps(0)['books'], isEmpty);
    expect(app.fts.getStatus()['pdfGapPages'], 0);
    expect(app.fts.getStatus()['pdfGapBooks'], 0);
    expect(app.fts.catalog()['books'].single['gapPages'], isNull);
    review.batch('unconfirm', [page(4)], 'fixture');
    expect(app.fts.getStatus()['pdfGapPages'], 1);
    expect(app.fts.catalog()['books'].single['ranges'], [
      [4, 4, 'sparse']
    ]);
    expect(app.fts.getStatus()['lastIndexedAtMs'], stamp);
    expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    expect(app.fts.search(query: 'X', scope: 'passages'), hasLength(3));
  }, skip: !_poppler() ? 'Requires Poppler' : false);

  test('exact body search includes infixes, number fragments and punctuation',
      () async {
    book('words',
        await store('txt', utf8.encode('cartwheel ABC123 —— 江上K204river')));
    book('other', await store('txt', utf8.encode('unrelated')),
        title: 'cartwheel');
    await app.fts.reindexLibrary();
    for (final needle in [
      'wheel',
      '123',
      'art',
      'A',
      '——',
      '江上K2',
      '04river'
    ]) {
      final result =
          await search(needle, scope: 'passages', exact: true, key: 'words');
      // Case-insensitive A occurs once inside cartwheel and once in ABC123.
      expect(result['hits'], hasLength(needle == 'A' ? 2 : 1), reason: needle);
      for (final hit in result['hits']) {
        expect((hit['snippet']['match'] as String).toLowerCase(),
            needle.toLowerCase());
        expect(hit['bookKey'], 'words');
      }
    }
    expect((await search('wheel', scope: 'passages', exact: true))['hits'],
        hasLength(1));
  });

  test('exact passage search verifies the whole phrase before pagination',
      () async {
    book('scattered', await store('txt', utf8.encode('moon over the river')));
    book('direct', await store('txt', utf8.encode('Moon river in the valley')));
    book('reverse', await store('txt', utf8.encode('river moon')));
    await app.fts.reindexLibrary();
    expect(
        (await search('moon river', scope: 'passages'))['hits'], hasLength(3));
    final result =
        await search('moon river', scope: 'passages', exact: true, limit: 1);
    expect(result['hasMore'], isFalse);
    expect(result['hits'].single['bookKey'], 'direct');
    expect(result['hits'].single['snippet']['match'], 'Moon river');
    expect(
        (await search('moon river',
            scope: 'passages', exact: true, offset: 1))['hits'],
        isEmpty);
  });

  test(
      'book, note and chat update individually, inactive sources are never returned',
      () async {
    final blob = await store('txt', utf8.encode('江边来信，赠予我同名书中的初雪。'));
    book('a', blob);
    book('b', await store('txt', utf8.encode('同名书的第二版。')));
    app.db.db.execute('''
      INSERT INTO notes(note_key,book_key,cfi,type,content,chapter,style_hlc,reader_note,reader_note_hlc,reference_hlc,update_time_iso,delete_hlc,server_seq)
      VALUES ('n','a','epubcfi(/6/4)','highlight','江边来信','第一章','','远行','','','','',1)
    ''');
    app.db.db.execute('''
      INSERT INTO ai_sessions(session_id,book_key,title,payload_json,hlc,server_seq)
      VALUES ('s','a','聊天',?,'',1)
    ''', [
      jsonEncode({
        'updatedAt': 1,
        'messages': [
          {'type': 'ai', 'content': '<think>幕后记录</think>江边来信'},
          {'type': 'tool', 'content': '绝密工具'}
        ]
      })
    ]);
    await app.fts.reindexLibrary();
    final result = await search('江边来信');
    expect((result['hits'] as List).map((h) => h['entityType']),
        unorderedEquals(['book', 'book', 'passage', 'note', 'ai_session']));
    final before = app.db.db.select('SELECT total_changes() AS n').single['n'];
    for (final word in ['幕后记录', '绝密工具']) {
      expect(app.fts.search(query: word), isEmpty);
    }
    expect(app.db.db.select('SELECT total_changes() AS n').single['n'], before);
    app.db.db.execute("UPDATE notes SET reader_note='新想法' WHERE note_key='n'");
    expect((await search('远行'))['hits'], isEmpty);
    expect((await search('新想法'))['hits'].single['locator'], 'epubcfi(/6/4)');
    app.db.db.execute("UPDATE books SET title='改名' WHERE book_key='a'");
    expect((await search('初雪'))['hits'].single['title'], '改名');
    book('a', await store('txt', utf8.encode('新版内容')));
    expect(app.fts.search(query: '初雪'), isEmpty);
    final old = await search('新版内容', key: 'a');
    expect(old['hits'], isEmpty);
    expect(old['status']['staleBooks'], 1);
    expect(old['status']['totalBooks'], 1);
    expect(app.fts.bookStatuses(), {'a': 'stale', 'b': 'current'});
    await app.fts.indexBookIfNeeded('a');
    expect((await search('新版内容', key: 'a'))['hits'].single['format'], 'txt');
    app.db.db.execute("UPDATE books SET is_deleted=1 WHERE book_key='a'");
    expect(app.fts.search(query: '新版内容'), isEmpty);
    expect((await search('江边来信'))['hits'].single['bookKey'], 'b');
    expect((await search('新想法'))['hits'], isEmpty);
    expect(app.fts.getStatus()['indexedBooks'], 1);
  });

  test(
      'PDF revisions change both keyword and evidence results, deletion restores text',
      () async {
    final blob = await store('pdf', pdfFixture());
    book('p', blob);
    expect((await search('中文检索', key: 'p'))['hits'], isEmpty);
    expect(app.fts.bookStatuses(), {'p': 'missing'});
    await app.fts.indexBookIfNeeded('p');
    expect((await search('中文检索', key: 'p'))['hits'].single['locator'],
        'epubcfi(/6/4)');
    final corrections = jsonDecode(
            (await http.get(url('pdf/p/corrections'), headers: headers)).body)
        as Map;
    final edit = url(
        'reading-data/corrections/${Uri.encodeComponent("${corrections['id']}/2")}');
    final response = await http.put(edit,
        headers: headers,
        body: jsonEncode({
          'data': {
            'lines': [
              {
                'text': '更正字样',
                'box': [0, 0, 1, 1]
              }
            ]
          }
        }));
    expect(response.statusCode, 200, reason: response.body);
    expect(app.fts.search(query: '中文检索'), isEmpty);
    expect((await search('更正字样'))['hits'], isEmpty);
    expect(await app.fts.searchBook('p', '更正字样'), isEmpty);
    expect(app.fts.bookStatuses()['p'], 'stale');
    await app.fts.indexBookIfNeeded('p');
    expect((await search('更正字样'))['hits'].single['locator'], 'epubcfi(/6/4)');
    expect((await app.fts.searchBook('p', '更正字样')).single.preview,
        contains('更正字样'));
    final latest = jsonDecode(
            (await http.get(url('pdf/p/corrections'), headers: headers)).body)
        as Map;
    expect(
        (await http.delete(edit, headers: {
          ...headers,
          'x-anx-item-revision': latest['items'].single['revision']
        }))
            .statusCode,
        200);
    expect((await search('更正字样'))['hits'], isEmpty);
    expect((await search('中文检索', key: 'p'))['hits'], isEmpty);
    await app.fts.indexBookIfNeeded('p');
    expect((await search('中文检索', key: 'p'))['hits'], hasLength(1));
    final crop = await http.put(edit,
        headers: headers,
        body: jsonEncode({
          'data': {
            'partial': true,
            'lines': [
              {
                'text': '局部红印',
                'box': [0, 0, 0.1, 0.1]
              }
            ]
          }
        }));
    expect(crop.statusCode, 200, reason: crop.body);
    await app.fts.indexBookIfNeeded('p');
    final native = (await search('中文检索', key: 'p'))['hits'].single;
    expect(native['preview'], isNot(contains('局部红印')));
    expect((await search('局部红印', key: 'p'))['hits'], isEmpty);
    expect(await app.fts.searchBook('p', '局部红印'), isEmpty);
    final visible = jsonDecode(
        (await http.get(url('pdf/p/corrections'), headers: headers)).body);
    expect(visible['items'].single['data']['lines'].single['text'], '局部红印');
    expect((await search('第三节 局部红印', scope: 'passages', exact: true))['hits'],
        isEmpty);

    // Updating the old crop format invalidates only affected PDF editions.
    book('stable', await store('txt', utf8.encode('普通旧书')));
    await app.fts.indexBookIfNeeded('stable');
    app.db.setMeta('fts_sources_version', '5');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    try {
      expect(upgraded.search(query: '局部红印'), isEmpty);
      expect(upgraded.search(query: '普通旧书').single.bookKey, 'stable');
      await upgraded.indexBookIfNeeded('p');
      expect(upgraded.search(query: '局部红印'), isEmpty);
      expect(upgraded.search(query: '中文检索').single.locator, 'epubcfi(/6/4)');
    } finally {
      await upgraded.close();
    }
  }, skip: !_poppler() ? 'Requires Poppler' : false);

  test(
      'PDF coverage follows sparse pages, saved edits, rebuilds and exact editions',
      () async {
    final noText = await store(
        'pdf', pdfFixture(pages: 274, pageContent: (_) => '0 0 100 100 re f'));
    final little = await store(
        'pdf',
        pdfFixture(
            pages: 291,
            pageContent: (page) => page <= 75
                ? 'BT /A 12 Tf 25 500 Td (X) Tj ET'
                : 'BT /A 12 Tf 25 500 Td (...) Tj ET'));
    book('blank', noText, title: '水岸');
    book('light', little, title: '水岸');
    await app.fts.reindexLibrary();
    Future<List> gaps([int offset = 0]) async {
      final result = await http.get(url('search/pdf-gaps?offset=$offset'),
          headers: headers);
      expect(result.statusCode, 200);
      return jsonDecode(result.body)['books'] as List;
    }

    expect((await http.get(url('search/pdf-gaps'))).statusCode, 401);
    final status = app.fts.getStatus();
    expect(status['pdfGapBooks'], 2);
    expect(status['pdfGapPages'], 565);
    expect(status['indexedBooks'], 1);
    expect(status['failedBooks'], 1);
    final rows = await gaps();
    expect(rows[0]['fileSha256'], noText.sha256);
    expect(rows[0]['ranges'], [
      [1, 274, 'empty']
    ]);
    expect(rows[1]['fileSha256'], little.sha256);
    expect(rows[1]['ranges'], [
      [1, 75, 'sparse'],
      [76, 291, 'empty']
    ]);
    expect(await gaps(2), isEmpty);
    // The same number of letters concentrated on a single page must leave
    // the other 290 pages flagged, independently of the book-wide total.
    final concentrated = await store(
        'pdf',
        pdfFixture(
          pages: 291,
          pageContent: (page) => page == 55
              ? "BT /A 6 Tf 25 500 Td (${'A' * 75}) Tj ET"
              : '0 0 100 100 re f',
        ));
    book('light', concentrated, title: '水岸');
    await app.fts.reindexLibrary();
    expect((await gaps())[1]['ranges'], [
      [1, 54, 'empty'],
      [56, 291, 'empty']
    ]);
    expect((await gaps())[1]['gapPages'], 290);
    expect(app.fts.getStatus()['pdfGapPages'], 564);
    final stamp = app.fts.getStatus()['lastIndexedAtMs'];
    expect((await search('不存在', key: 'blank'))['hits'], isEmpty);
    expect(app.fts.getStatus()['lastIndexedAtMs'], stamp);
    expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    final thumb = url('pdf/blank/thumbnail/274?sha=${noText.sha256}');
    expect((await http.get(thumb, headers: headers)).statusCode, 200);
    final corrections = jsonDecode(
        (await http.get(url('pdf/blank/corrections'), headers: headers))
            .body) as Map;
    Uri edit(int page) => url(
        'reading-data/corrections/${Uri.encodeComponent("${corrections['id']}/$page")}');
    Future<void> put(int page, String text, {bool partial = false}) async {
      final result = await http.put(edit(page),
          headers: headers,
          body: jsonEncode({
            'data': {
              if (partial) 'partial': true,
              'lines': [
                {
                  'text': text,
                  'box': [0, 0, 1, 1]
                }
              ]
            }
          }));
      expect(result.statusCode, 200, reason: result.body);
    }

    await put(274, '整页校正后的江上云影清晰可见');
    expect((await gaps()).single['bookKey'], 'light');
    await app.fts.indexBookIfNeeded('blank');
    final hit = (await search('江上云影'))['hits'].single;
    expect(hit['locator'], 'epubcfi(/6/548)');
    expect(hit['fileSha256'], noText.sha256);
    expect(
        (await search('江上云影', scope: 'passages', exact: true))['hits']
            .single['locator'],
        'epubcfi(/6/548)');
    expect((await gaps())[0]['ranges'], [
      [1, 273, 'empty']
    ]);
    await put(2, '局部校正仍可在原记录中查看', partial: true);
    await app.fts.indexBookIfNeeded('blank');
    expect((await search('局部校正'))['hits'], isEmpty);
    expect((await gaps())[0]['ranges'], [
      [1, 1, 'empty'],
      [2, 2, 'partial'],
      [3, 273, 'empty']
    ]);
    final saved = jsonDecode(
        (await http.get(url('pdf/blank/corrections'), headers: headers))
            .body)['items'] as List;
    final revision =
        saved.singleWhere((e) => e['id'].endsWith('/274'))['revision'];
    expect(
        (await http.delete(edit(274),
                headers: {...headers, 'x-anx-item-revision': revision}))
            .statusCode,
        200);
    expect((await search('江上云影'))['hits'], isEmpty);
    await app.fts.indexBookIfNeeded('blank');
    expect((await gaps())[0]['ranges'].last, [3, 274, 'empty']);
    final now = await gaps();
    await app.fts.reindexLibrary(force: true);
    expect(await gaps(), now);
    app.db.setMeta('fts_sources_version', '2');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.getStatus()['pdfGapPages'], 0);
    expect((await upgraded.reindexLibrary())['booksProcessed'], 2);
    expect(await gaps(), now);
    book(
        'blank',
        await store(
            'pdf',
            pdfFixture(
                pages: 2,
                pageContent: (_) =>
                    'BT /A 12 Tf 25 500 Td (Clarity of this chapter) Tj ET')));
    expect((await http.get(thumb, headers: headers)).statusCode, 409);
    expect((await gaps()).single['bookKey'], 'light');
    await app.fts.reindexLibrary();
    expect((await gaps()).single['bookKey'], 'light');
    app.db.db.execute("UPDATE books SET is_deleted=1 WHERE book_key='light'");
    expect(app.fts.getStatus()['pdfGapBooks'], 0);
    await app.fts.syncMetadataIndex();
    expect(app.db.db.select('SELECT * FROM fts_pdf_coverage'), isEmpty);
  }, skip: !_poppler() ? 'Requires Poppler' : false);

  test('legacy rows are rebuilt once; a hot copy retains current source ranges',
      () async {
    book('a', await store('txt', utf8.encode('最初的渡口')));
    await app.fts.reindexLibrary();
    app.db.db
        .execute("DELETE FROM server_meta WHERE key='fts_sources_version'");
    app.db.db.execute("DELETE FROM fts_sources");
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.search(query: '渡口'), isEmpty);
    await upgraded.reindexLibrary();
    expect(upgraded.search(query: '渡口').single.bookKey, 'a');
    app.db.db.execute("DELETE FROM fts_passages WHERE entity_type='book'");
    expect(upgraded.search(query: '江边来信', scope: 'books'), isEmpty);
    await upgraded.reindexLibrary(force: true);
    expect(upgraded.search(query: '江边来信', scope: 'books').single.bookKey, 'a');
    final backup = await app.db.createHotBackup('${dir.path}/replica/db');
    await backup.rename('${dir.path}/replica/db/anx_cloud.db');
    final restored = AnxCloudApp(dataDir: '${dir.path}/replica');
    addTearDown(restored.close);
    expect(restored.fts.search(query: '渡口').single.bookKey, 'a');
    expect(restored.db.generation, isNot(app.db.generation));
  });

  test('long book with concurrent requests and replacement during extraction',
      () async {
    final cycles =
        int.parse(Platform.environment['ANX_SEARCH_CYCLES'] ?? '2500');
    final blob = await store('txt', utf8.encode('江边小路，灯火环绕山村。\n' * cycles));
    book('long', blob);
    final replacement = await store('txt', utf8.encode('新版本的灯火'));
    final stale = app.fts.indexBookIfNeeded('long');
    book('long', replacement);
    expect(await stale, 0);
    expect(app.fts.search(query: '小路'), isEmpty);
    book('long', blob);
    final t = Stopwatch()..start();
    expect((await search('小路'))['hits'], isEmpty);
    final build = app.fts.indexBookIfNeeded('long');
    final first = t.elapsedMilliseconds;
    final probes = <int>[], cyclesMs = <int>[];
    do {
      final time = Stopwatch()..start();
      expect((await http.get(url('health'))).statusCode, 200);
      probes.add(time.elapsedMilliseconds);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      cyclesMs.add(time.elapsedMilliseconds);
    } while (app.fts.getStatus()['indexing'] == true);
    await build;
    expect((await search('小路'))['hits'], isNotEmpty);
    expect(app.fts.getStatus()['limitedBooks'], 0);
    probes.sort();
    print(jsonEncode({
      'bytes': blob.sizeBytes,
      'firstMs': first,
      'totalMs': t.elapsedMilliseconds,
      'healthProbes': probes.length,
      'healthMaxMs': probes.last,
      'maxProbeIntervalMs': (cyclesMs..sort()).last,
      'segments': app.fts.getStatus()['totalPassages']
    }));
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
      'a change between batches aborts publication and the new book replaces all old rows',
      () async {
    final old = await store('txt', utf8.encode('江边小路' * 30000));
    final next = await store('txt', utf8.encode('新版渡口'));
    book('changing', old);
    // Swap exactly when the first private range is inserted, regardless of
    // machine speed. The next batch must detect the edition change.
    app.db.db.execute('''
      CREATE TEMP TRIGGER swap_edition AFTER INSERT ON fts_sources
      WHEN NEW.kind='passage' AND NEW.id='changing'
      BEGIN
        UPDATE books SET file_sha256='${next.sha256}',file_md5='${next.md5}' WHERE book_key='changing';
      END
    ''');
    expect(await app.fts.indexBookIfNeeded('changing'), 0);
    expect(app.fts.search(query: '江边小路'), isEmpty);
    app.db.db.execute('DROP TRIGGER swap_edition');
    expect(await app.fts.indexBookIfNeeded('changing'), 1);
    expect(app.fts.search(query: '新版渡口').single.bookKey, 'changing');
    expect(
        app.db.db.select(
            "SELECT rowid FROM fts_passages WHERE book_key='changing' AND entity_type='passage'"),
        hasLength(1));
  });

  test(
      'large EPUB keeps the last chapter, its exact CFI and responsive requests',
      () async {
    const chapters = largeEpubChapters;
    final imageMiB =
        int.parse(Platform.environment['ANX_SEARCH_EPUB_MIB'] ?? '129');
    final source = File('${dir.path}/large.epub');
    writeLargeEpub(source, imageMiB: imageMiB);
    expect(largeEpubTextChars, greaterThan(2500000));
    final blob = await app.blobStore.putStream(source.openRead(),
        kind: 'book', originalFileName: 'large.epub');
    app.db.registerBlob(blob);
    book('large', blob);
    await source.delete();
    expect(blob.sizeBytes, greaterThan(128 << 20));
    final watch = Stopwatch()..start();
    final initial = ProcessInfo.currentRss;
    var peak = initial;
    final first = await search('末章潮声', scope: 'passages');
    final firstMs = watch.elapsedMilliseconds;
    expect(first['status']['indexing'], isFalse);
    expect(first['status']['unindexedBooks'], 1);
    expect(first['hits'], isEmpty);
    final build = app.fts.indexBookIfNeeded('large');
    final times = <int>[];
    var seenBatch = false;
    while (app.fts.getStatus()['indexing'] == true) {
      final elapsed = Stopwatch()..start();
      expect((await http.get(url('health'))).statusCode, 200);
      times.add(elapsed.elapsedMilliseconds);
      if (!seenBatch &&
          app.db.db
              .select(
                  "SELECT 1 FROM fts_sources WHERE id='large' AND kind='passage'")
              .isNotEmpty &&
          app.fts.getStatus()['indexedBooks'] == 0) {
        seenBatch = true;
        expect(app.fts.search(query: '江畔星光', scope: 'passages'), isEmpty);
      }
      final rss = ProcessInfo.currentRss;
      if (rss > peak) peak = rss;
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    final elapsed = watch.elapsedMilliseconds;
    await build;
    expect(seenBatch, isTrue);
    expect(app.fts.getStatus(), containsPair('limitedBooks', 0));
    expect(app.fts.getStatus(), containsPair('totalPassages', chapters));
    final hit = (await search('末章潮声', scope: 'passages'))['hits'].single;
    expect(hit['sectionIndex'], chapters - 1);
    expect(hit['sectionTotal'], chapters);
    expect(hit['chapter'], '第3203章');
    expect(hit['locator'], 'OPS/ch 3203.xhtml');
    expect(hit['snippet']['match'], '末章潮声');
    final searchMs = watch.elapsedMilliseconds - elapsed;
    final preview = await http.post(url('search/epub'),
        headers: headers,
        body: jsonEncode({
          'bookKey': 'large',
          'fileSha256': blob.sha256,
          'entityKey': hit['entityKey'],
          'query': '末章潮声',
        }));
    expect(preview.statusCode, 200, reason: preview.body);
    final cfi = jsonDecode(preview.body)['cfi'];
    expect(cfi, 'epubcfi(/6/6406!/4/6,/1:4,/1:8)');
    final previewMs = watch.elapsedMilliseconds - elapsed - searchMs;
    final exact = Stopwatch()..start();
    expect(
        (await search('末章潮声', scope: 'passages', exact: true))['hits']
            .single['locator'],
        hit['locator']);
    final indexedMs = exact.elapsedMilliseconds;
    expect(
        (await search('absent-infix', scope: 'passages', exact: true))['hits'],
        isEmpty);
    final scanMs = exact.elapsedMilliseconds - indexedMs;
    times.sort();
    print(jsonEncode({
      'bytes': blob.sizeBytes,
      'chapters': chapters,
      'textChars': largeEpubTextChars,
      'firstMs': firstMs,
      'totalMs': elapsed,
      'hotMs': searchMs,
      'previewMs': previewMs,
      'exactCjkMs': indexedMs,
      'exactAbsentInfixMs': scanMs,
      'cfi': cfi,
      'healthProbes': times.length,
      'healthP95Ms': times[(times.length * .95).floor()],
      'healthMaxMs': times.last,
      'startRss': initial,
      'peakRss': peak
    }));
  }, timeout: const Timeout(Duration(minutes: 4)));

  test('old limited EPUB awaits explicit rebuild and keeps existing matches',
      () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml', _container))
      ..addFile(ArchiveFile.string(
          'OPS/main.opf',
          '<package><manifest><item id="a" href="a.xhtml"/></manifest>'
              '<spine><itemref idref="a"/></spine></package>'))
      ..addFile(ArchiveFile.string('OPS/a.xhtml', '<body>仍可查阅</body>'));
    book('old',
        await store('epub', Uint8List.fromList(ZipEncoder().encode(archive))));
    book('other', await store('txt', utf8.encode('另一本书')));
    await app.fts.reindexLibrary();
    app.db.db.execute(
        "UPDATE fts_sources SET limited=1 WHERE kind='passage' AND id='old'");
    app.db.db
        .execute("INSERT INTO fts_extraction_errors VALUES('old','epubLimit')");
    app.db.setMeta('fts_epub_sections', '');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.pendingBooks().map((row) => row['bookKey']), ['old']);
    expect(upgraded.search(query: '仍可查阅'), hasLength(1));
    expect((await upgraded.reindexLibrary())['booksProcessed'], 1);
    expect(upgraded.pendingBooks(), isEmpty);
    expect((await upgraded.reindexLibrary())['booksProcessed'], 0);
  });

  test(
      'large EPUB sections stay searchable and v1 partial and failed indexes retry once',
      () async {
    final archive = Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml', _container))
      ..addFile(ArchiveFile.string('OPS/main.opf', '''
        <package><metadata/><manifest>
        <item id="huge" href="large.xhtml" media-type="application/xhtml+xml"/>
        <item id="image" href="image.png" media-type="image/png"/>
        <item id="text" href="small.xhtml" media-type="application/xhtml+xml"/>
        </manifest><spine><itemref idref="huge"/><itemref idref="image"/><itemref idref="text"/><itemref idref="missing"/></spine></package>'''))
      ..addFile(ArchiveFile.string(
          'OPS/large.xhtml', '<body>巨型条目${' ' * (9 << 20)}末端金丝</body>'))
      ..addFile(ArchiveFile.string('OPS/image.png', '<body>图片冒充文字</body>'))
      ..addFile(ArchiveFile.string('OPS/small.xhtml',
          '<body><script>隐藏脚本</script><style>隐藏样式</style>&#9999999;风吹柳絮<noscript>隐藏内容</noscript></body>'));
    book('mixed',
        await store('epub', Uint8List.fromList(ZipEncoder().encode(archive))));
    book('failed', await store('epub', utf8.encode('broken')));
    book('other', await store('txt', utf8.encode('另一本书')));
    await app.fts.reindexLibrary();
    expect(app.fts.search(query: '巨型条目'), hasLength(1));
    final result =
        await app.fts.passagePage('末端金丝', book: 'mixed', exact: true);
    expect(result.total, 1);
    expect(result.complete, isFalse);
    expect(result.coverage.single['reason'], contains('第 4 节'));
    expect(app.fts.search(query: '图片冒充文字'), isEmpty);
    expect(app.fts.search(query: '隐藏'), isEmpty);
    expect(app.fts.search(query: '风吹柳絮').single.sectionIndex, 2);
    expect(app.fts.getStatus()['limitedBooks'], 1);
    app.db.setMeta('fts_sources_version', '1');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.search(query: '风吹柳絮'), isEmpty);
    expect(upgraded.search(query: '另一本书'), hasLength(1));
    expect((await upgraded.reindexLibrary())['booksProcessed'], 2);
    expect(upgraded.search(query: '风吹柳絮'), hasLength(1));
    expect((await upgraded.reindexLibrary())['booksProcessed'], 0);
  });

  test(
      'FB2 and nested mixed-case ZIP preserve sections and preview only the linear body',
      () async {
    const source = '''<?xml version="1.0" encoding="UTF-8"?>
      <FictionBook xmlns="http://www.gribuser.ru/xml/fictionbook/2.0">
      <description><title-info><book-title>无关元数据</book-title>
        <annotation><p>隐藏简介</p></annotation></title-info></description>
      <stylesheet type="text/css">样式内容</stylesheet>
      <body><section><title><p>初夏</p></title>
        <p>渡口<emphasis>停着</emphasis>一艘小船 &amp; a <strong>small boat</strong>.</p>
        <image alt="图片注释"/><annotation><p>编辑附记</p></annotation>
        <script>脚本代码</script>
        <section><title><p>入夜</p></title>
          <poem><stanza><v><![CDATA[远处星光]]></v></stanza></poem>
        </section></section>
        <section><p>晚潮回落</p></section></body>
      <body name="notes"><section><p>脚注附录</p></section></body>
      <binary>隐藏图片</binary></FictionBook>''';
    final zip = ZipEncoder().encode(Archive()
      ..addFile(ArchiveFile.string('README', '非正文档案'))
      ..addFile(ArchiveFile.string('nested/BODY.Fb2', source))
      ..addFile(ArchiveFile.string(
          'unrelated.fb2', source.replaceAll('入夜', '错误章节'))));
    final imported = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'Harbor.Fb2.ZIP'}, body: zip);
    expect(imported.statusCode, 201);
    final key = jsonDecode(imported.body)['bookKey'] as String;
    book('raw', await store('fb2', utf8.encode(source)));
    await app.fts.reindexLibrary();
    expect((await search('Harbor', scope: 'books'))['hits'].single['bookKey'],
        key);
    final results =
        (await search('渡口停着一艘小船', scope: 'passages'))['hits'] as List;
    expect(results.map((h) => h['bookKey']), unorderedEquals(['raw', key]));
    for (final hit in results) {
      expect(hit['locator'], isEmpty);
      expect(hit['chapter'], '初夏');
      expect(hit['preview'], contains('小船 & a small boat.'));
      expect(hit['format'], 'fb2');
    }
    final chapter = (await app.fts.searchBook(key, '远处星光')).single;
    expect(chapter.chapter, '入夜');
    expect(chapter.sectionIndex, 1);
    expect(chapter.sectionTotal, 3);
    expect(chapter.locator, isEmpty);
    expect(chapter.snippetMatch, '远处星光');
    final library =
        app.fts.search(query: '晚潮回落', scope: 'passages', relaxed: true);
    expect(library, hasLength(2));
    expect(library.first.chapter, '第 3 节');
    for (final term in [
      '无关元数据',
      '脚注附录',
      '隐藏',
      '样式内容',
      '图片注释',
      '脚本代码',
      '编辑附记',
      '非正文档案',
      '错误章节'
    ]) {
      expect(app.fts.search(query: term, scope: 'passages'), isEmpty,
          reason: term);
    }
    expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
  });

  test(
      'FB2 library and current-book chat retrieve preview-only citations over loopback',
      () async {
    final mock = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mock.close(force: true));
    final requests = <String>[];
    mock.listen((request) async {
      requests.add(await utf8.decoder.bind(request).join());
      final body = jsonDecode(requests.last);
      final ask = body['messages'].last['role'] == 'user' &&
          (body['tools'] as List? ?? [])
              .any((tool) => tool['function']['name'] == 'search_book');
      if (ask) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'tool_calls': [
                  {
                    'id': 'fb2',
                    'type': 'function',
                    'function': {
                      'name': 'search_book',
                      'arguments': jsonEncode({'query': '北坡溪水'})
                    }
                  }
                ]
              }
            }
          ]
        }));
        await request.response.close();
        return;
      }
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write(
          'data: {"choices":[{"delta":{"content":"Local test [1]"}}]}\n\ndata: [DONE]\n\n');
      await request.response.close();
    });
    final jsonHeaders = {...headers, 'content-type': 'application/json'};
    final config = await http.put(url('services/config'),
        headers: jsonHeaders,
        body: jsonEncode({
          'ai': {
            'activeProviderId': 'local',
            'providers': [
              {
                'id': 'local',
                'name': 'Local test',
                'protocol': 'openai',
                'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
                'model': 'local',
                'apiKey': 'fixture',
              }
            ]
          }
        }));
    expect(config.statusCode, 200, reason: config.body);
    final data = utf8.encode(
        '<FictionBook><description>北坡溪水不应带出</description><body><section><title><p>雾中</p></title><p>北坡溪水绕过白石。</p></section></body></FictionBook>');
    final result = await http.post(url('books/import'),
        headers: {...headers, 'x-filename': 'Stone.fb2'}, body: data);
    expect(result.statusCode, 201);
    final key = jsonDecode(result.body)['bookKey'];
    Future<String> ask(String scope, String phase, {bool allow = true}) async {
      final id = 'fb2-$scope-$phase';
      final question = {
        if (scope == 'whole_book') 'bookKey': key,
        'messages': [
          {'role': 'user', 'content': '北坡溪水', 'id': 'ask'}
        ]
      };
      final saved = await http.put(url('ai/sessions/$id'),
          headers: jsonHeaders, body: jsonEncode(question));
      expect(saved.statusCode, 200, reason: saved.body);
      final before = requests.length;
      final response = await http.post(url('ai/chat/stream'),
          headers: jsonHeaders,
          body: jsonEncode({
            ...question,
            'sessionId': id,
            'revision': jsonDecode(saved.body)['seq'],
            'scope': scope,
            'searchBook': allow,
          }));
      final body = utf8.decode(response.bodyBytes);
      expect(response.statusCode, 200, reason: body);
      expect(body, contains('event: citations'), reason: body);
      expect(body, contains('event: done'), reason: body);
      expect(requests, hasLength(before + (allow ? 2 : 1)),
          reason: '$scope $phase $body');
      expect(requests[before], isNot(contains('北坡溪水绕过白石')));
      expect(requests[before], isNot(contains('新版北坡溪水绕过木桥')));
      expect(requests[before].contains('search_book'), allow);
      if (allow) {
        expect(jsonDecode(requests.last)['messages'].last['role'], 'tool');
      }
      return body;
    }

    const scopes = ['library', 'whole_book'];
    for (final scope in scopes) {
      final body = await ask(scope, 'missing');
      expect(body, isNot(contains('北坡溪水绕过白石')));
      expect(requests.last, contains('missing'));
      expect(app.fts.bookStatuses()[key], 'missing');
    }
    await app.fts.indexBookIfNeeded(key);
    for (final scope in scopes) {
      final closed = await ask(scope, 'disabled', allow: false);
      expect(closed, isNot(contains('北坡溪水绕过白石')));
      expect(requests.last, isNot(contains('北坡溪水绕过白石')));
      final body = await ask(scope, 'current');
      expect(body, contains('"bookKey":"$key"'));
      expect(body, contains('"chapter":"雾中"'));
      expect(body, contains('"locator":""'));
      expect(body, contains('北坡溪水绕过白石'));
      expect(body, contains('event: done'));
      expect(requests.last, contains('北坡溪水绕过白石'));
      expect(requests.last, isNot(contains('不应带出')));
    }
    book(key, await store('txt', utf8.encode('新版北坡溪水绕过木桥')));
    for (final scope in scopes) {
      final body = await ask(scope, 'stale');
      expect(body, isNot(contains('北坡溪水绕过白石')));
      expect(requests.last, isNot(contains('北坡溪水绕过白石')));
      expect(requests.last, isNot(contains('新版北坡溪水绕过木桥')));
      expect(requests.last, contains('stale'));
      expect(app.fts.bookStatuses()[key], 'stale');
    }
    expect(requests, hasLength(14));
  });

  test('FB2 streaming retries former limits once without rescanning healthy books',
      () async {
    book('blocked', await store('fb2', utf8.encode(
        '<FictionBook><body><section><p>原来受限</p></section></body></FictionBook>')));
    book('current', await store('txt', utf8.encode('无需重建')));
    await app.fts.reindexLibrary();
    final db = app.db.db;
    db.execute("DELETE FROM fts_passages WHERE entity_type='passage' AND book_key='blocked'");
    db.execute("UPDATE fts_book_status SET passage_count=0 WHERE book_key='blocked'");
    db.execute("UPDATE fts_sources SET limited=1 WHERE id='blocked' AND kind='passage'");
    db.execute("INSERT INTO fts_extraction_errors VALUES('blocked','fb2Limit')");
    app.db.setMeta('fts_fb2_stream', '');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.pendingBooks().map((row) => row['bookKey']), ['blocked']);
    expect(upgraded.search(query: '原来受限'), isEmpty);
    expect((await upgraded.reindexLibrary())['booksProcessed'], 1);
    expect(upgraded.search(query: '原来受限').single.bookKey, 'blocked');
    expect((await upgraded.reindexLibrary())['booksProcessed'], 0);
  });

  test('FB2 v3 empty indexes are retried once without invalidating other books',
      () async {
    final raw = windows1251.encode(
        '<?xml version="1.0" encoding="windows-1251"?><FictionBook><body><section><p>Голубая бухта</p></section></body></FictionBook>');
    book(
        'legacy',
        await store(
            'fb2.zip',
            Uint8List.fromList(ZipEncoder().encode(
                Archive()..addFile(ArchiveFile('old.xml', raw.length, raw))))));
    book('other', await store('txt', utf8.encode('其他已建索引')));
    await app.fts.reindexLibrary();
    final db = app.db.db;
    db.execute(
        "DELETE FROM fts_passages WHERE entity_type='passage' AND book_key='legacy'");
    db.execute(
        "UPDATE fts_book_status SET passage_count=0 WHERE book_key='legacy'");
    app.db.setMeta('fts_sources_version', '3');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    addTearDown(upgraded.close);
    expect(upgraded.search(query: '其他已建索引'), hasLength(1));
    expect(upgraded.search(query: 'Голубая'), isEmpty);
    expect(upgraded.search(query: 'Голубая', scope: 'passages'), isEmpty);
    await upgraded.reindexLibrary();
    expect(upgraded.search(query: 'Голубая', relaxed: true).single.snippetMatch,
        'Голубая');
    expect(FtsSearchService.buildFtsMatchQuery('Entry湖水бухта'),
        '"entry"* "湖 水" "бухта"*');
    expect(upgraded.search(query: 'Голубая бухта').single.preview,
        'Голубая бухта');
    expect((await upgraded.reindexLibrary())['booksProcessed'], 0);
    expect(app.db.getMeta('fts_sources_version'), '7');
  });

  test(
      'broken FB2 is never indexed and large illustrations do not hide text',
      () async {
    for (final (id, source) in [
      ('invalid', '<html><body>不应命中</body></html>'),
      (
        'metadata',
        '<FictionBook><description><body>不应命中</body></description></FictionBook>'
      ),
      ('broken', '<FictionBook><body><p>不应命中</p></body>'),
      (
        'notes',
        '<FictionBook><body><section><image/></section></body><body><p>不应命中</p></body></FictionBook>'
      ),
      (
        'emptyBody',
        '<FictionBook><body/><body name="notes"><p>不应命中</p></body></FictionBook>'
      ),
      (
        'footnotes',
        '<FictionBook><body name="notes"><p>不应命中</p></body></FictionBook>'
      ),
      ('invalidZip', 'PK\x03\x04不应命中'),
      (
        'deep',
        '<FictionBook><body>${'<section>' * 140}<p>深处正文</p>${'</section>' * 140}</body></FictionBook>'
      ),
    ]) {
      book(id, await store('fb2', utf8.encode(source)));
    }
    final huge =
        '<FictionBook><body><section><p>大图正文</p></section></body><binary>${'a' * (16 << 20)}</binary></FictionBook>';
    book('large', await store('fb2', utf8.encode(huge)));
    book(
        'largezip',
        await store(
            'fb2.zip',
            Uint8List.fromList(ZipEncoder().encode(
                Archive()..addFile(ArchiveFile.string('book.fb2', huge))))));
    await app.fts.reindexLibrary();
    expect(app.fts.search(query: '不应命中'), isEmpty);
    expect(app.fts.search(query: '深处正文').single.bookKey, 'deep');
    expect(app.fts.search(query: '大图正文').map((hit) => hit.bookKey),
        unorderedEquals(['large', 'largezip']));
    expect(app.fts.getStatus()['limitedBooks'], 0);
    expect(app.fts.getStatus()['failedBooks'], 7);
    expect((await app.fts.reindexLibrary())['booksProcessed'], 0);
    book(
        'invalid',
        await store(
            'fb2',
            utf8.encode(
                '<FictionBook><body><p>可见的替换书</p></body></FictionBook>')));
    expect((await app.fts.reindexLibrary())['booksProcessed'], 1);
    expect(app.fts.search(query: '可见的替换书').single.bookKey, 'invalid');
  });

  test(
      'FB2, EPUB, MOBI and PDF can index concurrently while search keeps responding',
      () async {
    final epub = Archive()
      ..addFile(ArchiveFile.string('META-INF/container.xml', _container))
      ..addFile(ArchiveFile.string('OPS/main.opf',
          '<package><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/></spine></package>'))
      ..addFile(ArchiveFile.string('OPS/a.xhtml', '<body>森林微风</body>'));
    book('epub',
        await store('epub', Uint8List.fromList(ZipEncoder().encode(epub))));
    book('pdf', await store('pdf', pdfFixture()));
    book('mobi', await store('mobi', mobiFixture()));
    book(
        'fb2',
        await store(
            'fb2',
            utf8.encode(
                '<FictionBook><body><section><p>开头潮水 ${'a ' * 1250000}超限尾声</p></section></body></FictionBook>')));
    final work = Future.wait(['fb2', 'epub', 'pdf', 'mobi', 'fb2']
        .map((key) => app.fts.indexBookIfNeeded(key)));
    final clock = Stopwatch()..start();
    expect((await http.get(url('health'))).statusCode, 200);
    final first = clock.elapsedMilliseconds;
    final counts = await work;
    expect(counts[0], greaterThan(1000));
    expect(counts[0], counts.last);
    for (final (term, key) in [
      ('开头潮水', 'fb2'),
      ('森林微风', 'epub'),
      ('海上明月', 'pdf'),
      ('山巅晨雾', 'mobi')
    ]) {
      final hits = app.fts.search(query: term, scope: 'passages');
      expect(hits.first.bookKey, key);
    }
    expect(app.fts.search(query: '超限尾声').single.bookKey, 'fb2');
    expect(app.fts.getStatus()['limitedBooks'], 0);
    expect(app.fts.getStatus()['indexedBooks'], 4);
    print(jsonEncode({
      'fb2Passages': counts.first,
      'healthMs': first,
      'totalMs': clock.elapsedMilliseconds
    }));
  },
      skip: !hasMobiTool() || !_poppler()
          ? 'Requires libmobi-tools and Poppler'
          : false);

  test('unprotected MOBI and AZW3 return only original-format previews',
      () async {
    book('kindle', await store('mobi', mobiFixture()));
    book('kf8', await store('azw3', mobiFixture(kf8: true)));
    await app.fts.reindexLibrary();
    for (final (key, format) in [('kindle', 'mobi'), ('kf8', 'azw3')]) {
      final hit =
          (await search('山巅晨雾', scope: 'passages', key: key))['hits'].single;
      expect(hit['bookKey'], key);
      expect(hit['chapter'], '第一章');
      expect(hit['locator'], isEmpty);
      expect(hit['format'], format);
      expect(hit['preview'], contains('山巅晨雾雁群归来'));
    }
  }, skip: !hasMobiTool() ? 'Requires prlimit and libmobi-tools' : false);

  test('protected flag or invalid MOBI header never indexes text', () async {
    book('protected', await store('mobi', mobiFixture(protected: true)));
    book('invalid', await store('azw3', utf8.encode('山巅晨雾')));
    await app.fts.reindexLibrary();
    expect(app.fts.search(query: '山巅晨雾'), isEmpty);
    expect(app.fts.getStatus()['failedBooks'], 2);
  });

  test('wrong format, empty, absent and unsupported files are not successful',
      () async {
    book('broken', await store('epub', utf8.encode('broken')));
    book('empty', await store('txt', utf8.encode(' ')));
    book('comic', await store('cbz', utf8.encode('abc')));
    book('missing', await store('txt', utf8.encode('lost')));
    app.db.db
        .execute("UPDATE books SET file_sha256=NULL WHERE book_key='missing'");
    final both = await Future.wait([
      app.fts.reindexLibrary(force: true),
      app.fts.reindexLibrary(force: true)
    ]);
    expect(both.first, both.last);
    final r = both.first;
    expect(r['totalBooks'], 3);
    expect(r['indexedBooks'], 0);
    expect(r['failedBooks'], 3);
    expect((await search('江边来信'))['hits'], hasLength(4));
    expect((await search('正文'))['status']['indexing'], false);
  });

  test(
      'two pages of frequent CJK hits preserve exact ranking and leave HTTP responsive',
      () async {
    final count =
        int.parse(Platform.environment['ANX_SEARCH_HOT_ROWS'] ?? '1000');
    // Populate many true FTS5 postings without converting many books. Use
    // normal tokenization, two frequencies and long original passage bodies.
    final text = '月光映着江海潮汐。' * 40;
    final other = '月色映着江海潮汐。' * 40;
    book('hot', await store('txt', utf8.encode('原文')));
    await app.fts.reindexLibrary();
    final db = app.db.db;
    final start = db
        .select('SELECT MAX(rowid) AS id FROM fts_passages')
        .single['id'] as int;
    db.execute('''
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<?)
      INSERT INTO fts_passages
      SELECT 'passage','hot#'||i,'hot','江海','段落','txt:section:'||i,CASE WHEN i%2=0 THEN ? ELSE ? END,i,?,'',CASE WHEN i%2=0 THEN ? ELSE ? END FROM n
    ''', [
      count,
      text,
      other,
      count + 1,
      FtsSearchService.tokenizeForFts(text),
      FtsSearchService.tokenizeForFts(other)
    ]);
    db.execute(
        "UPDATE fts_sources SET last_row=? WHERE kind='passage' AND id='hot'",
        [start + count]);
    db.execute(
        "UPDATE fts_book_status SET passage_count=? WHERE book_key='hot'",
        [count + 1]);
    for (final term in ['月', '月光']) {
      final times = <int>[], probes = <int>[];
      final ids = <String>[];
      for (final offset in [0, 20]) {
        final watch = Stopwatch()..start();
        final pending =
            search(term, offset: offset, limit: 20).whenComplete(watch.stop);
        while (watch.isRunning) {
          final t = Stopwatch()..start();
          expect((await http.get(url('health'))).statusCode, 200);
          probes.add(t.elapsedMilliseconds);
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
        final page = await pending;
        expect(page['hasMore'], isTrue);
        times.add(watch.elapsedMilliseconds);
        ids.addAll((page['hits'] as List).map((e) => e['entityKey'] as String));
      }
      final expected = db.select('''
        SELECT entity_key FROM fts_passages WHERE fts_passages MATCH ?
        ORDER BY bm25(fts_passages,0,0,0,0,0,0,0,0,0,2.0,1.0),rowid LIMIT 40
      ''', [
        FtsSearchService.buildFtsMatchQuery(term)
      ]).map((row) => row['entity_key']);
      expect(ids, expected);
      probes.sort();
      print(jsonEncode({
        'rows': count,
        'query': term,
        'pageMs': times,
        'healthProbes': probes.length,
        'healthP95Ms': probes[(probes.length * .95).floor()],
        'healthMaxMs': probes.last
      }));
    }
    // An edition change can leave many high-ranked, unpublished rows in
    // the FTS table. A short candidate page must fall back to the full query.
    db.execute("""
      UPDATE fts_sources SET first_row=? WHERE kind='passage' AND id='hot'
    """, [start + 150]);
    final afterChange = (await search('月', limit: 20))['hits'] as List;
    expect(afterChange, hasLength(20));
    expect(afterChange.first['entityKey'], 'hot#150');
    expect(afterChange.last['entityKey'], 'hot#169');
  }, timeout: const Timeout(Duration(minutes: 3)));

  test(
      'first search leaves passages unbuilt and explicit indexing supports concurrent queries',
      () async {
    final count = int.parse(Platform.environment['ANX_SEARCH_BOOKS'] ?? '42');
    final titleCount =
        int.parse(Platform.environment['ANX_SEARCH_TITLES'] ?? '0');
    // Simulate distinct editions of the same chapters; FTS indexes each key.
    final blob = await store('txt', utf8.encode('渡口的小船迎着海风缓慢前行。\n' * 500));
    await app.db.writeTxn(() {
      for (var i = 0; i < count; i++) {
        book('v$i', blob, title: '渡口来信 $i');
      }
      for (var i = 0; i < titleCount; i++) {
        app.db.db.execute(
            "INSERT INTO notes(note_key,book_key,cfi,type,content,style_hlc,reader_note_hlc,reference_hlc,update_time_iso,delete_hlc,server_seq) VALUES (?,'v0','','highlight','合成笔记','','','','','',1)",
            ['n$i']);
      }
    });
    final watch = Stopwatch()..start();
    final first = await search('渡口');
    final firstMs = watch.elapsedMilliseconds;
    expect(first['status']['indexedBooks'], 0);
    expect(first['status']['unindexedBooks'], count);
    expect(first['status']['pendingBooks'], count);
    final build = app.fts.reindexLibrary();
    final latencies = <int>[];
    while (app.fts.getStatus()['indexing'] == true) {
      final time = Stopwatch()..start();
      expect((await http.get(url('health'))).statusCode, 200);
      latencies.add(time.elapsedMilliseconds);
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    await build;
    expect(app.fts.getStatus()['indexedBooks'], count);
    latencies.sort();
    final finished = watch.elapsedMilliseconds;
    final one = await search('渡口', scope: 'passages');
    final hot = watch.elapsedMilliseconds - finished;
    final two = await search('渡口', scope: 'passages', offset: 10);
    final ids = {
      for (final h in [...one['hits'], ...two['hits']]) h['entityKey']
    };
    expect(one['hasMore'], isTrue);
    expect(ids, hasLength(20));
    print(jsonEncode({
      'books': count,
      'notes': titleCount,
      'status': app.fts.getStatus(),
      'firstMs': firstMs,
      'totalMs': finished,
      'hotMs': hot,
      'probes': latencies.length,
      'healthP95Ms': latencies[(latencies.length * .95).floor()],
      'healthMaxMs': latencies.last
    }));
  }, timeout: const Timeout(Duration(minutes: 5)));
}

bool _poppler() {
  try {
    return Process.runSync('pdftotext', ['-v']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

const _container =
    '<container><rootfiles><rootfile full-path="OPS/main.opf" media-type="application/oebps-package+xml"/></rootfiles></container>';
