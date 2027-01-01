import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:anx_cloud_server/storage/pdf_corrections.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/epub_extractor.dart';
import 'package:archive/archive.dart';
import 'package:test/test.dart';

import 'large_epub_fixture.dart';
import 'pdf_fixture.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late String sha, path;
  const here = 'epubcfi(/6/2[part]!/4/2/4/1:1)';
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('read_tools_');
    app = AnxCloudApp(dataDir: dir.path);
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>',
      'main.opf':
          '<package><metadata/><manifest><item id="part" href="part.xhtml" media-type="application/xhtml+xml"/><item id="nav" href="nav.xhtml" properties="nav"/></manifest><spine><itemref idref="part"/></spine></package>',
      'nav.xhtml':
          '<html><body><nav><a href="part.xhtml#first">同名</a><a href="part.xhtml#next">同名</a></nav></body></html>',
      'part.xhtml':
          '<html><head/><body><section id="first"><h1>起点</h1><p>北风和渡口</p></section><section id="next"><h1>终点</h1><p>雪山与渡口</p></section></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    final blob = await app.blobStore.putBytes(
        Uint8List.fromList(ZipEncoder().encode(archive)),
        kind: 'book',
        originalFileName: 'a.epub');
    app.db.registerBlob(blob);
    sha = blob.sha256;
    path = app.blobStore.absolutePath(blob.relPath);
    for (final key in ['one', 'two', 'deleted']) {
      app.db.db.execute('''
        INSERT INTO books(book_key,title,author,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq,is_deleted)
        VALUES (?,'同名书',?,?,?,'epub','2025-03-01','','2025-03-02','','',1,?)
      ''', [key, '作家$key', blob.md5, sha, key == 'deleted' ? 1 : 0]);
    }
    app.db.db.execute('''
      INSERT INTO tags VALUES('a','花',1,0,'',1),('b','树',2,0,'',1),('hidden','已删',3,1,'',1);
      INSERT INTO book_tags VALUES('one:a','one','a',0,'',1),('two:b','two','b',0,'',1);
      INSERT INTO reading_time_counters VALUES('A','one','2025-03-02',40,1),('B','one','2025-03-02',12,1),('A','one','2025-03-01',23,1),('B','two','2025-03-01',4,1),('A','deleted','2025-03-01',200,1);
      INSERT INTO reading_time_cleared VALUES('A','one','2025-03-02',10,1);
    ''');
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });
  Map<String, ReaderTool> grant(Set<String> ids,
      {String? key = 'one',
      String? cfi = here,
      String? format,
      void Function()? check}) {
    final tools = <String, ReaderTool>{};
    addLibraryTools(tools,
        fts: app.fts,
        grants: ids,
        bookKey: key,
        currentCfi: cfi,
        format: format,
        fileSha256: sha,
        utcOffsetMinutes: 330,
        check: check);
    return tools;
  }

  test('skill receipts exclude private instructions', () {
    expect(
        toolReceipt('load_reading_skill', 'success', {
          'skill': 'original',
          'skillName': '核对原话',
          'method': 'private',
          'body': 'private',
        }),
        {
          'name': 'load_reading_skill',
          'status': 'success',
          'skill': 'original',
          'skillName': '核对原话'
        });
  });

  test(
      'other books use the same search scopes, include attributed discussion and require an exact edition',
      () async {
    final stamp = app.db.nextServerHlc(nodeId: 'test');
    await app.db.writeTxn(() {
      for (final type in [
        'highlight',
        'bookmark',
        'thought:v1:user:private',
        'thought:v1:ai:reply:private'
      ]) {
        app.db.upsertMergedNoteInTxn(
            SyncNoteRecord(
              noteKey: type,
              bookKey: 'two',
              cfi: here,
              type: type,
              content: '摘录',
              chapter: '第一章',
              color: '66CCFF',
              styleHlc: stamp,
              readerNote: type,
              readerNoteHlc: stamp,
              createTimeIso: '2025-03-02',
              updateTimeIso: '2025-03-02',
              isDeleted: false,
              deleteHlc: stamp,
            ),
            sourceDevice: 'test');
      }
    });
    final selected = {
      'bookKey': 'two',
      'fileSha256': sha,
      'passages': false,
      'annotations': true
    };
    final citations = <Document>[];
    var active = true;
    Map<String, ReaderTool> build(List items, {ReaderTool? current}) {
      final tools = <String, ReaderTool>{
        if (current != null) 'search_notes': current
      };
      addOtherBookTools(tools,
          fts: app.fts,
          selected: items,
          attached: 'one',
          citations: citations, check: () {
        if (!active) throw const ConversationConflict();
      }, abort: Future<void>.delayed(const Duration(seconds: 1)), offset: 0);
      return tools;
    }

    for (final values in [
      [selected, selected],
      [
        {...selected, 'bookKey': 'one'}
      ],
      [
        {...selected, 'extra': 'all'}
      ],
      [
        {...selected, 'semanticModel': 'not-for-annotations'}
      ],
      [
        {...selected, 'passages': true, 'semanticModel': ' '}
      ],
      [
        {...selected, 'passages': true, 'semanticModel': 'm', 'extra': 1}
      ],
      [
        {...selected, 'annotations': false}
      ],
      List.filled(9, selected),
    ]) {
      expect(() => build(values), throwsFormatException);
    }
    expect(
        () => build([
              {...selected, 'fileSha256': 'changed'}
            ]),
        throwsA(isA<ConversationConflict>()));
    expect(
        () => build([
              {...selected, 'bookKey': 'deleted'}
            ]),
        throwsA(isA<ConversationConflict>()));
    final noteOnly = build([selected]);
    expect(noteOnly.keys, ['search_notes']);
    final notes = noteOnly['search_notes']!;
    expect(notes.schema['properties']['bookKey']['enum'], ['two']);
    for (final args in [
      {},
      {'bookKey': 'one'},
      {'bookKey': 'deleted'},
      {'bookKey': 'two', 'kind': 'private-memory'},
      {'bookKey': 'two', 'thread': 'private'}
    ]) {
      await expectLater(notes.invoke(args), throwsFormatException);
    }
    final result = await notes.invoke({'bookKey': 'two'});
    expect(jsonEncode(result), contains('highlight'));
    expect(result['total'], 4);
    expect(result['notes'].map((m) => m['author']),
        unorderedEquals(['读者笔记', '书签', '读者想法', 'AI 回复']));
    expect(
        (await notes.invoke({'bookKey': 'two', 'kind': 'thoughts'}))['total'],
        1);
    expect(
        (await notes.invoke({'bookKey': 'two', 'kind': 'discussion'}))['total'],
        2);
    expect((await notes.invoke({'bookKey': 'two', 'kind': 'all'}))['total'], 4);
    expect(citations.every((item) => item['bookKey'] == 'two'), isTrue);
    final original = ReaderTool.structured(
        'only attachment', notes.schema, (args) async => {'attached': true});
    final combined = build([selected], current: original)['search_notes']!;
    expect(await combined.invoke({}), {'attached': true});
    expect((await combined.invoke({'bookKey': 'two'}))['total'], 4);
    final selectedPassages = {
      ...selected,
      'passages': true,
      'annotations': false
    };
    final text = build([selectedPassages]);
    expect(text.keys, ['search_book']);
    final notBuilt = await build([selectedPassages])['search_book']!
        .invoke({'bookKey': 'two', 'query': '渡口'});
    expect(notBuilt['passages'], isEmpty);
    expect(notBuilt['indexStatus'], 'missing');
    expect(notBuilt['message'], contains('直接核对'));
    expect(app.fts.bookStatuses()['two'], 'missing');
    await app.fts.indexBookIfNeeded('two');
    await expectLater(
        text['search_book']!.invoke({'bookKey': 'one', 'query': '渡口'}),
        throwsFormatException);
    final found =
        await text['search_book']!.invoke({'bookKey': 'two', 'query': '渡口'});
    expect(found['passages'], isNotEmpty);
    expect(citations.every((item) => item['bookKey'] == 'two'), isTrue);
    final ready = build([selectedPassages])['search_book']!;
    // Even a previously populated index must not supply a missing book.
    final missing = await File(path).rename('$path.missing');
    expect(
        () => build([selectedPassages]), throwsA(isA<ConversationConflict>()));
    await expectLater(ready.invoke({'bookKey': 'two', 'query': '渡口'}),
        throwsA(isA<ConversationConflict>()));
    await missing.rename(path);
    final beforeSelection = citations.length;
    final delayed = <String, ReaderTool>{};
    addOtherBookTools(delayed,
        fts: app.fts,
        selected: [selectedPassages],
        attached: 'one',
        citations: citations,
        check: () {}, select: (query, lookup, verify) async {
      expect(await lookup('空无一物'), isEmpty);
      final results = await lookup(query);
      expect(results, isNotEmpty);
      expect(citations, hasLength(beforeSelection));
      verify();
      await File(path).rename('$path.missing');
      expect(verify, throwsA(isA<ConversationConflict>()));
      return results;
    }, abort: Future<void>.delayed(const Duration(seconds: 1)), offset: 0);
    await expectLater(
        delayed['search_book']!.invoke({'bookKey': 'two', 'query': '渡口'}),
        throwsA(isA<ConversationConflict>()));
    expect(citations, hasLength(beforeSelection));
    await missing.rename(path);
    active = false;
    await expectLater(combined.invoke({'bookKey': 'two'}),
        throwsA(isA<ConversationConflict>()));
    active = true;
    app.db.db
        .execute("UPDATE books SET file_sha256='new' WHERE book_key='two'");
    await expectLater(combined.invoke({'bookKey': 'two'}),
        throwsA(isA<ConversationConflict>()));
  });

  test(
      'all granted read tools are available immediately, with no discovery step',
      () {
    final scopes = {
      'bookshelf_lookup',
      'current_reading_metadata',
      'current_book_toc',
      'reading_history',
      'calculator',
      'current_time',
      'tags_list',
      'books_tags_list',
      'current_chapter_content',
      'chapter_content_by_href',
    };
    final tools = grant(scopes);
    expect(
        tools.keys,
        unorderedEquals([
          'bookshelf_lookup',
          'current_reading_metadata',
          'current_book_toc',
          'reading_history',
          'calculator',
          'current_time',
          'query_tags',
          'read_chapter',
        ]));
    expect(grant({'calculator'}).keys, ['calculator']);
    expect(grant({}), isEmpty);
    expect(grant({'current_book_toc', 'read_chapter', 'edit'}, key: null),
        isEmpty);
    expect(
        grant(scopes, key: null).keys,
        unorderedEquals([
          'bookshelf_lookup',
          'reading_history',
          'calculator',
          'current_time',
          'query_tags',
        ]));
  });

  test('independent grants are rechecked even after repeated uses', () async {
    final scopes = {
      'current_chapter_content',
      'chapter_content_by_href',
      'current_time'
    };
    final available = grant(scopes);
    final read = available['read_chapter']!;
    const href = 'epubcfi(/6/2!/4/4)';
    // An exact identifier works without granting or first calling the TOC.
    expect((await read.invoke({'href': href}))['content'], contains('雪山'));
    scopes.remove('chapter_content_by_href');
    await expectLater(read.invoke({'href': href}), throwsFormatException);
    expect((await read.invoke({}))['content'], contains('北风'));
    final time = available['current_time']!;
    for (var i = 0; i < 30; i++) {
      expect((await time.invoke({}))['utcIso'], isA<String>());
    }
    scopes.remove('current_time');
    await expectLater(time.invoke({}),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
  });

  test(
      'same-title editions, long descriptions and tag assignments remain distinct',
      () async {
    final title = '${'标题' * 550}末';
    final description = '${'简介' * 900}💡尾';
    app.db.db.execute(
        'UPDATE books SET title=?, description=?', [title, description]);
    final tools = grant(
        {'bookshelf_lookup', 'current_reading_metadata', 'books_tags_list'});
    final shelf = tools['bookshelf_lookup']!;
    final first = await shelf.invoke({'query': '末', 'limit': 1});
    final second =
        await shelf.invoke({'query': '末', 'offset': first['nextOffset']});
    expect(first['totalEntries'], 2);
    expect(first['complete'], false);
    expect(first['results'].single['description'], description);
    expect(second['results'].single['bookKey'], 'two');
    expect(second['results'].single['title'], title);
    expect(second['hasMore'], false);
    final all = await shelf.invoke({'query': title});
    expect(all['complete'], true);
    final metadata = await tools['current_reading_metadata']!.invoke({});
    expect(metadata['description'], description);
    expect(metadata['complete'], true);
    final tags = tools['query_tags']!;
    final a = await tags.invoke({
      'bookKeys': ['one', 'two'],
      'limit': 1
    });
    final b = await tags.invoke({
      'bookKeys': ['one', 'two'],
      'offset': a['nextOffset']
    });
    expect(a['assignments'].single['bookKey'], 'one');
    expect(b['assignments'].single['bookKey'], 'two');
    expect(b['hasMore'], false);
  });

  test('shelf filtering and pagination report complete and empty result sets',
      () async {
    final tools = grant({'tags_list', 'bookshelf_lookup'});
    expect(tools.keys, unorderedEquals(['query_tags', 'bookshelf_lookup']));
    final shelf = tools['bookshelf_lookup']!;
    final result = await shelf.invoke({
      'query': '作家',
      'format': 'epub',
      'groupKey': 'group:root',
      'limit': 1
    });
    expect(result['totalEntries'], 2);
    expect(result['nextOffset'], 1);
    expect(result['results'].single['bookKey'], 'one');
    expect((await shelf.invoke({'offset': 1}))['results'].single['bookKey'],
        'two');
    expect(
        await shelf.invoke({'query': '%'}).then((s) => s['results']), isEmpty);
    expect(shelf.invoke({'include_deleted': true}), throwsFormatException);
    expect(result['returned'], 1);
    expect(result['hasMore'], isTrue);
    final all = await shelf.invoke({'limit': 5000});
    expect(all['returned'], 2);
    expect(all['hasMore'], isFalse);
    expect(all, isNot(contains('nextOffset')));
    for (final (args, total) in [
      ({'query': '词' * 2048}, 0),
      ({'offset': 2000000}, 2),
    ]) {
      final empty = await shelf.invoke(args);
      expect(empty['results'], isEmpty);
      expect(empty['totalEntries'], total);
      expect(empty['returned'], 0);
      expect(empty['hasMore'], isFalse);
      expect(empty, isNot(contains('nextOffset')));
    }
    await expectLater(shelf.invoke({'limit': 0}), throwsFormatException);
    expect(app.fts.getStatus()['indexedBooks'], 0);
  });
  test(
      'dictionary and per-book assignments are independent; malformed input cannot switch scopes',
      () async {
    final dict = grant({'tags_list'})['query_tags']!;
    final attached = grant({'books_tags_list'})['query_tags']!;
    expect((await dict.invoke({}))['tags'], hasLength(2));
    final entries = await attached.invoke({
      'bookKeys': [for (int i = 0; i < 1200; i++) 'missing-$i', 'one', 'two']
    });
    expect(entries['requestedBooks'], 1202);
    expect(entries['matchedBooks'], 2);
    expect(entries['returned'], 2);
    expect(entries['totalEntries'], 2);
    expect(entries['hasMore'], isFalse);
    expect(
        dict.invoke({
          'bookKeys': ['one']
        }),
        throwsFormatException);
    expect(attached.invoke({}), throwsFormatException);
    expect(attached.invoke({'bookKeys': []}), throwsFormatException);
    expect(
        attached.invoke({
          'bookKeys': ['']
        }),
        throwsFormatException);
    expect(
        (await attached.invoke({
          'bookKeys': ['two', 'deleted']
        }))['assignments']
            .single['name'],
        '树');
  });
  test(
      'deleted tag links do not turn an assigned book into a second untagged result',
      () async {
    app.db.db.execute(
        "INSERT INTO book_tags VALUES('one:hidden','one','hidden',0,'',1)");
    final tool = grant({'books_tags_list'})['query_tags']!;
    final result = await tool.invoke({
      'bookKeys': ['one', 'deleted']
    });
    expect(result['requestedBooks'], 2);
    expect(result['matchedBooks'], 1);
    expect(result['assignments'].single['tagKey'], 'a');
    app.db.db.execute("UPDATE tags SET is_deleted=1 WHERE tag_key='a'");
    final empty = await tool.invoke({
      'bookKeys': ['one']
    });
    expect(empty['assignments'].single['tagKey'], isNull);
    expect(empty['matchedBooks'], 1);
  });

  test('history uses structured scope, active book keys and all matching days',
      () async {
    final tool = grant({'reading_history'})['reading_history']!;
    final result = await tool.invoke({'limit': 1});
    expect(result['scope'], 'book');
    expect(result['bookKey'], 'one');
    expect(result['totalSeconds'], 65);
    expect(result['records'].single['seconds'], 42);
    expect(result['activeDays'], 2);
    expect(result['hasMore'], isTrue);
    expect(result['nextOffset'], 1);
    expect((await tool.invoke({'offset': 1}))['hasMore'], isFalse);
    expect(
        (await tool.invoke(
            {'from': '2025-03-02', 'to': '2025-03-02'}))['totalSeconds'],
        42);
    for (final args in [
      {'scope': 'library', 'bookKey': 'two'},
      {'scope': 'other'},
      {'bookKey': 'deleted'},
      {'bookKey': 'not-in-library'},
      {'from': '2025-02-29'},
      {'from': '2025-03-02', 'to': '2025-03-01'},
    ]) {
      await expectLater(tool.invoke(args), throwsFormatException);
    }
    // Both editions have the same title. A real key selects one unambiguously.
    expect((await tool.invoke({'bookKey': 'two'}))['totalSeconds'], 4);
    final all = await tool.invoke({'scope': 'library'});
    expect(all['scope'], 'library');
    final dashboard = app.db.getReadingStatistics();
    expect(all['totalSeconds'], dashboard['totalSeconds']);
    expect(all['totalSeconds'], 269);
    expect(all['activeDays'], dashboard['activeDays']);
    expect(all['activeBookSeconds'], 69);
    expect(all['matchedBooks'], 2);
    expect(all['retainedSeconds'], 200);
    expect(jsonEncode(all), isNot(contains('deleted')));
    expect(all['totalEntries'], 3);
    expect(all['hasMore'], isFalse);
    final global = grant({'reading_history'}, key: null)['reading_history']!;
    await expectLater(global.invoke({}), throwsA(isA<ToolInputError>()));
    expect((await global.invoke({'bookKey': 'two'}))['totalSeconds'], 4);
    expect((await global.invoke({'scope': 'library'}))['totalSeconds'], 269);
  });

  test('retained days affect library totals without disclosing removed books',
      () async {
    app.db.db.execute('''
      INSERT INTO reading_time_counters VALUES
        ('A','deleted','2025-03-03',700,1),
        ('B','missing-book','2025-03-03',32,1),
        ('C','one','2025-03-03',20,1);
      INSERT INTO reading_time_cleared VALUES
        ('A','deleted','2025-03-03',600,1),
        ('C','one','2025-03-03',200,1);
    ''');
    final tool = grant({'reading_history'})['reading_history']!;
    final result = await tool.invoke({'scope': 'library', 'limit': 1});
    final dashboard = app.db.getReadingStatistics();
    expect(result['totalSeconds'], dashboard['totalSeconds']);
    expect(result['activeDays'], dashboard['activeDays']);
    expect(result['activeDays'], 3);
    expect(result['activeBookSeconds'], 69);
    expect(result['retainedSeconds'], 332);
    expect(result['totalEntries'], 3);
    expect(result['complete'], false);
    final retained = await tool
        .invoke({'scope': 'library', 'from': '2025-03-03', 'to': '2025-03-03'});
    expect(retained['totalSeconds'], 132);
    expect(retained['activeDays'], 1);
    expect(retained['records'], isEmpty);
    expect(retained['matchedBooks'], 0);
    expect(retained['complete'], true);
    expect(retained['notice'], contains('132'));
    expect(
        jsonEncode(retained), isNot(matches(RegExp('deleted|missing-book'))));
  });
  test(
      'passage receipts distinguish a skipped search from empty and selected hits',
      () async {
    var selections = 0;
    final citations = <Document>[];
    Future<Document> search(String query, {bool delegate = false}) async {
      final tool = passageTool(
          fts: app.fts,
          key: 'one',
          model: null,
          citations: citations,
          verify: () {},
          abort: Future<void>.delayed(const Duration(seconds: 5)),
          select: !delegate
              ? null
              : (term, lookup, verify) async {
                  selections++;
                  final hits = await lookup(term);
                  verify();
                  return hits.take(1).toList();
                });
      return toolReceipt(
          'search_book', 'success', await tool.invoke({'query': query}));
    }

    final skipped = await search('渡口', delegate: true);
    expect(selections, 0);
    expect(skipped['bookTitle'], '同名书');
    expect(skipped['indexStatus'], 'missing');
    expect(skipped['retrieval'], 'none');
    expect(skipped['executor'], isNull);
    expect(skipped['details'], isNull);
    await app.fts.indexBookIfNeeded('one');
    final empty = await search('无关词句');
    expect(empty['executor'], 'main');
    expect(empty['retrieval'], 'keyword');
    expect(empty['indexStatus'], 'ready');
    expect(empty['returned'], 0);
    expect(empty['details'], isNull);
    final matched = await search('渡口', delegate: true);
    expect(selections, 1);
    expect(matched['executor'], 'agent');
    expect(matched['retrieval'], 'keyword');
    expect(matched['details'], hasLength(1));
    final hit = matched['details'].single;
    expect(hit['index'], citations.single['index']);
    expect(hit['bookTitle'], '同名书');
    expect(hit['chapter'], citations.single['chapter']);
    expect(hit['excerpt'], contains('渡口'));
    expect(jsonEncode(matched), isNot(contains('epubcfi(')));
  });

  test('a failed outline load can recover on the same tool instance', () async {
    final toc = grant({'current_book_toc'})['current_book_toc']!;
    final file = await File(path).rename('$path.missing');
    await expectLater(
        toc.invoke({}),
        throwsA(isA<AiFailure>()
            .having((e) => e.code, 'code', 'tool_data_unavailable')));
    await file.rename(path);
    final page = await toc.invoke({'limit': 1});
    expect(page['returned'], 1);
    expect(page['hasMore'], isTrue);
    final next = await toc.invoke({'limit': 100, 'offset': page['nextOffset']});
    expect(next['returned'], 1);
    expect(next['hasMore'], isFalse);
    expect(next, isNot(contains('nextOffset')));
  });

  test(
      'read exactly current or requested chapter, check edition and revocation without changing progress',
      () async {
    final db = app.db.db;
    final changes = db.select('SELECT total_changes() n').single['n'];
    final toc = grant({'current_book_toc'})['current_book_toc']!;
    final outline = await toc.invoke({});
    final list = outline['toc'];
    expect(list, hasLength(2));
    expect(outline['currentLocation'],
        {'href': list.first['href'], 'title': '同名'});
    expect(list.toString(), isNot(contains('北风')));
    final current = grant({'current_chapter_content'})['read_chapter']!;
    final other = grant({'chapter_content_by_href'})['read_chapter']!;
    final read = await current.invoke({});
    expect(read['content'], '起点\n北风和渡口');
    final detail =
        toolReceipt('read_chapter', 'success', read)['details'].single;
    expect(detail['bookTitle'], '同名书');
    expect(detail['chapter'], read['title']);
    expect(detail['excerpt'], '起点 北风和渡口');
    expect(detail.containsKey('locator'), isFalse);
    expect(current.invoke({'href': list.last['href']}), throwsFormatException);
    expect(other.invoke({}), throwsFormatException);
    expect(other.invoke({'href': 'unknown'}), throwsA(isA<ToolInputError>()));
    expect((await other.invoke({'href': list.last['href']}))['content'],
        '终点\n雪山与渡口');
    expect(grant({'current_chapter_content'}, cfi: null), isEmpty);
    final range = grant({'current_chapter_content'},
        cfi: 'epubcfi(/6/2[part]!/4/4,/2/1:0,/4/1:2)')['read_chapter']!;
    expect((await range.invoke({}))['content'], '终点\n雪山与渡口');
    for (final cfi in [
      'epubcfi(/6/2!/4/4/4/1:500)',
      'epubcfi(/6/2!/4/999/1:0)',
      'epubcfi(/6/4!/4/4/1:0)'
    ]) {
      final invalid =
          grant({'current_chapter_content'}, cfi: cfi)['read_chapter']!;
      await expectLater(invalid.invoke({}), throwsFormatException);
    }
    final metadata =
        grant({'current_reading_metadata'})['current_reading_metadata']!;
    expect((await metadata.invoke({}))['position'], here);
    expect(db.select('SELECT total_changes() n').single['n'], changes);
    var calls = 0;
    final revoked = grant({'current_book_toc'}, check: () {
      if (++calls == 2) throw StateError('revoked');
    });
    await expectLater(
        revoked['current_book_toc']!.invoke({}), throwsStateError);
    db.execute("UPDATE books SET file_sha256='different' WHERE book_key='one'");
    await expectLater(current.invoke({}), throwsFormatException);
  });
  test('chapter prefix requests are optional and report actual truncation',
      () async {
    final chapter = grant({'current_chapter_content'})['read_chapter']!;
    final short = await chapter.invoke({'maxCharacters': 2});
    expect(short['content'], '起点');
    expect(short['truncated'], isTrue);
    final large = await chapter.invoke({'maxCharacters': 50000});
    expect(large['content'], '起点\n北风和渡口');
    expect(large['truncated'], isFalse);
    await expectLater(
        chapter.invoke({'maxCharacters': 0}), throwsFormatException);
    expect(await chapter.invoke({}), large);
  });

  test(
      'UTF-16 quote ranges distinguish repeated text and reject mismatched counts',
      () async {
    Future<String?> locate(int occurrence, {int total = 2}) =>
        locateEpubQuote(path,
            spineIndex: 0,
            href: 'part.xhtml',
            text: '渡口',
            occurrence: occurrence,
            totalOccurrences: total);
    expect(await locate(0), 'epubcfi(/6/2!/4/2/4,/1:3,/1:5)');
    expect(await locate(1), 'epubcfi(/6/2!/4/4/4,/1:3,/1:5)');
    expect(await locate(1, total: 3), isNull);
  });
  test(
      'PDF retains physical page numbers and never substitutes for a blank page',
      () async {
    final blob = await app.blobStore
        .putBytes(pdfFixture(), kind: 'book', originalFileName: 'a.pdf');
    app.db.registerBlob(blob);
    sha = blob.sha256;
    app.db.db.execute(
        "UPDATE books SET format='pdf', file_md5=?, file_sha256=? WHERE book_key='one'",
        [blob.md5, sha]);
    final list = await grant({'current_book_toc'},
            cfi: 'epubcfi(/6/6)')['current_book_toc']!
        .invoke({});
    expect(list['toc'].single['title'], 'Chinese');
    expect(list['toc'].single['href'], 'epubcfi(/6/4)');
    expect(list['currentLocation'],
        {'href': 'epubcfi(/6/4)', 'title': 'Chinese', 'percentage': 1.0});
    final chapter = grant({'chapter_content_by_href'})['read_chapter']!;
    final selected = await chapter.invoke({'page': 2});
    expect(selected['title'], '第 2 页');
    final detail =
        toolReceipt('read_chapter', 'success', selected)['details'].single;
    expect(detail['bookTitle'], '同名书');
    expect(detail['chapter'], '第 2 页');
    expect(detail['excerpt'], contains('中文检索第三节'));
    expect(selected['content'], contains('中文检索第三节'));
    expect(selected['locator'], 'epubcfi(/6/4)');
    expect(selected.containsKey('image'), isFalse);
    for (final args in [
      {},
      {'page': 0},
      {'page': 4},
      {'page': '2'},
      {'page': 2.2},
      {'page': 2, 'href': 'epubcfi(/6/4)'},
      {'page': 2, 'originalPage': true},
      {'href': 'epubcfi(/6/3)'},
    ]) {
      await expectLater(chapter.invoke(args), throwsFormatException,
          reason: '$args');
    }
    final hereOnly = grant({'current_chapter_content'},
        cfi: 'epubcfi(/6/4)')['read_chapter']!;
    await expectLater(hereOnly.invoke({'page': 3}), throwsFormatException);
    expect(
        (await chapter.invoke({'href': list['toc'].single['href']}))['content'],
        contains('中文检索第三节'));
    Future<Json> current(int page) => grant({'current_chapter_content'},
            cfi: 'epubcfi(/6/${page * 2})')['read_chapter']!
        .invoke({});
    final paged = grant({'current_chapter_content'},
        cfi: 'epubcfi(/6/4)')['read_chapter']!;
    final firstPart = await paged.invoke({'maxCharacters': 2});
    expect(firstPart['nextOffset'], 2);
    expect(firstPart['complete'], false);
    final lastPart = await paged.invoke({'offset': firstPart['nextOffset']});
    expect(lastPart['complete'], true);
    expect(firstPart['content'] + lastPart['content'], selected['content']);
    final second = await current(2);
    expect(second['content'], contains('中文检索第三节'));
    expect(second['content'], isNot(contains('READ THIS PAGE')));
    await expectLater(
        current(1),
        throwsA(isA<AiFailure>()
            .having((e) => e.code, 'code', 'tool_data_unavailable')));
    expect(app.fts.getStatus()['indexedBooks'], 0);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils and poppler-data');
  test('page arguments and original images cannot read any EPUB chapter',
      () async {
    final reader = grant({'chapter_content_by_href'})['read_chapter']!;
    await expectLater(reader.invoke({'page': 1}), throwsFormatException);
    await expectLater(
        confirmedPdfPage(
            fts: app.fts,
            bookKey: 'one',
            fileSha256: sha,
            grants: {'chapter_content_by_href'},
            page: 1),
        throwsFormatException);
  });
  test('PDF original requires a matching current-page or explicit-page grant',
      () async {
    for (final grants in [
      <String>{},
      {'current_chapter_content'}
    ]) {
      await expectLater(
          () => confirmedPdfPage(
                fts: app.fts,
                bookKey: 'one',
                fileSha256: sha,
                grants: grants,
                page: 2,
                currentCfi: 'epubcfi(/6/2)',
              ),
          throwsA(isA<FormatException>()
              .having((e) => e.message, 'message', contains('authorized'))));
    }
  });

  Future<void> replaceCurrent(Uint8List data, String format) async {
    final blob = await app.blobStore
        .putBytes(data, kind: 'book', originalFileName: 'a.$format');
    app.db.registerBlob(blob);
    sha = blob.sha256;
    path = app.blobStore.absolutePath(blob.relPath);
    app.db.db.execute(
        "UPDATE books SET format=?, file_md5=?, file_sha256=? WHERE book_key='one'",
        [format, blob.md5, sha]);
  }

  Future<void> splitEpub({bool toc = true, bool missing = false}) async {
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf': '''
        <package><metadata/><manifest>
          ${toc ? '<item id="nav" href="toc.xhtml" properties="nav"/>' : ''}
          ${[
        1,
        2,
        3,
        4,
        5
      ].map((n) => '<item id="s$n" href="$n.xhtml" media-type="application/xhtml+xml"/>').join()}
        </manifest><spine>
          <itemref idref="s1"/><itemref idref="s2"/><itemref idref="s3" linear="no"/><itemref idref="s4"/><itemref idref="s5"/>
        </spine></package>''',
      if (toc)
        'toc.xhtml': '''
        <html><body><nav><ol>
          <li><a href="1.xhtml#a">第一卷</a><ol>
            <li><a href="1.xhtml#a">同名章</a></li>
            <li><a href="4.xhtml#b">同名章</a></li>
          </ol></li>
        </ol></nav></body></html>''',
      '1.xhtml': '<html><body><p>章外序言</p><p id="a">甲开始</p></body></html>',
      if (!missing)
        '2.xhtml': '<html><body><h2>中间小标题</h2><p>连续🌊正文</p></body></html>',
      '3.xhtml': '<html><body><p>独立脚注不能混入</p></body></html>',
      '4.xhtml':
          '<html><body><p>甲末尾</p><p id="b">乙开始</p><p>乙中段</p></body></html>',
      '5.xhtml': '<html><body><p>乙末尾</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await replaceCurrent(
        Uint8List.fromList(ZipEncoder().encode(archive)), 'epub');
  }

  void saveOutline(List<Map> rows, {String key = 'one', String? file}) {
    app.db.db.execute('''
      INSERT OR REPLACE INTO web_state(state_key,state_value,revision)
      VALUES (?,?,1)
    ''', [
      'epub-outline:${jsonEncode([key, file ?? sha])}',
      jsonEncode({'name': '自设', 'rows': rows})
    ]);
  }

  test(
      'reader outline preserves parent/child positions and splits chapter ends inside text',
      () async {
    await splitEpub();
    const start = 'epubcfi(/6/2[s1]!/4/4[a]/1:1)';
    const end = 'epubcfi(/6/8[s4]!/4/4[b]/1:1)';
    final rows = [
      {
        'rank': 1,
        'fraction': 0.1,
        'label': '卷名',
        'href': '1.xhtml#part',
        'position': start
      },
      {'rank': 2, 'fraction': 0.1, 'label': '第一小节', 'href': start},
      {'rank': 2, 'fraction': 0.7, 'label': '另一个起点', 'href': end},
    ];
    saveOutline(rows, key: 'other');
    saveOutline(rows, file: 'stale');
    final grants = {
      'current_book_toc',
      'current_chapter_content',
      'chapter_content_by_href'
    };
    Map<String, ReaderTool> reader(
            [String cfi = 'epubcfi(/6/4[s2]!/4/4/1:2)']) =>
        grant(grants, format: 'epub', cfi: cfi);
    expect((await reader()['read_chapter']!.invoke({}))['content'],
        startsWith('甲开始'));
    saveOutline(rows);
    final tools = reader();
    final tree = await tools['current_book_toc']!.invoke({});
    expect(tree['source'], 'reader outline');
    final volume = tree['toc'].single;
    expect(volume['title'], '卷名');
    expect(volume['children'].map((m) => m['title']), ['第一小节', '另一个起点']);
    expect(tree['currentLocation']['title'], '第一小节');
    final preface = reader('epubcfi(/6/2!/4,/2,/4/1:3)');
    expect((await preface['read_chapter']!.invoke({}))['content'], '章外序言\n甲');
    final read = tools['read_chapter']!;
    final head = await read.invoke({'maxCharacters': 4});
    final tail = await read
        .invoke({'href': volume['href'], 'offset': head['nextOffset']});
    expect(head['content'] + tail['content'], '开始\n中间小标题\n连续🌊正文\n甲末尾\n乙');
    expect(tail['complete'], true);
    expect(tail['firstSpine'], 1);
    expect(tail['lastSpine'], 4);
    expect(
        (await read
            .invoke({'href': volume['children'].last['href']}))['content'],
        '开始\n乙中段\n乙末尾');
    final notes = reader('epubcfi(/6/6!/4/2,,/1:8)');
    expect((await notes['read_chapter']!.invoke({}))['content'], '独立脚注不能混入');
    app.db.db.execute("DELETE FROM web_state");
    await expectLater(read.invoke({'offset': 1}), throwsA(isA<AiFailure>()));
    expect((await reader()['read_chapter']!.invoke({}))['content'],
        startsWith('甲开始'));
  });

  test(
      'reader chapter delimiters are checked in the source file before returning text',
      () async {
    await splitEpub();
    final start = {
      'rank': 1,
      'fraction': 0.0,
      'label': '开篇',
      'href': 'epubcfi(/6/4!/4/4/1:0)'
    };
    final end = {
      'rank': 2,
      'fraction': 0.3,
      'label': '第二节',
      'href': 'epubcfi(/6/4!/4/4/1:4)'
    };
    Future<Document> read() => grant({'current_chapter_content'},
            cfi: 'epubcfi(/6/4!/4/4/1:1)')['read_chapter']!
        .invoke({});
    saveOutline([start, end]);
    expect((await read())['content'], '连续🌊');
    for (final invalid in [
      'epubcfi(/6/4!/4/4/1:3)',
      'epubcfi(/6/4!/4/4/1:333)',
      'epubcfi(/6/4!/4/600/1:1)',
      'broken'
    ]) {
      saveOutline([
        start,
        {...end, 'href': invalid}
      ]);
      await expectLater(read(), throwsA(isA<AiFailure>()));
    }
  });

  test(
      'EPUB reads between distinct anchors across linear files, including both partial ends',
      () async {
    await splitEpub();
    const first = 'epubcfi(/6/2!/4/4)';
    const second = 'epubcfi(/6/8!/4/4)';
    const expected = '甲开始\n中间小标题\n连续🌊正文\n甲末尾';
    for (final cfi in [
      first,
      'epubcfi(/6/4[s2]!/4/4/1:1)',
      'epubcfi(/6/8!/4/2/1:1)',
    ]) {
      final tools = grant({'current_chapter_content', 'current_book_toc'},
          format: 'epub', cfi: cfi);
      final tree = await tools['current_book_toc']!.invoke({});
      expect(tree['currentLocation'], {'title': '同名章', 'href': first});
      final tool = tools['read_chapter']!;
      final head = await tool.invoke({'maxCharacters': 5});
      final tail = await tool.invoke({'offset': head['nextOffset']});
      expect(head['content'] + tail['content'], expected);
      expect(tail['complete'], true);
      expect(tail['href'], first);
      expect(tail['firstSpine'], 1);
      expect(tail['lastSpine'], 4);
      await expectLater(tool.invoke({'href': second}), throwsFormatException);
    }
    final preface = grant({'current_chapter_content'},
        format: 'epub', cfi: 'epubcfi(/6/2!/4/2/1:1)')['read_chapter']!;
    expect((await preface.invoke({}))['content'], '章外序言');
    final footnote = grant({'current_chapter_content'},
        format: 'epub', cfi: 'epubcfi(/6/6!/4/2/1:1)')['read_chapter']!;
    expect((await footnote.invoke({}))['content'], '独立脚注不能混入');
    final lookup =
        grant({'chapter_content_by_href'}, format: 'epub')['read_chapter']!;
    expect((await lookup.invoke({'href': first}))['content'], expected);
    final finalChapter = await lookup.invoke({'href': second});
    expect(finalChapter['content'], '乙开始\n乙中段\n乙末尾');
    expect(finalChapter['lastSpine'], 5);
    final last = grant({'current_chapter_content'},
        format: 'epub', cfi: 'epubcfi(/6/10!/4/2/1:1)')['read_chapter']!;
    expect(await last.invoke({}), finalChapter);
  });

  test(
      'no EPUB navigation keeps a local fallback and missing chapter resources never count as complete',
      () async {
    await splitEpub(toc: false);
    final local = grant({'current_chapter_content'},
        format: 'epub', cfi: 'epubcfi(/6/4!/4/4/1:1)')['read_chapter']!;
    expect((await local.invoke({}))['content'], '中间小标题\n连续🌊正文');
    await splitEpub(missing: true);
    final broken =
        grant({'chapter_content_by_href'}, format: 'epub')['read_chapter']!;
    await expectLater(
        broken.invoke({'href': 'epubcfi(/6/2!/4/4)'}),
        throwsA(isA<AiFailure>()
            .having((e) => e.code, 'code', 'tool_data_unavailable')));
  });

  test(
      'a large EPUB target retains both its own text and the preceding boundary',
      () async {
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="package.opf"/></rootfiles></container>',
      'package.opf':
          '<package><metadata/><manifest><item id="nav" href="toc.xhtml" properties="nav"/><item id="a" href="a.xhtml"/><item id="b" href="b.xhtml"/></manifest><spine><itemref idref="a"/><itemref idref="b"/></spine></package>',
      'toc.xhtml':
          '<html><body><nav><ol><li><a href="a.xhtml">可读章</a></li><li><a href="b.xhtml">异常章</a></li></ol></nav></body></html>',
      'a.xhtml': '<html><body><p>可核实的本节</p></body></html>',
      'b.xhtml': '<html><body><p>${' ' * (8 << 20)}末章尾句</p></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await replaceCurrent(
        Uint8List.fromList(ZipEncoder().encode(archive)), 'epub');
    final reader =
        grant({'chapter_content_by_href'}, format: 'epub')['read_chapter']!;
    final result = await reader.invoke({'href': 'epubcfi(/6/2!/4)'});
    expect(result['content'], '可核实的本节');
    expect(result['complete'], true);
    expect(
        (await reader.invoke({'href': 'epubcfi(/6/4!/4)'}))['content'], '末章尾句');
  });

  test(
      'PDF legacy page reads and full chapter ranges stay separate, including page gaps',
      () async {
    await replaceCurrent(
        pdfFixture(
            pages: 25,
            pageContent: (page) =>
                page == 5 ? '' : 'BT /A 24 Tf 30 560 Td (Page $page) Tj ET'),
        'pdf');
    final tools = grant({'current_book_toc', 'current_chapter_content'},
        cfi: 'epubcfi(/6/44)', format: 'pdf');
    final toc = await tools['current_book_toc']!.invoke({});
    expect(toc['totalPages'], 25);
    expect(toc['toc'].single['firstPage'], 2);
    expect(toc['toc'].single['lastPage'], 25);
    final reader = tools['read_chapter']!;
    expect((await reader.invoke({}))['content'], 'Page 22');
    final start = await reader.invoke({'chapter': true, 'maxCharacters': 21});
    expect(start['firstPage'], 2);
    expect(start['lastPage'], 25);
    expect(start['nextOffset'], 21);
    final end = await reader.invoke({'chapter': true, 'offset': 21});
    expect(
        start['content'] + end['content'],
        [
          for (var i = 2; i <= 25; i++)
            if (i != 5) 'Page $i'
        ].join('\n'));
    expect(end['unreadablePages'], [5]);
    final receipt = toolReceipt('read_chapter', 'success', end);
    expect(receipt['firstPage'], 2);
    expect(receipt['lastPage'], 25);
    expect(receipt['unreadablePages'], [5]);
    expect(receipt['textComplete'], true);
    expect(messageToolReceipts({'type': 'ai'}, [receipt], allowLegacy: false),
        [receipt]);
    expect(end['complete'], false);
    expect(end['textComplete'], true);
    expect(end['pageRanges'].last['page'], 25);
    expect(end['pageRanges'].last['end'], end['characters']);
    await expectLater(
        reader.invoke({'chapterId': 'pdf_toc_0'}), throwsFormatException);
    final explicit = grant({'chapter_content_by_href'},
        format: 'pdf', cfi: null)['read_chapter']!;
    expect(explicit.schema['properties']['page'], isNot(contains('maximum')));
    final selected = await explicit.invoke({'chapterId': 'pdf_toc_0'});
    expect(selected['content'], start['content'] + end['content']);
    expect(selected['title'], 'Chinese');
    for (final args in [
      {'chapterId': 'pdf_toc_1'},
      {'chapter': true},
      {'page': 26},
      {'page': 1000001},
      {'chapterId': 'pdf_toc_0', 'page': 1}
    ]) {
      await expectLater(explicit.invoke(args), throwsFormatException);
    }
    final before = grant({'current_chapter_content'},
        format: 'pdf', cfi: 'epubcfi(/6/2)')['read_chapter']!;
    final page = await before.invoke({'chapter': true});
    expect(page['pageFallback'], true);
    expect(page['complete'], false);
    expect(page['content'], 'Page 1');
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'a complete PDF chapter has accurate page boundaries and uses only its own OCR layers',
      () async {
    await replaceCurrent(pdfFixture(), 'pdf');
    final md5 = app.db.getBook('one')!.record.fileMd5!;
    app.db.db.execute(
        "INSERT INTO pdf_ocr_work(book_key,file_sha256,revision,text_revision) VALUES ('one',?,'done','test-rev')",
        [sha]);
    for (final (page, text) in [(1, '其他篇章'), (2, '章首🌊'), (3, '章末')]) {
      app.db.db.execute('''
        INSERT INTO pdf_ocr_pages(book_key,file_sha256,page,revision,partial,data_json)
        VALUES ('one',?,?,'test',0,?)
      ''', [
        sha,
        page,
        jsonEncode({
          'lines': [
            {'text': text}
          ]
        })
      ]);
    }
    final layer = PdfReadingText.read(app.db, 'one', sha, md5,
        pageRange: (first: 2, last: 3));
    expect(layer.machine, {2: '章首🌊', 3: '章末'});
    final read = grant({'chapter_content_by_href'},
        format: 'pdf', cfi: null)['read_chapter']!;
    final result = await read.invoke({'chapterId': 'pdf_toc_0'});
    expect(result['content'], '章首🌊\n章末');
    expect(result['pageRanges'], [
      {'page': 2, 'start': 0, 'end': 3},
      {'page': 3, 'start': 4, 'end': 6}
    ]);
    expect(result['complete'], true);
    expect(result['textComplete'], true);
    expect(result.containsKey('unreadablePages'), false);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'PDF bookmarks sharing a page and a missing outline disclose uncertain boundaries',
      () async {
    for (final empty in [true, false]) {
      await replaceCurrent(_outlinePdf(empty: empty), 'pdf');
      final md5 = app.db.getBook('one')!.record.fileMd5!;
      await app.db.writeTxn(() {
        final revision = app.db.nextServerHlc(nodeId: 'test');
        final item = ThoughtVersions.initial(
            revision,
            jsonEncode({
              'lines': [
                {
                  'text': '校对文字🌊',
                  'box': [0.0, 0.0, 1.0, 1.0]
                }
              ],
            }));
        app.db.putReadingDataRecordsInTxn(
            kind: 'corrections',
            incomingRecords: {
              '${PdfCorrections.bookId(md5)}/1': item.toJson(),
            },
            sourceDevice: 'test');
      });
      final tools = grant({
        'current_book_toc',
        'current_chapter_content',
        'chapter_content_by_href'
      }, format: 'pdf', cfi: 'epubcfi(/6/2)');
      final toc = await tools['current_book_toc']!.invoke({});
      final read = tools['read_chapter']!;
      final page = await read.invoke({'chapter': true});
      expect(page['content'], '校对文字🌊');
      expect(page['complete'], false);
      expect(page['textComplete'], true);
      expect(page['firstPage'], 1);
      expect(page['lastPage'], 1);
      if (empty) {
        expect(page['pageFallback'], true);
        expect(page['notice'], contains('Only the current physical page'));
      } else {
        expect(toc['toc'].first['children'].first['sharedPage'], true);
        expect(page['sharedPage'], true);
        expect(toc['currentLocation']['sharedPage'], true);
        expect(
            toolReceipt('read_chapter', 'success', page)['sharedPage'], true);
        expect(page['bookmarkTitles'], ['同名', '同名']);
        expect(page['notice'], contains('cannot be separated reliably'));
        expect((await read.invoke({'chapterId': 'pdf_toc_1'}))['content'],
            '校对文字🌊');
        await expectLater(
            read.invoke({'chapterId': 'pdf_toc_0'}), throwsFormatException);
      }
    }
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('large EPUB keeps the last TOC entry, current chapter and exact CFI',
      () async {
    final imageMiB =
        int.parse(Platform.environment['ANX_SEARCH_EPUB_MIB'] ?? '129');
    final source = File('${dir.path}/large.epub');
    writeLargeEpub(source, imageMiB: imageMiB);
    final blob = await app.blobStore.putStream(source.openRead(),
        kind: 'book', originalFileName: 'large.epub');
    await source.delete();
    expect(blob.sizeBytes, greaterThan(128 << 20));
    app.db.registerBlob(blob);
    sha = blob.sha256;
    path = app.blobStore.absolutePath(blob.relPath);
    app.db.db.execute(
        "UPDATE books SET file_md5=?, file_sha256=? WHERE book_key='one'",
        [blob.md5, sha]);

    const href = 'epubcfi(/6/6406!/4/2)';
    const cfi = 'epubcfi(/6/6406!/4/6,/1:4,/1:8)';
    final watch = Stopwatch()..start();
    expect(
        await locateEpubQuote(path,
            spineIndex: largeEpubChapters - 1,
            href: 'OPS/ch 3203.xhtml',
            text: '末章潮声',
            occurrence: 0,
            totalOccurrences: 1),
        cfi);
    final nav = grant({'current_book_toc'}, cfi: cfi);
    expect(nav.containsKey('read_chapter'), isFalse);
    final outline = await nav['current_book_toc']!
        .invoke({'offset': largeEpubChapters - 1});
    expect(outline['totalEntries'], largeEpubChapters);
    expect(outline['toc'].single['href'], href);
    expect(outline.toString(), isNot(contains('末章潮声')));
    expect(outline['currentLocation'], {'href': href, 'title': '第3203章'});
    final current =
        grant({'current_chapter_content'}, cfi: cfi)['read_chapter']!;
    final result = await current.invoke({});
    expect(result['href'], href);
    expect(result['content'], contains('海面上，末章潮声响起。'));
    expect(result['content'], isNot(contains('第3202章')));
    await expectLater(current.invoke({'href': href}), throwsFormatException);
    final byHref = grant({'chapter_content_by_href'})['read_chapter']!;
    expect(await byHref.invoke({'href': href}), result);
    expect(app.fts.getStatus()['indexedBooks'], 0);
    print('EPUB ${blob.sizeBytes} bytes, ${outline['totalEntries']} entries, '
        'last: ${result['title']}, CFI: $cfi, ${watch.elapsedMilliseconds} ms');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('targeted EPUB reads and quote locators accept large metadata or XHTML',
      () async {
    for (final large in ['META-INF/container.xml', 'main.opf', 'part.xhtml']) {
      final archive = Archive();
      for (final item in {
        'META-INF/container.xml':
            '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>',
        'main.opf':
            '<package><metadata/><manifest><item id="c" href="part.xhtml"/></manifest><spine><itemref idref="c"/></spine></package>',
        'part.xhtml': '<html><body><p>正文</p></body></html>',
      }.entries) {
        final padding = large == item.key ? ' ' * (8 << 20) : '';
        archive.addFile(ArchiveFile.string(item.key, item.value + padding));
      }
      await replaceCurrent(
          Uint8List.fromList(ZipEncoder().encode(archive)), 'epub');
      final read = grant({'current_chapter_content'},
          cfi: 'epubcfi(/6/2!/4)')['read_chapter']!;
      expect((await read.invoke({}))['content'], '正文', reason: large);
      expect(
          await locateEpubQuote(path,
              spineIndex: 0,
              href: 'part.xhtml',
              text: '正文',
              occurrence: 0,
              totalOccurrences: 1),
          startsWith('epubcfi(/6/2!'),
          reason: large);
    }
  });

  Future<void> epubWithOutline(
      {String? nav, String? ncx, String first = '首段正文'}) async {
    final archive = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="Book/main.opf"/></rootfiles></container>',
      'Book/main.opf': '''
        <package><metadata/><manifest>
          <item id="a" href="a.xhtml" media-type="application/xhtml+xml"/>
          <item id="b" href="b.xhtml" media-type="application/xhtml+xml"/>
          <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
          <item id="nav" href="nav/index.xhtml" properties="nav"/>
        </manifest><spine toc="ncx"><itemref idref="a"/><itemref idref="b"/></spine></package>''',
      if (nav != null)
        'Book/nav/index.xhtml': '''
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="page-list"><ol><li><a href="../b.xhtml">非目录页码</a></li></ol></nav>
          <nav epub:type="toc"><ol>$nav</ol></nav>
        </body></html>''',
      if (ncx != null) 'Book/toc.ncx': '<ncx><navMap>$ncx</navMap></ncx>',
      'Book/a.xhtml':
          '<html><body><p id="one">$first</p><p id="二">第二段正文</p><p id="empty">无标题正文</p></body></html>',
      'Book/b.xhtml': '<html><body><img src="local.jpg"/></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await replaceCurrent(
        Uint8List.fromList(ZipEncoder().encode(archive)), 'epub');
  }

  test(
      'a deep navigation entry preserves a long locator and the end of a large chapter',
      () async {
    const depth = 45;
    final label = '${'题' * 550}章尾';
    final prefix = '甲' * 2800000;
    await epubWithOutline(
        nav:
            '${' ' * (8 << 20)}${'<li><span>卷</span><ol>' * (depth - 1)}<li><a href="../a.xhtml#deep">$label</a></li>${'</ol></li>' * (depth - 1)}<li><a href="../a.xhtml#二">下章</a></li>',
        first:
            '${'<span>' * 260}<span id="deep">${prefix}末字</span>${'</span>' * 260}');
    final tools =
        grant({'current_book_toc', 'chapter_content_by_href'}, format: 'epub');
    final toc = await tools['current_book_toc']!
        .invoke({'offset': depth - 1, 'limit': 1});
    final row = toc['toc'].single;
    expect(row['level'], depth);
    expect(row['title'], label);
    expect(row['href'].length, greaterThan(512));
    final last = await tools['read_chapter']!
        .invoke({'href': row['href'], 'offset': prefix.length});
    expect(last['content'], '末字');
    expect(last['hasMore'], isFalse);
    expect(last['complete'], isFalse);
    expect(last['resumeOffset'], 0);
  });

  test('a longer explicit prefix can include the end of one EPUB section',
      () async {
    await epubWithOutline(
        nav:
            '<li><a href="../a.xhtml#one">起始</a></li><li><a href="../a.xhtml#二">第二段</a></li>',
        first: '${'正文' * 7000}尾句');
    final reader =
        grant({'chapter_content_by_href'}, format: 'epub')['read_chapter']!;
    expect(reader.schema['required'], ['href']);
    expect(reader.schema['properties'], isNot(contains('page')));
    const args = {'href': 'epubcfi(/6/2!/4/2)'};
    final preview = await reader.invoke(args);
    expect(preview['truncated'], isTrue);
    expect(preview['content'].length, 12000);
    final full = await reader.invoke({...args, 'maxCharacters': 20000});
    expect(full['truncated'], isFalse);
    expect(full['content'], endsWith('尾句'));
    expect(full['content'], isNot(contains('第二段正文')));
  });

  test('a chapter cursor preserves Unicode, real text and holes in coverage',
      () async {
    final text = '${'风' * 599}💡${'昼' * 12001}🌊尾';
    await epubWithOutline(
        nav:
            '<li><a href="../a.xhtml#one">同名</a></li><li><a href="../a.xhtml#二">同名</a></li>',
        first: text);
    final tool =
        grant({'chapter_content_by_href'}, format: 'epub')['read_chapter']!;
    const href = 'epubcfi(/6/2!/4/2)';
    Future<Json> read(int start, int count) => tool.invoke({
          'href': href,
          'offset': start,
          'maxCharacters': count,
        });
    final tail = await read(601, 20000);
    expect(tail['hasMore'], false);
    expect(tail['complete'], false);
    expect(tail['resumeOffset'], 0);
    expect(tail['content'], endsWith('🌊尾'));
    final head = await read(0, 600);
    expect(head['content'], endsWith('💡'));
    expect(head['totalCharacters'], text.runes.length);
    expect(head['characters'], 600);
    expect(toolReceipt('read_chapter', 'success', head)['characters'], 600);
    expect(head['nextOffset'], 600);
    expect(head['resumeOffset'], 600);
    expect((await read(400, 200))['complete'], false);
    final gap = await read(head['nextOffset'], 1);
    expect(gap['complete'], true);
    expect(gap['resumeOffset'], isNull);
    expect(head['content'] + gap['content'] + tail['content'], text);
    await expectLater(read(-1, 1), throwsFormatException);
    await expectLater(
        read(text.runes.length + 1, 1), throwsA(isA<ToolInputError>()));
    final current =
        grant({'current_chapter_content'}, cfi: href)['read_chapter']!;
    final preview = await current.invoke({});
    expect(preview['nextOffset'], 12000);
    final end = await current.invoke({'offset': preview['nextOffset']});
    expect(preview['content'] + end['content'], text);
    expect(end['complete'], true);
    await expectLater(
        current.invoke({'offset': 1, 'href': href}), throwsFormatException);
  });

  test(
      'a large outline keeps same-name entries and late titles after 10000 nodes',
      () async {
    final title = '${'长' * 500}🌊尾';
    await epubWithOutline(
        nav: '<li><a href="../a.xhtml#one">同名</a></li>' * 10000 +
            '<li><a href="../a.xhtml#二">$title</a></li>');
    final tool = grant({'current_book_toc'}, cfi: null)['current_book_toc']!;
    final page = await tool.invoke({'limit': 1, 'offset': 9999});
    expect(page['nextOffset'], 10000);
    expect(page['complete'], false);
    final last = await tool.invoke({'offset': page['nextOffset']});
    expect(last['totalEntries'], 10001);
    expect(last['hasMore'], false);
    expect(last['toc'].single['title'], title);
    expect(last['toc'].single['id'], '10000');
    expect(last['toc'].single['href'], 'epubcfi(/6/2!/4/4)');
    expect(last.toString(), isNot(contains('第二段正文')));
  });

  test('quote matching does not join text across TOC anchors', () async {
    Future<String?> locate() => locateEpubQuote(path,
        spineIndex: 0,
        href: 'Book/a.xhtml',
        text: '正文 第二段',
        occurrence: 0,
        totalOccurrences: 1);
    await epubWithOutline();
    expect(await locate(), 'epubcfi(/6/2!/4,/2/1:2,/4/1:3)');
    await epubWithOutline(
        nav: '<li><a href="../a.xhtml#one">一</a></li>'
            '<li><a href="../a.xhtml#二">二</a></li>');
    expect(await locate(), isNull);
  });

  test(
      'EPUB3 preserves groups, blank titles, duplicate labels, duplicate targets and image-only sections',
      () async {
    await epubWithOutline(
        nav: '''
      <li><span>上卷</span><ol>
        <li><a href="../a.xhtml#one">同名</a><ol>
          <li><a href="../a.xhtml#%E4%BA%8C">同名</a></li>
          <li><a href="../a.xhtml#empty"></a></li>
        </ol></li>
        <li><a href="../a.xhtml#one" title="回到开头"></a></li>
        <li><a href="https://invalid.invalid/a.xhtml">站外链接</a></li>
        <li><a href="../a.xhtml#absent">未解析位置</a></li>
      </ol></li>
      <li><a href="../b.xhtml">插图</a></li>''',
        ncx:
            '<navPoint><navLabel><text>旧目录</text></navLabel><content src="b.xhtml"/></navPoint>');
    final tools = grant({'current_book_toc'}, cfi: 'epubcfi(/6/2[a]!/4/4/1:1)');
    expect(tools.keys, ['current_book_toc']);
    final toc = tools['current_book_toc']!;
    final result = await toc.invoke({});
    expect(result['totalEntries'], 8);
    final tree = result['toc'] as List;
    expect(tree, hasLength(2));
    expect(tree.first['href'], '');
    expect(tree.first['title'], '上卷');
    expect(tree.first['level'], 1);
    expect(tree.last['level'], 1);
    expect(tree.last['title'], '插图');
    expect(tree.last['href'], 'epubcfi(/6/4!/4)');
    expect(tree.last['formattedPercentage'], isNot('0.00%'));
    final nodes = tree.first['children'] as List;
    expect(nodes, hasLength(4));
    final first = nodes.first,
        second = first['children'].first,
        untitled = first['children'].last;
    expect(first['title'], '同名');
    expect(second['title'], '同名');
    expect(second['level'], 3);
    expect(second['parentId'], first['id']);
    expect(second['href'], 'epubcfi(/6/2!/4/4)');
    expect(untitled['title'], '');
    expect(untitled['href'], 'epubcfi(/6/2!/4/6)');
    expect(nodes[1]['href'], first['href']);
    expect(nodes[1]['id'], isNot(first['id']));
    expect(nodes[1]['title'], '回到开头');
    expect(nodes[2]['href'], '');
    expect(nodes[3]['href'], '');
    for (final hidden in ['正文', 'invalid.invalid', '非目录页码', '旧目录', path]) {
      expect(result.toString(), isNot(contains(hidden)));
    }
    expect(result['currentLocation']['href'], second['href']);
    final firstPage = await toc.invoke({'limit': 2});
    expect(firstPage['toc'].single['children'].single['children'], isEmpty);
    expect(firstPage['nextOffset'], 2);
    final next = await toc.invoke({'limit': 2, 'offset': 2});
    expect(next['toc'], [second, untitled]);
    expect(next['nextOffset'], 4);
    await expectLater(toc.invoke({'bookKey': 'two'}), throwsFormatException);
    final chapter = grant({'chapter_content_by_href'})['read_chapter']!;
    for (final (node, text) in [
      (first, '首段正文'),
      (second, '第二段正文'),
      (untitled, '无标题正文')
    ]) {
      expect((await chapter.invoke({'href': node['href']}))['content'], text);
    }
    for (final node in [tree.first, nodes[2], tree.last]) {
      await expectLater(
          chapter.invoke({'href': node['href']}), throwsFormatException);
    }
    app.db.db.execute("UPDATE books SET is_deleted=1 WHERE book_key='one'");
    await expectLater(toc.invoke({}), throwsFormatException);
  });

  test('EPUB2 NCX nesting, same names and no publisher TOC fallback', () async {
    await epubWithOutline(ncx: '''
      <navPoint><navLabel><text>卷</text></navLabel>
        <navPoint><navLabel><text>同名</text></navLabel><content src="a.xhtml#one"/></navPoint>
        <navPoint><navLabel><text>同名</text></navLabel><content src="a.xhtml#二"/></navPoint>
      </navPoint>''');
    final outline =
        await grant({'current_book_toc'}, cfi: null)['current_book_toc']!
            .invoke({});
    final tree = outline['toc'].single;
    expect(tree['title'], '卷');
    expect(tree['href'], '');
    expect(tree['children'], hasLength(2));
    expect(tree['children'].last['href'], 'epubcfi(/6/2!/4/4)');
    expect(outline.containsKey('currentLocation'), isFalse);
    await epubWithOutline();
    final fallback =
        await grant({'current_book_toc'}, cfi: null)['current_book_toc']!
            .invoke({});
    expect(fallback['source'], 'inferred headings');
    expect(fallback['toc'].single['href'], 'epubcfi(/6/2!/4)');
    expect(fallback.toString(), isNot(contains('首段正文')));
  });

  test('a stale position cannot select a group or hide the outline', () async {
    await epubWithOutline(
        nav:
            '<li><span>卷</span><ol><li><a href="../a.xhtml#one">开头</a></li></ol></li>');
    for (final cfi in [
      '[unknown]',
      'epubcfi(/6/6!/4/4)',
      'epubcfi(/6/2!/4/999/1:0)'
    ]) {
      final result =
          await grant({'current_book_toc'}, cfi: cfi)['current_book_toc']!
              .invoke({});
      expect(result['totalEntries'], 2);
      expect(result.containsKey('currentLocation'), isFalse);
    }
    await epubWithOutline(
        nav: '${'<li><span>层</span><ol>' * 33}${'</ol></li>' * 33}');
    final leaf = await grant({'current_book_toc'})['current_book_toc']!
        .invoke({'offset': 32, 'limit': 1});
    expect(leaf['totalEntries'], 33);
    expect(leaf['toc'].single['level'], 33);
    expect(leaf['toc'].single['parentId'], '31');
    expect(leaf['toc'].single['href'], isEmpty);
  });

  test('a large subtree preserves full titles and pages across a parent',
      () async {
    final title = '图' * 179 + '😀' * 90 + '末尾';
    await epubWithOutline(
        nav:
            '<li><span>总卷</span><ol>${'<li><a href="../a.xhtml#one">$title</a></li>' * 80}</ol></li>');
    final tool = grant({'current_book_toc'},
        cfi: 'epubcfi(/6/2!/4/2)')['current_book_toc']!;
    final first = await tool.invoke({'limit': 67});
    expect(first['totalEntries'], 81);
    expect(first['returned'], 67);
    expect(first['hasMore'], isTrue);
    expect(first['nextOffset'], 67);
    expect(first['toc'].single['children'], hasLength(66));
    expect(first['toc'].single['children'].first['title'], title);
    expect(first['currentLocation']['title'], title);
    final next = await tool.invoke({'offset': first['nextOffset']});
    expect(next['toc'].first['id'], '67');
    expect(next['toc'].first['parentId'], '0');
    expect(next['toc'].last['title'], title);
    expect(next['returned'], 14);
    expect(next['hasMore'], isFalse);
    expect(next, isNot(contains('nextOffset')));
  });

  test('PDF bookmark and current location have the same complete long title',
      () async {
    final title = '名' * 280 + '末尾';
    final encoded =
        title.codeUnits.map((n) => n.toRadixString(16).padLeft(4, '0')).join();
    await replaceCurrent(_outlinePdf(second: '<FEFF$encoded>'), 'pdf');
    final toc = grant({'current_book_toc'},
        format: 'pdf', cfi: 'epubcfi(/6/4)')['current_book_toc']!;
    final result = await toc.invoke({'offset': 2, 'limit': 1});
    expect(result['toc'].single['title'], title);
    expect(result['currentLocation']['title'], title);
    expect(result['nextOffset'], 3);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('parallel PDF page requests keep every result after a blank page',
      () async {
    await replaceCurrent(
        pdfFixture(
            pages: 13,
            pageContent: (page) =>
                page == 4 ? '' : 'BT /A 24 Tf 30 560 Td (Page $page) Tj ET'),
        'pdf');
    final read =
        grant({'chapter_content_by_href'}, format: 'pdf')['read_chapter']!;
    final results = await Future.wait([
      for (int page = 1; page <= 13; page++)
        () async {
          if (page == 4) {
            await expectLater(
                read.invoke({'page': page}),
                throwsA(isA<AiFailure>()
                    .having((e) => e.code, 'code', 'tool_data_unavailable')));
            return null;
          }
          return read.invoke({'page': page});
        }(),
    ]);
    for (final (i, result) in results.indexed) {
      if (i == 3) {
        expect(result, isNull);
      } else {
        expect(result!['page'], i + 1);
        expect(result['content'], 'Page ${i + 1}');
      }
    }
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'a corrected PDF page cannot inherit coverage from a previous text layer',
      () async {
    await replaceCurrent(pdfFixture(), 'pdf');
    final tool = grant({'current_chapter_content'},
        format: 'pdf', cfi: 'epubcfi(/6/4)')['read_chapter']!;
    final old = await tool.invoke({'maxCharacters': 2});
    expect(old['complete'], false);
    final md5 = app.db.getBook('one')!.record.fileMd5!;
    final corrected = '${'🌊' * 12001}尾';
    await app.db.writeTxn(() {
      final revision = app.db.nextServerHlc(nodeId: 'test');
      final item = ThoughtVersions.initial(
          revision,
          jsonEncode({
            'lines': [
              {
                'text': corrected,
                'box': [0.0, 0.0, 1.0, 1.0]
              }
            ],
          }));
      app.db.putReadingDataRecordsInTxn(
          kind: 'corrections',
          incomingRecords: {
            '${PdfCorrections.bookId(md5)}/2': item.toJson(),
          },
          sourceDevice: 'test');
    });
    final tail = await tool.invoke({'offset': old['nextOffset']});
    expect(tail['totalCharacters'], 12002);
    expect(tail['content'], endsWith('尾'));
    expect(tail['complete'], false);
    expect(tail['resumeOffset'], 0);
    final head = await tool.invoke({'maxCharacters': 2});
    expect(head['complete'], true);
    expect(head['content'] + tail['content'], corrected);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils and poppler-data');

  test('a denied in-flight prefix leaves an actual gap for a subsequent read',
      () async {
    final grants = {'current_chapter_content'};
    final tool = grant(grants)['read_chapter']!;
    final denied = tool.invoke({'maxCharacters': 2});
    grants.clear();
    await expectLater(denied,
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
    grants.add('current_chapter_content');
    final tail = await tool.invoke({'offset': 2});
    expect(tail['complete'], false);
    expect(tail['resumeOffset'], 0);
    expect((await tool.invoke({'maxCharacters': 2}))['complete'], true);
  });

  test('queued PDF reads recheck their own grant before parsing', () async {
    await replaceCurrent(pdfFixture(), 'pdf');
    final grants = {'chapter_content_by_href', 'current_chapter_content'};
    final read =
        grant(grants, format: 'pdf', cfi: 'epubcfi(/6/4)')['read_chapter']!;
    final current = read.invoke({});
    final queued = expectLater(read.invoke({'page': 1}),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
    final another = read.invoke({});
    grants.remove('chapter_content_by_href');
    await queued;
    expect((await current)['page'], 2);
    expect((await another)['page'], 2);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils and poppler-data');

  test('the last native PDF bookmark after 10000 entries stays addressable',
      () async {
    await replaceCurrent(_outlinePdf(siblings: 10001), 'pdf');
    final toc = grant({'current_book_toc'}, cfi: null)['current_book_toc']!;
    final result = await toc.invoke({'offset': 10000, 'limit': 1});
    expect(result['totalEntries'], 10001);
    expect(result['toc'].single['title'], 'Bookmark 10001');
    expect(result['toc'].single['href'], 'epubcfi(/6/4)');
    expect(result['hasMore'], false);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('large PDF metadata and streamed outline preserve the final title',
      () async {
    final prefix = '&<> ' + 'x' * 1800;
    await replaceCurrent(
        _outlinePdf(
            siblings: 2500, prefix: prefix, metadata: 'z' * (300 << 10)),
        'pdf');
    final toc = grant({'current_book_toc'}, cfi: null)['current_book_toc']!;
    final result = await toc.invoke({'offset': 2499, 'limit': 1});
    expect(result['totalEntries'], 2500);
    expect(result['toc'].single['title'], '${prefix}Bookmark 2500');
    expect(result['toc'].single['href'], 'epubcfi(/6/4)');
    expect(result['hasMore'], false);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('PDF bookmarks deeper than 32 levels retain page and depth', () async {
    await replaceCurrent(_outlinePdf(depth: 45), 'pdf');
    final toc = grant({'current_book_toc'}, cfi: null)['current_book_toc']!;
    final result = await toc.invoke({'offset': 44, 'limit': 1});
    expect(result['totalEntries'], 45);
    expect(result['toc'].single['title'], 'Bookmark 45');
    expect(result['toc'].single['level'], 44);
    expect(result['toc'].single['href'], 'epubcfi(/6/4)');
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('parallel PDF outline pages share a single pending extraction',
      () async {
    await replaceCurrent(_outlinePdf(), 'pdf');
    final tools = grant({'current_book_toc', 'chapter_content_by_href'},
        format: 'pdf', cfi: 'epubcfi(/6/2)');
    expect(tools['read_chapter']!.schema['properties'], contains('page'));
    final toc = tools['current_book_toc']!;
    final results = await Future.wait([
      for (int i = 0; i < 12; i++) toc.invoke({'offset': i % 4, 'limit': 1}),
    ]);
    for (final (i, result) in results.indexed) {
      expect(result['toc'].single['id'], 'pdf_toc_${i % 4}');
      expect(result['returned'], 1);
      expect(result['hasMore'], i % 4 < 3);
    }
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'PDF uses native bookmarks, including blank pages and an untargeted group, no text or OCR',
      () async {
    await replaceCurrent(_outlinePdf(), 'pdf');
    final toc =
        grant({'current_book_toc'}, cfi: 'epubcfi(/6/4)')['current_book_toc']!;
    final db = app.db.db;
    final changes = db.select('SELECT total_changes() n').single['n'];
    final result = await toc.invoke({});
    expect(result['totalEntries'], 4);
    final tree = result['toc'] as List;
    expect(tree, hasLength(2));
    expect(tree.first['href'], '');
    expect(tree.first['id'], 'pdf_toc_0');
    expect(tree.first['level'], 0);
    final first = tree.first['children'].first,
        second = tree.first['children'].last;
    expect(first['level'], 1);
    expect(first['title'], '同名');
    expect(first['href'], 'epubcfi(/6/2)');
    expect(second['title'], '');
    expect(second['href'], 'epubcfi(/6/4)');
    expect(second['formattedPercentage'], '50.00%');
    expect(tree.last['title'], '同名');
    expect(tree.last['id'], 'pdf_toc_3');
    expect(result['currentLocation'],
        {'href': 'epubcfi(/6/4)', 'title': 'Page 2', 'percentage': 1.0});
    expect(db.select('SELECT total_changes() n').single['n'], changes);
    expect(app.fts.getStatus()['indexedBooks'], 0);
    await replaceCurrent(_outlinePdf(empty: true), 'pdf');
    await expectLater(toc.invoke({}), throwsFormatException);
    final none = await grant({'current_book_toc'},
            cfi: 'epubcfi(/6/2)')['current_book_toc']!
        .invoke({});
    expect(none['toc'], isEmpty);
    expect(none['currentLocation']['title'], 'Page 1');
    expect(none['currentLocation']['percentage'], 0.5);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'a zero-width PDF bookmark falls back to the page, preserving visible titles',
      () async {
    // Poppler 26 represents an empty title as U+200B. Keep meaningful
    // word boundaries inside nonempty titles.
    await replaceCurrent(_outlinePdf(second: '<FEFF200B>'), 'pdf');
    final toc =
        grant({'current_book_toc'}, cfi: 'epubcfi(/6/4)')['current_book_toc']!;
    final result = await toc.invoke({});
    expect(result['toc'].first['children'].last['title'], '');
    expect(result['currentLocation']['title'], 'Page 2');

    await replaceCurrent(_outlinePdf(second: '<FEFF540C200B540D>'), 'pdf');
    final next = await grant({'current_book_toc'},
            cfi: 'epubcfi(/6/4)')['current_book_toc']!
        .invoke({});
    expect(next['toc'].first['children'].last['title'], '同\u200b名');
    expect(next['currentLocation']['title'], '同\u200b名');
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test(
      'arithmetic accepts long finite expressions and clock uses the browser offset',
      () async {
    final tools = grant({'calculator', 'current_time'});
    final calc = tools['calculator']!;
    expect((await calc.invoke({'expression': '-2^2 + (3 * 2) / .5'}))['result'],
        '8.0');
    expect((await calc.invoke({'expression': '2^3^2'}))['result'], '512.0');
    expect((await calc.invoke({'expression': '1+' * 600 + '1'}))['result'],
        '601.0');
    for (final s in ['1/0', 'sqrt(4)', '2 +', '1e9', '(-2)^0.5']) {
      await expectLater(calc.invoke({'expression': s}), throwsFormatException);
    }
    final clock = await tools['current_time']!.invoke({});
    expect(clock['offsetMinutes'], 330);
    final parsed = DateTime.parse("${clock['localIso']}Z");
    expect(parsed.difference(DateTime.parse(clock['utcIso'])).inMinutes, 330);
  });
}

bool _hasPoppler() {
  try {
    return Process.runSync('pdftotext', ['-v']).exitCode == 0;
  } on ProcessException {
    return false;
  }
}

Uint8List _outlinePdf(
    {bool empty = false,
    String second = '()',
    int siblings = 0,
    int depth = 0,
    String prefix = '',
    String? metadata}) {
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R ${empty ? "" : "/Outlines 5 0 R"} >>',
    '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 300 500] >>',
    '<< /Type /Page /Parent 2 0 R >>',
    '<< /Type /Page /Parent 2 0 R >>',
    if (depth > 0) ...[
      '<< /Type /Outlines /First 6 0 R /Last 6 0 R /Count $depth >>',
      for (var i = 1; i <= depth; i++)
        '<< /Title (Bookmark $i) /Parent ${i + 4} 0 R /Dest [4 0 R /Fit] '
            '${i < depth ? "/First ${i + 6} 0 R /Last ${i + 6} 0 R /Count ${depth - i}" : ""} >>'
    ] else if (siblings > 0) ...[
      '<< /Type /Outlines /First 6 0 R /Last ${5 + siblings} 0 R /Count $siblings >>',
      for (var i = 1; i <= siblings; i++)
        '<< /Title (${prefix}Bookmark $i) /Parent 5 0 R /Dest [4 0 R /Fit] '
            '${i > 1 ? "/Prev ${i + 4} 0 R" : ""} '
            '${i < siblings ? "/Next ${i + 6} 0 R" : ""} >>'
    ] else if (!empty) ...[
      '<< /Type /Outlines /First 6 0 R /Last 9 0 R /Count 4 >>',
      '<< /Title (Volume) /Parent 5 0 R /First 7 0 R /Last 8 0 R /Count 2 /Next 9 0 R >>',
      '<< /Title <FEFF540C540D> /Parent 6 0 R /Dest [3 0 R /Fit] /Next 8 0 R >>',
      '<< /Title $second /Parent 6 0 R /Dest [4 0 R /Fit] /Prev 7 0 R >>',
      '<< /Title <FEFF540C540D> /Parent 5 0 R /Dest [3 0 R /Fit] /Prev 6 0 R >>',
    ],
    if (metadata != null) '<< /Title ($metadata) >>',
  ];
  final pdf = StringBuffer('%PDF-1.6\n');
  final xref =
      StringBuffer('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final (i, value) in objects.indexed) {
    xref.writeln('${pdf.length.toString().padLeft(10, "0")} 00000 n ');
    pdf.writeln('${i + 1} 0 obj\n$value\nendobj');
  }
  final start = pdf.length;
  pdf.write(
      '${xref}trailer\n<< /Size ${objects.length + 1} /Root 1 0 R ${metadata == null ? "" : "/Info ${objects.length} 0 R"} >>\nstartxref\n$start\n%%EOF\n');
  return ascii.encode(pdf.toString());
}
