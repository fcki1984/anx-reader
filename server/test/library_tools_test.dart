import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/library_tools.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_cloud_server/services/tool_intent.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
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
  Map<String, ReaderTool> grant(Set<String> ids, String query,
      {String? key = 'one', String? cfi = here, void Function()? check}) {
    final tools = <String, ReaderTool>{};
    addLibraryTools(tools,
        fts: app.fts,
        grants: ids,
        readerQuery: query,
        bookKey: key,
        currentCfi: cfi,
        fileSha256: sha,
        utcOffsetMinutes: 330,
        check: check);
    return tools;
  }

  test('public product news and private notes have distinct search targets', () {
    for (final instruction in [
      '搜索小米笔记本电脑的最新消息。',
      '查一下最新筆記型電腦的消息。',
      '请搜索这款笔记软件的最新消息。',
      '搜索渡口的最新消息，再查找我的笔记。',
    ]) {
      expect(onlyPrivateLookup(instruction), isFalse, reason: instruction);
      expect(needsWebEvidence(instruction), isTrue, reason: instruction);
    }
    for (final instruction in [
      '搜索我的笔记里的最新消息。', '在筆記裡搜一下渡口。',
      '查一下我的笔记本中关于渡口的记录。',
      '查本书里关于笔记本的最新消息。',
    ]) {
      expect(onlyPrivateLookup(instruction), isTrue, reason: instruction);
      expect(needsWebEvidence(instruction), isFalse, reason: instruction);
    }
  });

  test('separate searches are requests, never override a local-only instruction', () {
    for (final instruction in [
      '这次请分别搜索 A 和 B 的最新消息。',
      '请分别联网搜索这两份标准的消息。',
      '請分別搜尋網頁查兩項標準的最新消息。',
      '请分别查询甲和乙的消息。'
    ]) {
      expect(localOnly(instruction), isFalse, reason: instruction);
    }
    for (final instruction in [
      '别搜索这条消息', '別搜尋網頁', '这部分别联网', '不要分别搜索',
      '分别搜索？不必联网，只使用本书', '分别分析。请别再查资料。',
      'Please do not search the web for the latest news.'
    ]) {
      expect(localOnly(instruction), isTrue, reason: instruction);
      expect(needsWebEvidence(instruction), isFalse, reason: instruction);
    }
  });

  test(
      'tool status and explicit operations use the question, not quoted examples',
      () {
    expect(statusOnly('你能看到哪些工具？'), isTrue);
    expect(statusOnly('列出可用工具，并帮我计算 2+3'), isFalse);
    expect(localOnly('请不要联网，查一下本书。'), isTrue);
    expect(requestsTool('create_book_note', '不要联网，请只用本书写一篇笔记。'), isTrue);
    expect(localOnly('Search online'), isFalse);
    for (final item in {
      'create_book_note': '请写一篇读书笔记',
      'bookshelf_organize': '整理书架的分组',
      'companion_catalog': '请修改自定义技能',
      'manage_chats': '为这次对话改名',
      'apply_book_tags': '合并标签',
      'personal_memory': '请记住我爱短句',
      'cleanup_rule': '请新建替换规则',
      'chapter_rule': '生成分章规则',
    }.entries) {
      expect(requestsTool(item.key, item.value), isTrue, reason: item.key);
      for (final sample in [
        '> ${item.value}',
        '不要${item.value}',
        '说明“${item.value}”的意思'
      ]) {
        expect(requestsTool(item.key, readerToolIntent(sample)), isFalse,
            reason: sample);
      }
    }
    expect(
        toolReceipt('discover_tools', 'success', {
          'added': ['calculator', 'unknown']
        })['added'],
        ['calculator']);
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
      for (final type in ['highlight', 'bookmark', 'thought:v1:user:private', 'thought:v1:ai:reply:private']) {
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
        unorderedEquals(['读者笔记','书签','读者想法','AI 回复']));
    expect((await notes.invoke({'bookKey':'two', 'kind':'thoughts'}))['total'], 1);
    expect((await notes.invoke({'bookKey':'two', 'kind':'discussion'}))['total'], 2);
    expect((await notes.invoke({'bookKey':'two', 'kind':'all'}))['total'], 4);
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
        check: () {},
        select: (query, lookup, verify) async {
          expect(await lookup('空无一物'), isEmpty);
          final results = await lookup(query);
          expect(results, isNotEmpty);
          expect(citations, hasLength(beforeSelection));
          verify();
          await File(path).rename('$path.missing');
          expect(verify, throwsA(isA<ConversationConflict>()));
          return results;
        },
        abort: Future<void>.delayed(const Duration(seconds: 1)),
        offset: 0);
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

  test('direct intent and existing discovery agree on the granted read tools',
      () async {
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
      'chapter_content_by_href'
    };
    for (final (task, name) in [
      ('按作者查书架', 'bookshelf_lookup'),
      ('这本书的进度', 'current_reading_metadata'),
      ('查看目录', 'current_book_toc'),
      ('阅读历史', 'reading_history'),
      ('计算 3*5', 'calculator'),
      ('现在几点', 'current_time'),
      ('这本书的标签', 'query_tags'),
      ('本章原文', 'read_chapter')
    ]) {
      final direct = grant(scopes, task);
      final discovered = grant(scopes, '继续');
      expect(direct.containsKey(name), isTrue, reason: task);
      expect(discovered.keys, ['discover_tools']);
      final result =
          await discovered['discover_tools']!.invoke({'query': task});
      expect(result['added'], contains(name));
      expect(discovered[name]!.schema, equals(direct[name]!.schema));
      expect(discovered.keys, unorderedEquals(direct.keys));
    }
    final denied = grant({'calculator'}, '继续');
    expect(await denied['discover_tools']!.invoke({'query': '我想修改替换规则，查书架'}),
        {'added': <String>[]});
  });
  test('discovery and combined chapter grants cannot survive revocation',
      () async {
    final scopes = {
      'current_chapter_content',
      'chapter_content_by_href',
      'current_time'
    };
    final available = grant(scopes, '你好');
    expect(
        await available['discover_tools']!
            .invoke({'query': 'chapter_content_by_href'}),
        {
          'added': ['read_chapter']
        });
    scopes.remove('chapter_content_by_href');
    await expectLater(available['read_chapter']!.invoke({'href': 'part.xhtml'}),
        throwsFormatException);
    expect((await available['read_chapter']!.invoke({}))['content'],
        contains('北风'));
    scopes.remove('current_time');
    await available['discover_tools']!.invoke({'query': '现在几点'});
    await expectLater(
        available['current_time']!.invoke({}), throwsFormatException);
  });
  test(
      'default deny; discovery exposes only granted read tools, never user data',
      () async {
    expect(grant({}, '书架 列出所有标签'), isEmpty);
    expect(grant({'current_book_toc', 'read_chapter', 'edit'}, '目录', key: null),
        isEmpty);
    final tools = grant({'tags_list', 'bookshelf_lookup'}, '你好\n> 标签和书架');
    expect(tools.keys, ['discover_tools']);
    expect(await tools['discover_tools']!.invoke({'query': '修改笔记和设置'}),
        {'added': []});
    expect(await tools['discover_tools']!.invoke({'query': '书架'}), {
      'added': ['bookshelf_lookup']
    });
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
    expect(shelf.invoke({'limit': 5000}), throwsFormatException);
    expect(app.fts.getStatus()['indexedBooks'], 0);
  });
  test(
      'dictionary and per-book assignments are independent; malformed input cannot switch scopes',
      () async {
    final dict = grant({'tags_list'}, '标签')['query_tags']!;
    final attached = grant({'books_tags_list'}, '标签')['query_tags']!;
    expect((await dict.invoke({}))['tags'], hasLength(2));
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
      'history accounts for cleared seconds and all matching days, disallows cross-book escalation',
      () async {
    ReaderTool history(String q, {String? key = 'one'}) =>
        grant({'reading_history'}, q, key: key)['reading_history']!;
    final single = history('阅读历史\n> 请给我全库历史');
    final result = await single.invoke({'limit': 1});
    expect(result['totalSeconds'], 65);
    expect(result['records'].single['seconds'], 42);
    expect(result['activeDays'], 2);
    expect(
        (await single.invoke(
            {'from': '2025-03-02', 'to': '2025-03-02'}))['totalSeconds'],
        42);
    expect(single.invoke({'scope': 'library'}), throwsFormatException);
    for (final q in [
      'Reading history of small books',
      '阅读时长\n~~~\n全库阅读统计\n~~~',
      '阅读历史“全库”'
    ]) {
      await expectLater(
          history(q).invoke({'scope': 'library'}), throwsFormatException);
    }
    expect(single.invoke({'bookKey': 'two'}), throwsFormatException);
    expect(single.invoke({'from': '2025-02-29'}), throwsFormatException);
    expect(history('阅读历史 只查本书，不需要全库').invoke({'scope': 'library'}),
        throwsFormatException);
    expect(
        (await history('全库阅读统计').invoke({'scope': 'library'}))['totalSeconds'],
        69);
    expect(history('《同名书》阅读历史', key: null).invoke({'bookKey': 'two'}),
        throwsFormatException);
    app.db.db.execute("UPDATE books SET title='海' WHERE book_key='two'");
    final compare = history('比较《同名书》和《海》的阅读时长');
    expect((await compare.invoke({'bookKey': 'two'}))['totalSeconds'], 4);
    await expectLater(
        compare.invoke({'scope': 'library'}), throwsFormatException);
  });
  test('passage receipts distinguish a skipped search from empty and selected hits',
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
          select: !delegate ? null : (term, lookup, verify) async {
            selections++;
            final hits = await lookup(term);
            verify();
            return hits.take(1).toList();
          });
      return toolReceipt('search_book', 'success', await tool.invoke({'query': query}));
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

  test(
      'read exactly current or requested chapter, check edition and revocation without changing progress',
      () async {
    final db = app.db.db;
    final changes = db.select('SELECT total_changes() n').single['n'];
    final toc = grant({'current_book_toc'}, '目录')['current_book_toc']!;
    final outline = await toc.invoke({});
    final list = outline['toc'];
    expect(list, hasLength(2));
    expect(outline['currentLocation'],
        {'href': list.first['href'], 'title': '同名'});
    expect(list.toString(), isNot(contains('北风')));
    final current =
        grant({'current_chapter_content'}, '当前章原文')['read_chapter']!;
    final other = grant({'chapter_content_by_href'}, '第二章原文')['read_chapter']!;
    final read = await current.invoke({});
    expect(read['content'], '起点\n北风和渡口');
    final detail = toolReceipt('read_chapter', 'success', read)['details'].single;
    expect(detail['bookTitle'], '同名书');
    expect(detail['chapter'], read['title']);
    expect(detail['excerpt'], '起点 北风和渡口');
    expect(detail.containsKey('locator'), isFalse);
    expect(current.invoke({'href': list.last['href']}), throwsFormatException);
    expect(other.invoke({}), throwsFormatException);
    expect(other.invoke({'href': 'unknown'}), throwsFormatException);
    expect((await other.invoke({'href': list.last['href']}))['content'],
        '终点\n雪山与渡口');
    expect(grant({'current_chapter_content'}, '当前章', cfi: null), isEmpty);
    final range = grant({'current_chapter_content'}, '当前章',
        cfi: 'epubcfi(/6/2[part]!/4/4,/2/1:0,/4/1:2)')['read_chapter']!;
    expect((await range.invoke({}))['content'], '终点\n雪山与渡口');
    for (final cfi in [
      'epubcfi(/6/2!/4/4/4/1:500)',
      'epubcfi(/6/2!/4/999/1:0)',
      'epubcfi(/6/4!/4/4/1:0)'
    ]) {
      final invalid =
          grant({'current_chapter_content'}, '当前章', cfi: cfi)['read_chapter']!;
      await expectLater(invalid.invoke({}), throwsFormatException);
    }
    final metadata =
        grant({'current_reading_metadata'}, '进度')['current_reading_metadata']!;
    expect((await metadata.invoke({}))['position'], here);
    expect(db.select('SELECT total_changes() n').single['n'], changes);
    var calls = 0;
    final revoked = grant({'current_book_toc'}, '目录', check: () {
      if (++calls == 2) throw StateError('revoked');
    });
    await expectLater(
        revoked['current_book_toc']!.invoke({}), throwsStateError);
    db.execute("UPDATE books SET file_sha256='different' WHERE book_key='one'");
    await expectLater(current.invoke({}), throwsFormatException);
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
    final list = await grant({'current_book_toc'}, '目录',
            cfi: 'epubcfi(/6/6)')['current_book_toc']!
        .invoke({});
    expect(list['toc'].single['title'], 'Chinese');
    expect(list['toc'].single['href'], 'epubcfi(/6/4)');
    expect(list['currentLocation'],
        {'href': 'epubcfi(/6/4)', 'title': 'Chinese', 'percentage': 1.0});
    final chapter = grant({'chapter_content_by_href'}, '章节')['read_chapter']!;
    final selected = await chapter.invoke({'page': 2});
    expect(selected['title'], '第 2 页');
    final detail = toolReceipt('read_chapter', 'success', selected)['details'].single;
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
    final hereOnly = grant({'current_chapter_content'}, '当前页',
        cfi: 'epubcfi(/6/4)')['read_chapter']!;
    await expectLater(hereOnly.invoke({'page': 3}), throwsFormatException);
    expect(
        (await chapter.invoke({'href': list['toc'].single['href']}))['content'],
        contains('中文检索第三节'));
    Future<Json> current(int page) => grant({'current_chapter_content'}, '当前页',
            cfi: 'epubcfi(/6/${page * 2})')['read_chapter']!
        .invoke({});
    final second = await current(2);
    expect(second['content'], contains('中文检索第三节'));
    expect(second['content'], isNot(contains('READ THIS PAGE')));
    await expectLater(current(1), throwsFormatException);
    expect(app.fts.getStatus()['indexedBooks'], 0);
  }, skip: _hasPoppler() ? false : 'Install poppler-utils and poppler-data');
  test('page arguments and original images cannot read any EPUB chapter',
      () async {
    final reader = grant({'chapter_content_by_href'}, '第一章原文')['read_chapter']!;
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
  test('continued edits require a distinct reader request on the same topic',
      () {
    const plan = '那就按照第二种方式修改吧。';
    const first = '帮我检查一下这本书的替换规则。';
    const mixed = '请列出分章规则与本书替换规则。这个替换规则如何修改？请给两种方案。';
    expect(continuedEditor(plan, [first]), 'cleanup_rule');
    expect(continuedEditor(plan, [mixed]), 'cleanup_rule');
    expect(continuedEditor('那就按第二种方案修改吧', [mixed]), 'cleanup_rule');
    expect(
        continuedEditor('就按第二种方案修改', ['第二种方案会误伤正文吗？', first]), 'cleanup_rule');
    expect(continuedEditor('第二种方案会误伤正文吗？', [first]), isNull);
    expect(continuedEditor('按第二种方案会改掉标签吗？', [first]), isNull);
    expect(requestsTool('apply_book_tags', '请给这次会话加标签'), isFalse);
    expect(requestsTool('manage_chats', '请给这次会话加标签'), isTrue);
    expect(requestsTool('apply_book_tags', '给这本书加标签'), isTrue);
    expect(continuedEditor(plan, ['第二种方案会误伤正文吗？', '我们换个话题', first]), isNull);
    expect(continuedEditor('再改成黑白', [plan, first]), 'cleanup_rule');
    expect(continuedEditor(plan, ['这本书怎么分章？']), 'chapter_rule');
    expect(continuedEditor('请重新命名', ['帮我整理会话']), 'manage_chats');
    expect(continuedEditor('就用前者', ['帮我新建一个角色']), 'companion_catalog');
    expect(continuedEditor('Use the second option', ['edit a chapter rule']),
        'chapter_rule');
    for (final current in [
      '不要按第二种方式修改',
      '只看看就好',
      '先不改',
      '有哪些工具？',
      '请修改分章规则',
      '把这个章节讲给我听',
      '“改成大写”',
      '介绍下第二种方案'
    ]) {
      expect(continuedEditor(readerToolIntent(current), [first]), isNull,
          reason: current);
    }
    for (final earlier in [
      '你能看到哪些替换规则工具？',
      '分章规则和替换规则',
      '请帮我写篇笔记',
      '继续讨论原著人物',
      '记住我爱短句',
      '「帮我改替换规则」',
      '> 请修改分章规则'
    ]) {
      expect(continuedEditor(plan, [readerToolIntent(earlier), first]), isNull,
          reason: earlier);
    }
  });
  test('only an explicit single-page image request can send the confirmed page',
      () {
    bool ask(String input) =>
        requestsPdfOriginal(readerToolIntent(input), 35, 'epubcfi(/6/70)');
    expect(ask('你刚才引用的第 35 页内容是不是识别错了？帮我看看原图。'), isTrue);
    expect(ask('请核对本页原图'), isTrue);
    expect(ask('Please check the original image on page 35.'), isTrue);
    for (final invalid in [
      '请解释原图和 OCR 文字有什么区别',
      '帮我讲讲原图的概念',
      '> 核对第35页原图',
      '“核对第35页原图”',
      '不要发第35页原图',
      '直接看原文第35页',
      '请帮我核对第1页原图',
      '核对第34到35页原图',
      '核对第1页与第35页原图',
      '核对下一页原图',
      '核对第十页原图',
      '第35页原图'
    ]) {
      expect(ask(invalid), isFalse, reason: invalid);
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
    final nav = grant({'current_book_toc'}, '目录', cfi: cfi);
    expect(nav.containsKey('read_chapter'), isFalse);
    final outline = await nav['current_book_toc']!
        .invoke({'offset': largeEpubChapters - 1});
    expect(outline['totalEntries'], largeEpubChapters);
    expect(outline['toc'].single['href'], href);
    expect(outline.toString(), isNot(contains('末章潮声')));
    expect(outline['currentLocation'], {'href': href, 'title': '第3203章'});
    final current =
        grant({'current_chapter_content'}, '当前章', cfi: cfi)['read_chapter']!;
    final result = await current.invoke({});
    expect(result['href'], href);
    expect(result['content'], contains('海面上，末章潮声响起。'));
    expect(result['content'], isNot(contains('第3202章')));
    await expectLater(current.invoke({'href': href}), throwsFormatException);
    final byHref =
        grant({'chapter_content_by_href'}, '第3203章原文')['read_chapter']!;
    expect(await byHref.invoke({'href': href}), result);
    expect(app.fts.getStatus()['indexedBooks'], 0);
    print('EPUB ${blob.sizeBytes} bytes, ${outline['totalEntries']} entries, '
        'last: ${result['title']}, CFI: $cfi, ${watch.elapsedMilliseconds} ms');
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('targeted EPUB reads bound uncompressed metadata and chapter bytes',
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
      final read = grant({'current_chapter_content'}, '当前章',
          cfi: 'epubcfi(/6/2!/4)')['read_chapter']!;
      await expectLater(read.invoke({}), throwsFormatException, reason: large);
      await expectLater(
          locateEpubQuote(path,
              spineIndex: 0,
              href: 'part.xhtml',
              text: '正文',
              occurrence: 0,
              totalOccurrences: 1),
          throwsFormatException,
          reason: large);
    }
  });

  Future<void> epubWithOutline({String? nav, String? ncx}) async {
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
          '<html><body><p id="one">首段正文</p><p id="二">第二段正文</p><p id="empty">无标题正文</p></body></html>',
      'Book/b.xhtml': '<html><body><img src="local.jpg"/></body></html>',
    }.entries) {
      archive.addFile(ArchiveFile.string(item.key, item.value));
    }
    await replaceCurrent(
        Uint8List.fromList(ZipEncoder().encode(archive)), 'epub');
  }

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
    final tools =
        grant({'current_book_toc'}, '目录', cfi: 'epubcfi(/6/2[a]!/4/4/1:1)');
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
    final chapter = grant({'chapter_content_by_href'}, '章节')['read_chapter']!;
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
        await grant({'current_book_toc'}, '目录', cfi: null)['current_book_toc']!
            .invoke({});
    final tree = outline['toc'].single;
    expect(tree['title'], '卷');
    expect(tree['href'], '');
    expect(tree['children'], hasLength(2));
    expect(tree['children'].last['href'], 'epubcfi(/6/2!/4/4)');
    expect(outline.containsKey('currentLocation'), isFalse);
    await epubWithOutline();
    final fallback =
        await grant({'current_book_toc'}, '目录', cfi: null)['current_book_toc']!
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
          await grant({'current_book_toc'}, '目录', cfi: cfi)['current_book_toc']!
              .invoke({});
      expect(result['totalEntries'], 2);
      expect(result.containsKey('currentLocation'), isFalse);
    }
    await epubWithOutline(
        nav: '${'<li><span>层</span><ol>' * 33}${'</ol></li>' * 33}');
    await expectLater(
        grant({'current_book_toc'}, '目录')['current_book_toc']!.invoke({}),
        throwsFormatException);
  });

  test('one oversized subtree cannot bypass limits or break continuation',
      () async {
    final title = '图' * 179 + '😀' * 90;
    await epubWithOutline(
        nav:
            '<li><span>总卷</span><ol>${'<li><a href="../a.xhtml#one">$title</a></li>' * 80}</ol></li>');
    final tool =
        grant({'current_book_toc'}, '目录', cfi: null)['current_book_toc']!;
    final first = await tool.invoke({'limit': 50});
    expect(first['totalEntries'], 81);
    expect(first['nextOffset'], lessThan(50));
    expect(utf8.encode(jsonEncode(first)).length, lessThan(25000));
    final child = first['toc'].first['children'].first;
    expect(child['title'], '图' * 179);
    final next = await tool.invoke({'offset': first['nextOffset']});
    expect(next['toc'].first['id'], first['nextOffset'].toString());
    expect(next['toc'].first['parentId'], '0');
  });
  test(
      'PDF uses native bookmarks, including blank pages and an untargeted group, no text or OCR',
      () async {
    await replaceCurrent(_outlinePdf(), 'pdf');
    final toc = grant({'current_book_toc'}, '目录',
        cfi: 'epubcfi(/6/4)')['current_book_toc']!;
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
    final none = await grant({'current_book_toc'}, '目录',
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
    final toc = grant({'current_book_toc'}, '目录',
        cfi: 'epubcfi(/6/4)')['current_book_toc']!;
    final result = await toc.invoke({});
    expect(result['toc'].first['children'].last['title'], '');
    expect(result['currentLocation']['title'], 'Page 2');

    await replaceCurrent(_outlinePdf(second: '<FEFF540C200B540D>'), 'pdf');
    final next = await grant({'current_book_toc'}, '目录',
            cfi: 'epubcfi(/6/4)')['current_book_toc']!
        .invoke({});
    expect(next['toc'].first['children'].last['title'], '同\u200b名');
    expect(next['currentLocation']['title'], '同\u200b名');
  }, skip: _hasPoppler() ? false : 'Install poppler-utils');

  test('arithmetic is bounded and clock uses the browser offset', () async {
    final tools = grant({'calculator', 'current_time'}, '计算，现在几点');
    final calc = tools['calculator']!;
    expect((await calc.invoke({'expression': '-2^2 + (3 * 2) / .5'}))['result'],
        '8.0');
    expect((await calc.invoke({'expression': '2^3^2'}))['result'], '512.0');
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

Uint8List _outlinePdf({bool empty = false, String second = '()'}) {
  final objects = [
    '<< /Type /Catalog /Pages 2 0 R ${empty ? "" : "/Outlines 5 0 R"} >>',
    '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 /MediaBox [0 0 300 500] >>',
    '<< /Type /Page /Parent 2 0 R >>',
    '<< /Type /Page /Parent 2 0 R >>',
    if (!empty) ...[
      '<< /Type /Outlines /First 6 0 R /Last 9 0 R /Count 4 >>',
      '<< /Title (Volume) /Parent 5 0 R /First 7 0 R /Last 8 0 R /Count 2 /Next 9 0 R >>',
      '<< /Title <FEFF540C540D> /Parent 6 0 R /Dest [3 0 R /Fit] /Next 8 0 R >>',
      '<< /Title $second /Parent 6 0 R /Dest [4 0 R /Fit] /Prev 7 0 R >>',
      '<< /Title <FEFF540C540D> /Parent 5 0 R /Dest [3 0 R /Fit] /Prev 6 0 R >>',
    ],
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
      '${xref}trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$start\n%%EOF\n');
  return ascii.encode(pdf.toString());
}
