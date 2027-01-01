import 'dart:async';
import 'dart:isolate';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/search/fts_service.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/search/search_read.dart';
import 'package:archive/archive.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late Handler handler;
  late Map<String, String> headers;
  setUp(() async {
    dir = Directory.systemTemp.createTempSync('passage-search-');
    app = AnxCloudApp(dataDir: dir.path);
    handler = app.buildHandler();
    final device =
        await app.auth.issueDeviceToken(deviceName: 'test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  Future<void> put(String id, String text,
      {String ext = 'txt', Uint8List? bytes}) async {
    final b = await app.blobStore.putBytes(bytes ?? utf8.encode(text),
        kind: 'book', originalFileName: 'a.$ext');
    app.db.registerBlob(b);
    app.db.db.execute("""
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?,?,?,?,?,'','','','','',1)
    """, [id, id, b.md5, b.sha256, ext]);
  }

  Future<Map> post(Map fields, {String path = '', int code = 200}) async {
    final r = await handler(Request(
        'POST', Uri.parse('http://localhost/api/search$path'),
        headers: headers, body: jsonEncode(fields)));
    final body = await r.readAsString();
    expect(r.statusCode, code, reason: body);
    return jsonDecode(body) as Map;
  }

  test(
      'a cancelled sqlite step closes its snapshot without affecting concurrent reads',
      () async {
    await _cancelDuringRead(app.db.dbPath);
    expect(app.db.db.select('PRAGMA wal_checkpoint(TRUNCATE)').single[0], 0);
  });

  test(
      'only the original device cancels an active search, and settled ids are reusable',
      () async {
    final other =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    final task = {'x-anx-search-id': 'a' * 32, ...headers};
    final uri = Uri.parse('http://localhost/api/search');
    Future<Response> cancel({bool foreign = false}) async =>
        handler(Request('POST', Uri.parse('$uri/cancel'), headers: {
          ...task,
          if (foreign) 'authorization': 'Bearer ${other.token}'
        }));
    for (final foreign in [true, false]) {
      final body = StreamController<List<int>>();
      final started = Completer<void>();
      body.onListen = started.complete;
      final query =
          handler(Request('POST', uri, headers: task, body: body.stream));
      await started.future;
      final duplicate =
          await handler(Request('POST', uri, headers: task, body: '{}'));
      expect(duplicate.statusCode, 409);
      expect((await cancel(foreign: foreign)).statusCode, 200);
      body.add(utf8.encode('{"q":"灯塔","scope":"passages"}'));
      await body.close();
      final response = await query;
      expect(response.statusCode, foreign ? 200 : 409);
      final reply = jsonDecode(await response.readAsString());
      if (foreign) {
        expect(reply['total'], 0);
      } else {
        expect(reply['error'], 'search_cancelled');
        expect(reply.containsKey('total'), isFalse);
      }
    }
    await cancel();
    final retry =
        await handler(Request('POST', uri, headers: task, body: '{"q":"灯塔"}'));
    expect(retry.statusCode, 200);
  });

  test(
      'crosses real paragraphs and many forced splits, keeps original UTF16 offsets',
      () async {
    final phrase = '开端${'乙' * 2523}𠀀✅终点';
    await put('book', '${'甲' * 1199}😀特征\n下一段\n第三段\n$phrase');
    await app.fts.reindexLibrary();
    for (final term in ['甲😀特征', '特征下一段第三段', '特征 下一段 第三段', phrase]) {
      final result =
          await post({'scope': 'passages', 'exact': true, 'q': term});
      expect(result['total'], 1, reason: term);
      final hit = result['hits'].single;
      final preview = hit['preview'] as String;
      expect(preview, isNot(contains('�')));
      final restored = app.fts.selectedPassage(
          hit['bookKey'], hit['fileSha256'], hit['entityKey'], hit['anchor'],
          paragraph: true);
      expect(restored?.preview, hit['searchText'] ?? preview);
      expect(restored?.matchOffset, hit['searchOffset'] ?? hit['matchOffset']);
      expect(restored?.snippetMatch, hit['snippet']['match']);
      expect(
          app.fts.selectedPassage(
              'wrong', hit['fileSha256'], hit['entityKey'], hit['anchor']),
          isNull);
      expect(
          app.fts.selectedPassage(
              hit['bookKey'], 'wrong', hit['entityKey'], hit['anchor']),
          isNull);
      final rawPosition = jsonDecode(hit['anchor']) as List;
      for (final change in [
        [...rawPosition]..[0] = 'unrelated',
        [...rawPosition]..[1] = -1,
        [...rawPosition]..[1] = 0x7fffffffffffffff,
        [...rawPosition]..[2] = 0x7fffffffffffffff,
        [...rawPosition]..[3] = 0,
      ]) {
        expect(
            app.fts.selectedPassage(hit['bookKey'], hit['fileSha256'],
                hit['entityKey'], jsonEncode(change)),
            isNull);
      }

      expect(preview.startsWith(hit['snippet']['match'], hit['matchOffset']),
          isTrue);
      expect((await app.fts.passagePage(term, exact: true)).hits.single.anchor,
          hit['anchor']);
    }
    expect((await app.fts.passagePage('甲😀特征')).hits, isNotEmpty);
    expect((await app.fts.passagePage('𠀀')).hits, isNotEmpty);
    expect((await app.fts.passagePage('甲😀尾声', exact: true)).hits, isEmpty);
    final raw = await post({'scope': 'passages', 'exact': true, 'q': phrase});
    expect(raw['hits'].single['snippet']['match'], phrase);
  });

  test(
      'all occurrences, deep pagination, complete and incomplete book coverage and stale anchors',
      () async {
    await put('a', '${'句号。' * 1207}终点');
    await put('b', '句号。');
    await put('c', '它没有这个词。');
    await app.fts.reindexLibrary();
    final page = await app.fts.passagePage('句号', exact: true, offset: 1201);
    expect(page.hits, hasLength(5));
    expect(page.nextOffset, 1206);
    expect(page.matchedBooks, 2);
    expect(page.complete, isTrue);
    expect(page.coverage.map((m) => m['hits']), [1207, 1, 0]);
    final last =
        await app.fts.passagePage('句号', exact: true, offset: page.nextOffset!);
    expect(last.hasMore, isFalse);
    expect(last.nextOffset, isNull);
    expect(last.hits.map((h) => h.bookKey), ['a', 'b']);
    expect([...page.hits, ...last.hits].map((h) => h.anchor).toSet(),
        hasLength(7));
    final prior = last.hits.first;
    await put('d', '句号。另一本');
    await put('c', '句号。新版内容');
    await put('e', '图书', ext: 'cbz');
    final changed = await app.fts.passagePage('句号', exact: true, limit: 1);
    expect(changed.total, 1208);
    expect(changed.complete, isFalse);
    expect(changed.coverage.map((m) => m['keywords']),
        ['current', 'current', 'stale', 'missing', 'unsupported']);
    expect(app.fts.getStatus()['unsupportedBooks'], 1);
    expect((await app.fts.passagePage('句号', exact: true, book: 'b')).coverage,
        hasLength(1));
    expect((await app.fts.passagePage('句号', exact: true, book: 'd')).total, 0);
    expect(app.fts.bookStatuses()['d'], 'missing');
    await app.fts.indexBookIfNeeded('a', force: true);
    expect(app.fts.adjacentPassage('a', '', -1, anchor: prior.anchor), isNull);
    await post({...prior.toJson(), 'query': '句号'}, path: '/epub', code: 409);
    expect(
        app.fts.selectedPassage(
            'a', prior.fileSha256!, prior.entityKey, prior.anchor!),
        isNull);
  });

  test(
      'same file repeated phrases resolve to distinct EPUB ranges and adjacent paragraphs',
      () async {
    final zip = Archive();
    void add(String file, String text) =>
        zip.add(ArchiveFile.string(file, text));
    add('META-INF/container.xml',
        '<container><rootfiles><rootfile full-path="main.opf" /></rootfiles></container>');
    add('main.opf',
        '<package><metadata/><manifest><item id="a" href="a.xhtml" media-type="application/xhtml+xml"/><item id="b" href="b.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>');
    add('a.xhtml',
        '<html><head><title>测试</title></head><body><p>第一段</p><p>示例第一次</p><p>中间一段</p><p>示例第二次</p><p>末段</p><p>${'长' * 1199}跨块文字</p><p>节尾</p></body></html>');
    add('b.xhtml',
        '<html><head><title>后记</title></head><body><p>节首</p></body></html>');
    await put('epub', '',
        ext: 'epub', bytes: Uint8List.fromList(ZipEncoder().encode(zip)));
    await app.fts.reindexLibrary();
    expect((await app.fts.passagePage('节尾节首', exact: true)).hits, isEmpty);
    final p = await app.fts.passagePage('示例', exact: true);
    expect(p.hits, hasLength(2));
    final first = p.hits.first, last = p.hits.last;
    expect(first.entityKey, last.entityKey);
    expect(first.anchor, isNot(last.anchor));
    final cfis = <String>{};
    for (final (n, hit) in p.hits.indexed) {
      final res = await post({...hit.toJson(), 'query': '示例'}, path: '/epub');
      expect(res['occurrence'], n);
      expect(res['totalOccurrences'], 2);
      expect(res['cfi'], startsWith('epubcfi('));
      cfis.add(res['cfi']);
      final selected = app.fts.selectedPassage(
          hit.bookKey, hit.fileSha256!, hit.entityKey, hit.anchor!,
          paragraph: true)!;
      expect(selected.preview, n == 0 ? '示例第一次' : '示例第二次');
      expect(hit.toJson()['searchText'], selected.preview);
      expect(hit.toJson()['searchOffset'], 0);
      expect(
          await app.fts.selectedLocator(selected, matchOnly: true), res['cfi']);
      final whole = await app.fts.selectedLocator(selected);
      expect(whole, startsWith('epubcfi('));
      expect(whole, isNot(res['cfi']));
    }
    expect(cfis, hasLength(2));
    for (final term in ['跨块文字', '第一次中间一段', '第一次 中间一段']) {
      final split = (await app.fts.passagePage(term, exact: true)).hits.single;
      expect(
          (await post({...split.toJson(), 'query': term},
              path: '/epub'))['cfi'],
          startsWith('epubcfi('),
          reason: term);
    }
    final mid = app.fts.adjacentPassage('epub', '', -1, anchor: last.anchor)!;
    expect(mid.preview, '中间一段');
    expect(app.fts.adjacentPassage('epub', '', 1, anchor: last.anchor)!.preview,
        '末段');
    expect(app.fts.adjacentPassage('epub', '', -1, anchor: mid.anchor)!.preview,
        '示例第一次');
    expect(app.fts.adjacentPassage('epub', '', 1, anchor: 'wrong'), isNull);
    expect(
        app.fts.adjacentPassage('other', '', 1, anchor: last.anchor), isNull);
  });

  test(
      'manual metadata before and after indexing, visible answers on inactive branches only',
      () async {
    await put('a', 'nothing');
    final db = app.db.db;
    db.execute("""
      INSERT INTO notes(note_key,book_key,cfi,type,content,chapter,style_hlc,reader_note_hlc,reference_hlc,update_time_iso,delete_hlc,server_seq)
      VALUES ('n','a','here','bookmark','','孤立书签','','','','','',1)
    """);
    db.execute("""
      INSERT INTO ai_sessions(session_id,book_key,title,payload_json,hlc,server_seq)
      VALUES ('s','a','对话标题',?,'',1)
    """, [
      jsonEncode({
        'updatedAt': 1,
        'id': 's',
        'messageParents': {'2': 0},
        'activeTip': 2,
        'messages': [
          {
            'type': 'human',
            'content': {'type': 'text', 'content': '问题'}
          },
          {'type': 'ai', 'content': '<think>隐藏</think>重复 重复'},
          {'type': 'ai', 'content': '重复 新回答'}
        ],
        '_webMeta': [
          {'id': 'q'},
          {'id': 'old'},
          {'id': 'new'}
        ]
      })
    ]);
    for (final indexed in [false, true]) {
      if (indexed) await app.fts.reindexLibrary();
      final hits = await post({'scope': 'ai', 'q': '重复', 'limit': 2});
      expect(hits['total'], 3);
      expect(hits['nextOffset'], 2);
      expect(hits['hits'].first['messageId'], 'old');
      expect(hits['hits'].first['answerId'], 'old');
      expect(hits['hits'].first['anchor'], isNot(hits['hits'].last['anchor']));
      expect(
          (await post({'scope': 'ai', 'q': '重复', 'offset': 2}))['hits']
              .single['answerId'],
          'new');
      expect((await post({'scope': 'all', 'q': '隐藏'}))['hits'], isEmpty);
      expect(
          (await post({'scope': 'notes', 'q': '孤立书签'}))['hits']
              .single['entityKey'],
          'n');
    }
  });

  test(
      'long natural query still finds its last term and displays actual matching words',
      () async {
    await put('a', '${'前文' * 220}最后词');
    await app.fts.reindexLibrary();
    final term = '${List.generate(1200, (i) => 'unique$i').join(' ')} 最后词';
    final p = await app.fts.passagePage(term);
    expect(p.hits.single.snippetMatch, contains('最后'));
  });
  test(
      'legacy indexes keep readable rows while uncertain breaks and old truncation await repair',
      () async {
    await put('safe', '原文不变');
    await put('partial', '旧上限截断的尾部');
    await put('long', '${'甲' * 1199}过桥');
    await app.fts.reindexLibrary();
    app.db.db.execute('DELETE FROM fts_boundaries');
    app.db.db.execute(
        "UPDATE fts_sources SET limited=1 WHERE kind='passage' AND id='partial'");
    app.db.setMeta('fts_metadata_version', '1');
    final upgraded = FtsSearchService(db: app.db, blobStore: app.blobStore);
    try {
      expect(upgraded.getStatus()['indexedBooks'], 3);
      expect(upgraded.getStatus()['boundaryGapBooks'], 2);
      expect(upgraded.pendingBooks().map((r) => r['bookKey']),
          unorderedEquals(['long', 'partial']));
      expect(
          (await upgraded.passagePage('原文', book: 'safe', exact: true))
              .complete,
          isTrue);
      final before =
          await upgraded.passagePage('过桥', book: 'long', exact: true);
      expect(before.complete, isFalse);
      expect(before.total, 1);
      expect((await upgraded.reindexLibrary())['booksProcessed'], 2);
      expect(upgraded.getStatus()['boundaryGapBooks'], 0);
      expect(
          (await upgraded.passagePage('过桥', book: 'long', exact: true))
              .complete,
          isTrue);
    } finally {
      await upgraded.close();
    }
  });

  test(
      'streamed text windows do not lose or double count repeated matches, context can continue',
      () async {
    final content = '${'甲' * 65999}分界词${'乙' * 68000}';
    await put('window', content);
    await app.fts.reindexLibrary();
    for (final term in ['甲甲甲甲甲甲甲', '甲分界词乙', '乙乙乙乙乙']) {
      final page = await app.fts.passagePage(term, exact: true, limit: 1);
      expect(page.total, term.allMatches(content).length, reason: term);
    }
    final h = (await app.fts.passagePage('甲分界词乙', exact: true)).hits.single;
    final initial =
        await post({...h.toJson(), 'query': '甲分界词乙'}, path: '/epub');
    expect(initial['nextBeforeOffset'], 3);
    expect(initial['nextAfterOffset'], 3);
    final next = await post({...h.toJson(), 'query': '甲分界词乙', 'afterOffset': 3},
        path: '/epub');
    expect(next['nextAfterOffset'], 6);
    expect(next['occurrence'], 0);
    expect(next['totalOccurrences'], 1);
  });

  test(
      'neighbour returns a real paragraph across blank lines, not a split fragment',
      () async {
    await put('book', '起点\n\n  \n${'中' * 2650}段尾\n\n终点');
    await app.fts.reindexLibrary();
    final h = (await app.fts.passagePage('终点', exact: true)).hits.single;
    final middle = app.fts.adjacentPassage('book', '', -1, anchor: h.anchor)!;
    expect(middle.preview, '${'中' * 2650}段尾');
    expect(
        app.fts.adjacentPassage('book', '', -1, anchor: middle.anchor)!.preview,
        '起点');
    expect(
        app.fts.adjacentPassage('book', '', 1, anchor: middle.anchor)!.preview,
        '终点');
  });

  test(
      'relaxed natural questions find a term across a split without matching the whole question',
      () async {
    await put('book', '${'甲' * 1199}渡船\n${'乙' * 1199}raincoat');
    await app.fts.reindexLibrary();
    for (final (query, term) in [
      ('如何找到渡船', '渡船'),
      ('why raincoat now', 'raincoat')
    ]) {
      final result = await app.fts.passagePage(query);
      expect(result.hits.single.snippetMatch, term);
      expect((await app.fts.passagePage(query, exact: true)).hits, isEmpty);
    }
  });
  test('literal matching keeps line and word boundaries and repeated prefixes',
      () async {
    final repeated = 'a' * 3100;
    await put('book',
        '雪    山\n雪 \t \n\t  山\nCove  \t Palm\nCove  \nPalm\n$repeated\nB\n$repeated\nB');
    await put('other', '这本只有山，没有完整匹配。');
    await app.fts.reindexLibrary();
    for (final (q, count) in [
      ('雪山', 1),
      ('雪 山', 2),
      ('CovePalm', 1),
      ('COVE PALM', 2),
      ('a' * 2300 + 'b', 2),
      ('a' * 2300 + ' b', 2),
      ('a' * 2300 + 'z', 0),
      ('a' * 2300 + ' z', 0),
      ('雪海', 0)
    ]) {
      final page = await app.fts.passagePage(q, exact: true);
      expect(page.total, count, reason: q);
      for (final hit in page.hits) {
        expect(hit.bookKey, 'book');
        expect(hit.snippetMatch.toLowerCase().replaceAll(RegExp(r'\s+'), ''),
            q.toLowerCase().replaceAll(' ', ''));
      }
    }
  });
  test(
      'sparse posting windows agree with unfiltered section scans across splits and overlapping books',
      () async {
    const marker = '长江春水P15';
    final words = '山水相连。江面开阔，春风渐长。' * 120;
    final large = '头${'乙' * 2877}尾';
    String source(int n) {
      final rows = <String>[
        '${'丙' * 1199}$marker',
        words * 6,
        '${'西' * 1199}长',
        '江春水p15',
        words * 30,
        '$marker$marker',
        words * 19,
        '$large',
        words * 15,
        '${'丙' * 1199}苍穹',
        '苍穹${'甲' * 1200}',
        '一段${' ' * 3700}藏词',
        '末尾$n$marker'
      ];
      return rows.join('\n');
    }

    await put('b', source(2));
    await put('a', source(1));
    await put('other', words * 32);
    await app.fts.reindexLibrary();
    // Two batches can interleave with a third book in the same rowid range.
    app.db.db.execute("""
      UPDATE fts_sources SET first_row=(SELECT min(first_row) FROM fts_sources WHERE kind='passage'),
        last_row=(SELECT max(last_row) FROM fts_sources WHERE kind='passage') WHERE kind='passage'
    """);
    for (final (query, count) in [
      (marker, 10),
      ('苍穹', 4),
      ('一段 藏词', 2),
      (large, 2),
      ('长江春水P16', 0),
      ('苍穹苍穹', 2)
    ]) {
      final reference = <SearchHit>[];
      for (final key in ['a', 'b', 'other']) {
        final page = await app.fts
            .passagePage(query, book: key, exact: true, limit: 100);
        reference.addAll(page.hits);
      }
      expect(reference, hasLength(count), reason: query);
      final ids = <String>[];
      for (var offset = 0;;) {
        final page = await app.fts
            .passagePage(query, exact: true, offset: offset, limit: 3);
        expect(page.total, count, reason: query);
        for (final hit in page.hits) {
          expect(hit.anchor, reference[ids.length].anchor);
          expect(hit.snippetMatch, reference[ids.length].snippetMatch);
          expect(hit.preview, reference[ids.length].preview);
          ids.add(hit.anchor!);
        }
        if (!page.hasMore) break;
        offset = page.nextOffset!;
      }
      expect(ids.toSet(), hasLength(reference.length));
    }
  });
}

Future<void> _cancelDuringRead(String path) async {
  final start = ReceivePort();
  final ready = start.sendPort;
  final abort = Completer<void>();
  final query = searchRead(path, abort.future, (db) {
    ready.send(true);
    return db.select("""
        WITH RECURSIVE seq(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM seq WHERE i<50000000)
        SELECT sum(i) FROM seq
      """).single[0];
  });
  final stopped = expectLater(query, throwsA(isA<SearchCancelled>()));
  await start.first;
  start.close();
  final other = Completer<void>();
  expect(
      await searchRead(
          path, other.future, (db) => db.select('SELECT 37').single[0]),
      37);
  other.complete();
  abort.complete();
  await stopped;

  expect(await searchRead(path, null, (db) => db.select('SELECT 42').single[0]),
      42);
}
