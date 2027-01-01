import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_cloud_server/services/reading_agents.dart';
import 'package:test/test.dart';

import '../../test/fixtures/embedding_bench/sample_book.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late List<Json> citations;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('book-tool-');
    app = AnxCloudApp(dataDir: dir.path);
    citations = [];
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  Future<void> put(String key, String body, {bool index = true}) async {
    final path = '${dir.path}/$key.epub';
    writeEpub(path, body);
    final blob = await app.blobStore.putBytes(await File(path).readAsBytes(),
        kind: 'book', originalFileName: '$key.epub');
    app.db.registerBlob(blob);
    app.db.db.execute('''
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,
        create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?, '同名书', ?, ?, 'epub', '', '', '', '', '', 1)
    ''', [key, blob.md5, blob.sha256]);
    if (index) await app.fts.indexBookIfNeeded(key);
  }

  ReaderTool tool({String? key, PassageSelector? select}) => passageTool(
      fts: app.fts,
      key: key,
      model: null,
      citations: citations,
      verify: () {},
      abort: Completer<void>().future,
      select: select);
  const exact = {'query': '白桦', 'exact': true};
  final repeated = '📚${'前' * 310}白桦${'中' * 120}白桦${'尾' * 277}';
  final body = '<p>前一段${'风' * 650}</p><p>$repeated</p><p>下一段${'雨' * 650}</p>';

  test(
      'a change in global BM25 ranking cannot complete a scoped search with a duplicate',
      () async {
    await put(
        'a', '<p>alpha ${'wind ' * 125}</p><p>betas ${'wind ' * 125}</p>');
    await put('noise', '<p>${'filler ' * 4000}</p>');
    final read = tool(key: 'a');
    const args = {'query': 'alpha betas', 'limit': 1};
    final one = await read.invoke(args);
    expect(one['total'], 2);
    final first = one['passages'].single;
    // Indexing a different book makes the previous first term commonplace.
    // The original edition, number of hits and page size all remain stable.
    await put('b', '<p>${'${first['match']} ' * 5000}</p>');
    final two = await read.invoke({...args, 'offset': 1});
    expect(two['passages'].single['entityKey'], first['entityKey']);
    expect(two['covered'], 1);
    expect(two['coverage'].single['covered'], 1);
    expect(two['complete'], false);
    expect(two['resumeOffset'], 0);
    final resumed = await read.invoke({...args, 'offset': two['resumeOffset']});
    expect(resumed['passages'].single['entityKey'], isNot(first['entityKey']));
    expect(resumed['covered'], 2);
    expect(resumed['complete'], true);
  });

  test(
      'full blocks, distinct offsets in one EPUB file, neighbors and edition validation',
      () async {
    await put('a', body);
    await put('b', '<p>其他书里也有白桦。</p>');
    final read = tool(key: 'a');
    final page = await read.invoke(exact);
    expect(page['complete'], true);
    expect(page['covered'], 2);
    expect(page['total'], 2);
    final passages = page['passages'] as List;
    expect(passages.map((h) => h['excerpt']), [repeated, repeated]);
    expect(passages.map((h) => h['matchOffset']),
        [repeated.indexOf('白桦'), repeated.lastIndexOf('白桦')]);
    expect(passages.map((h) => h['anchor']).toSet(), hasLength(2));
    expect(passages.map((h) => h['locator']).toSet(), hasLength(1));
    expect(passages.map((h) => h['index']), [1, 2]);
    for (final (direction, expected) in [
      ('previous', '前一段'),
      ('next', '下一段')
    ]) {
      final result = await read
          .invoke({'anchor': passages.last['anchor'], 'direction': direction});
      expect(result['passages'].single['excerpt'], startsWith(expected));
      expect(result['passages'].single['fileSha256'],
          app.db.getBook('a')!.fileSha256);
    }
    final neighbor = {'anchor': passages.last['anchor'], 'direction': 'next'};
    await expectLater(
        read.invoke({...neighbor, 'bookKey': 'b'}), throwsFormatException);
    final library = tool();
    await expectLater(library.invoke(neighbor), throwsFormatException);
    expect((await library.invoke({...neighbor, 'bookKey': 'b'}))['passages'],
        isEmpty);
    await put('a', '<p>版本改变</p>');
    expect((await read.invoke(neighbor))['passages'], isEmpty);
    expect(citations, hasLength(4));
  });

  test(
      'library ranking is pageable, per-book counts include zeroes and overlaps never inflate coverage',
      () async {
    await put('a', '<p>${'白桦树' * 55}</p>');
    await put('b', '<p>白桦树。</p>');
    await put('c', '<p>另一片森林。</p>');
    final search = tool();
    final first = await search.invoke(exact);
    expect(first['total'], 56);
    expect(first['matchedBooks'], 2);
    expect(first['covered'], 5);
    expect(first['nextOffset'], 5);
    expect(first['hasMore'], true);
    expect(first['indexComplete'], true);
    expect(first['complete'], false);
    expect({for (final row in first['coverage']) row['bookKey']: row['hits']},
        {'a': 55, 'b': 1, 'c': 0});
    final last = await search.invoke({...exact, 'offset': 55});
    expect(last['hasMore'], false);
    expect(last['covered'], 6);
    expect(last['resumeOffset'], 5);
    expect(last['complete'], false);
    final overlap = await search.invoke({...exact, 'offset': 4, 'limit': 2000});
    expect(overlap['returned'], 52);
    expect(overlap['covered'], 56);
    expect(overlap['complete'], true);
    expect(
        {for (final row in overlap['coverage']) row['bookKey']: row['covered']},
        {'a': 55, 'b': 1, 'c': 0});
    final one = await search.invoke({...exact, 'bookKey': 'b'});
    expect(one['coverage'], hasLength(1));
    expect(one['passages'].single['bookKey'], 'b');
    expect(one['complete'], true);
    await put('a', '<p>新版本${'白桦树' * 55}</p>');
    final changed = await search.invoke({...exact, 'offset': 55});
    expect(changed['covered'], 1);
    expect(changed['complete'], false);
    for (final invalid in [
      {'limit': 0},
      {'offset': -1},
      {'exact': 1},
      {'bookKey': 'gone'},
      {'offset': null},
      {'model': 'other'}
    ]) {
      await expectLater(
          search.invoke({...exact, ...invalid}), throwsFormatException);
    }
  });

  test(
      'library discloses partial, missing and stale books without returning their superseded text',
      () async {
    await put('a', body);
    await put('b', '<p>这里有白桦</p>', index: false);
    await put('c', '<p>旧版白桦。</p>');
    await put('c', '<p>新版白桦。</p>', index: false);
    app.db.db.execute(
        "UPDATE fts_sources SET limited=1 WHERE id='a' AND kind='passage'");
    final search = tool();
    final result = await search.invoke(exact);
    expect(result['indexStatus'], 'limited');
    expect(result['indexComplete'], false);
    expect(result['complete'], false);
    expect(result['covered'], 2);
    expect(
        {for (final row in result['coverage']) row['bookKey']: row['keywords']},
        {'a': 'limited', 'b': 'missing', 'c': 'stale'});
    expect(citations.map((h) => h['bookKey']), everyElement('a'));
    for (final (key, status) in [('b', 'missing'), ('c', 'stale')]) {
      final none = await search.invoke({...exact, 'bookKey': key});
      expect(none['indexStatus'], status);
      expect(none['complete'], false);
      expect(none['passages'], isEmpty);
    }
    expect((await search.invoke({'query': '无此文本', 'exact': true}))['complete'],
        false);
  });

  test(
      'agent can recover from bad scope, page exact hits and select a neighbor while retaining separate citations',
      () async {
    await put('a', body);
    await put('b', '<p>不应该看见的白桦</p>');
    final agents = ReadingAgents();
    addTearDown(() => agents.clear('scope'));
    final requests = <Json>[];
    final actions = [
      {...exact, 'bookKey': 'b'},
      {...exact, 'offset': 1},
      {
        'adjacent': {'candidate': 2, 'direction': 'next'}
      },
      {
        'select': [2, 3]
      },
      {
        'adjacent': {'source': 1, 'direction': 'previous'}
      },
      {
        'select': [2]
      },
    ];
    final search = tool(
        key: 'a',
        select: (query, lookup, verify) => agents.select(
            scope: 'scope',
            query: query,
            lookup: lookup,
            passages: lookup,
            adjacent: lookup.adjacent,
            check: verify,
            decide: (request) async {
              expect(request, isNot(contains('不应该看见')));
              requests.add(jsonDecode(request));
              return jsonEncode(actions.removeAt(0));
            }));
    final first = await search.invoke({...exact, 'limit': 1});
    expect(requests.first['lastResult']['nextOffset'], 1);
    expect(requests.first['lastResult']['coverage'].single['hits'], 2);
    expect(requests.first['candidates'].single['text'], repeated);
    expect(requests[1]['lastResult']['error'], isNotEmpty);
    expect(requests[2]['candidates'], hasLength(2));
    expect(requests[2]['candidates'].last['matchOffset'],
        repeated.lastIndexOf('白桦'));
    expect(first['executor'], 'agent');
    expect(first['returned'], 2);
    expect(first['covered'], 1);
    expect(first['resumeOffset'], 0);
    expect(first['complete'], false);
    expect(first['agentSearches'].single['offset'], 1);
    expect(first['passages'].last['excerpt'], startsWith('下一段'));
    final follow = await search.invoke({...exact, 'limit': 1});
    expect(requests[4]['previousSources'], hasLength(2));
    expect(requests[4]['previousSources'].first['anchor'],
        first['passages'].first['anchor']);
    expect(requests[4]['previousSources'].first, isNot(contains('excerpt')));
    expect(follow['passages'].single['excerpt'], startsWith('前一段'));
    expect(citations.map((h) => h['index']), [1, 2, 3]);
  });

  test('a model switch while the worker is deciding invalidates its evidence',
      () async {
    await put('a', body);
    final model = SemanticModel.bge.key;
    app.db.setMeta('search_semantic_model', model);
    final search = passageTool(
      fts: app.fts,
      key: 'a',
      model: model,
      citations: citations,
      verify: () {},
      abort: Completer<void>().future,
      select: (query, lookup, verify) async {
        final hits = await lookup(query);
        expect(hits, isNotEmpty);
        app.db.setMeta('search_semantic_model', 'off');
        return hits;
      },
    );
    final result = await search.invoke({'query': '白桦'});
    expect(result['indexStatus'], 'unavailable');
    expect(result['passages'], isEmpty);
    expect(result['complete'], false);
    expect(citations, isEmpty);
  });

  test(
      'a long literal query crosses the old chunk boundary in a single citation',
      () async {
    final query = '开头${'边界' * 400}结尾';
    await put('a', '<p>${'甲' * 1199}${query}末</p>');
    final page = await tool().invoke({'query': query, 'exact': true});
    expect(page['total'], 1);
    expect(page['passages'].single['matchOffset'], 1199);
    expect(page['passages'].single['excerpt'], endsWith('${query}末'));
    expect(page['complete'], true);
  });
}
