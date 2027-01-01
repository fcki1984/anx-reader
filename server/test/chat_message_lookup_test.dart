import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_search.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_cloud_server/services/tool_receipts.dart';
import 'package:test/test.dart';

void main() {
  const name = 'search_chat_messages';
  late Directory dir;
  late AnxCloudApp app;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader-chat-lookup-');
    app = AnxCloudApp(dataDir: dir.path);
    for (final book in ['A', 'B', 'removed']) {
      app.db.db.execute('''
        INSERT INTO books(book_key,title,format,create_time_iso,meta_hlc,
          progress_update_time_iso,progress_hlc,delete_hlc,server_seq,is_deleted)
        VALUES (?, '同名书', 'epub', '', '', '', '', '', 1, ?)
      ''', [book, book == 'removed' ? 1 : 0]);
    }
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  Map<String, ReaderTool> tools(
      {String? book,
      Set<String> grants = const {name},
      void Function()? check}) {
    final result = <String, ReaderTool>{};
    addProposalTools(result,
        db: app.db,
        grants: grants,
        sessionId: 'current',
        bookKey: book,
        proposals: [],
        check: check);
    return result;
  }

  Json human(String text) => {
        'type': 'human',
        'content': {'type': 'text', 'content': text}
      };
  Json answer(String text) => {'type': 'ai', 'content': text};
  Json insert(String id,
      {String? book,
      bool archived = false,
      bool deleted = false,
      Json? change}) {
    final data = <String, dynamic>{
      'id': id,
      'updatedAt': 100,
      if (book != null) 'bookKey': book,
      'archived': archived,
      'messages': [human('问题 $id'), answer('回答 $id')],
      '_webMeta': [
        {'id': 'q'},
        {'id': 'a'}
      ],
      ...?change,
    };
    app.db.db.execute('''
      INSERT INTO ai_sessions(session_id,book_key,title,archived,payload_json,hlc,is_deleted,server_seq)
      VALUES (?,?,'只有标题',?,?,'',?,?)
    ''', [
      id,
      book,
      archived ? 1 : 0,
      jsonEncode(data),
      deleted ? 1 : 0,
      app.db.historyRevision + 1
    ]);
    return data;
  }

  test('invalid parent omits the whole session and reports partial coverage',
      () async {
    insert('current', book: 'A');
    insert('corrupt', book: 'A', change: {
      'messageParents': {'1': 3}
    });
    insert('bad-view', book: 'A', change: {'_webMeta': 'unreadable'});
    final lookup = tools().values.single;
    for (final args in <Json>[
      {'query': '问题'},
      {},
      {'query': '回答'},
      {'query': '没有'}
    ]) {
      final result = await lookup.invoke(args);
      expect(result['unreadableSessions'], 2);
      expect(result['complete'], false);
      final ids = (result['items'] as List).map((i) => i['sessionId']);
      expect(ids, args['query'] == '没有' ? isEmpty : everyElement('current'));
      expect(
          result['total'],
          args.isEmpty
              ? 2
              : args['query'] == '没有'
                  ? 0
                  : 1);
    }
  });

  test('repeated message IDs cannot address one answer, skip the malformed row',
      () async {
    insert('current', book: 'A', change: {
      '_webMeta': [
        {'id': 'duplicate'},
        {'id': 'duplicate'}
      ]
    });
    final lookup = tools().values.single;
    for (final args in <Json>[
      {'sessionId': 'current', 'messageId': 'duplicate'},
      {'query': 'current'}
    ]) {
      final result = await lookup.invoke(args);
      expect(result['unreadableSessions'], 1);
      expect(result['complete'], false);
      expect(result['items'], isEmpty);
    }
  });

  test(
      'metadata and text lookups agree on live sessions without sharing grants',
      () async {
    insert('active', book: 'A', archived: true);
    insert('free');
    insert('trash', book: 'removed');
    insert('orphan', book: 'missing');
    insert('deleted', book: 'A', deleted: true);
    insert('bad-id', book: 'A', change: {'id': 'active'});
    insert('bad-book', book: 'A', change: {'bookKey': 'B'});
    insert('old-trash', book: 'A', change: {'isDeleted': true});
    for (final scope in [null, 'A', 'removed']) {
      final metadata =
          tools(book: scope, grants: {'search_chat_metadata'}).values.single;
      final messages = tools(book: scope).values.single;
      final titles = await metadata.invoke({'query': '只有标题'});
      final answers = await messages.invoke({'query': '回答'});
      final ids = (titles['items'] as List).map((item) => item['id']);
      expect(
          ids,
          scope == null
              ? ['free', 'active']
              : scope == 'A'
                  ? ['active']
                  : isEmpty);
      expect(ids, (answers['items'] as List).map((item) => item['sessionId']));
      expect(jsonEncode(titles), isNot(contains('回答')));
    }
  });

  test(
      'independent default-off grants and rechecks before returning message text',
      () async {
    insert('current', book: 'A');
    expect(tools(grants: {}), isEmpty);
    final metadata = tools(grants: {'search_chat_metadata'});
    expect(metadata.keys, ['search_chat_metadata']);
    expect((await metadata.values.single.invoke({'query': '回答'}))['items'],
        isEmpty);
    final search = tools();
    expect(search.keys, [name]);
    expect((await search.values.single.invoke({'query': '只有标题'}))['items'],
        isEmpty);
    final granted = {name};
    var calls = 0;
    final revoked = tools(
        grants: granted,
        check: () {
          if (++calls == 2) granted.clear();
        }).values.single;
    await expectLater(revoked.invoke({}), throwsFormatException);
    expect(calls, 2);
    await expectLater(revoked.invoke({'query': '回答'}), throwsFormatException);
  });

  test(
      'only live free and active-book sessions, consistent IDs, archives, and the authorized book',
      () async {
    insert('current', book: 'A');
    insert('archived', book: 'A', archived: true);
    insert('cross', book: 'B');
    insert('free');
    insert('trash', book: 'removed');
    insert('orphan', book: 'unknown');
    insert('deleted', book: 'A', deleted: true);
    insert('wrong-book', book: 'A', change: {'bookKey': 'B'});
    insert('wrong-id', book: 'A', change: {'id': 'current'});
    final all = tools().values.single;
    final local = tools(book: 'A').values.single;
    Future<List> ids(ReaderTool tool, [Json args = const {}]) async => [
          for (final item
              in (await tool.invoke({'query': '回答', ...args}))['items'])
            item['sessionId']
        ];
    expect(await ids(all), ['free', 'cross', 'archived', 'current']);
    expect(await ids(all, {'bookKey': 'A'}), ['archived', 'current']);
    expect(await ids(all, {'currentOnly': true}), ['current']);
    expect(await ids(local), ['archived', 'current']);
    expect(await ids(local, {'sessionId': 'cross'}), isEmpty);
    expect(
        (await local.invoke({'sessionId': 'cross', 'messageId': 'a'}))['items'],
        isEmpty);
    expect((await local.invoke({'sessionId': 'free'}))['items'], isEmpty);
    final archived = (await local
            .invoke({'sessionId': 'archived', 'messageId': 'a'}))['items']
        .single;
    expect(archived['archived'], true);
    expect(archived['text'], '回答 archived');
    expect(archived['bookKey'], 'A');
    expect(local.schema['properties'], isNot(contains('bookKey')));
    await expectLater(local.invoke({'bookKey': 'B'}), throwsFormatException);
    await expectLater(all.invoke({'currentOnly': true, 'sessionId': 'cross'}),
        throwsFormatException);
  });

  test(
      'each match uses manual UTF-16 offsets and the exact historical question or answer version',
      () async {
    final data = insert('current', book: 'A', change: {
      'messageParents': {'6': 0, '7': -1},
      'activeTip': 8,
      'messages': [
        human('初问 2026'),
        {
          'type': 'ai',
          'content': '',
          'toolCalls': [
            {'name': 'private'}
          ]
        },
        {'type': 'tool', 'content': 'private'},
        answer('<think>private</think>🍎2026 and 2026'),
        human('再问'),
        answer('follow 2026'),
        answer('new 2026'),
        human('改问 2026'),
        answer('另一支'),
      ],
      '_webMeta': [
        {'id': 'q'},
        null,
        null,
        {'id': 'old'},
        null,
        null,
        {'id': 'new'},
        {'id': 'edited'},
        null
      ],
    });
    final tool = tools(book: 'A').values.single;
    final result = await tool.invoke({'query': '2026'});
    final hits = result['items'] as List;
    final expected = conversationHits(data, '2026').toList();
    expect(hits, hasLength(6));
    expect(result['complete'], true);
    final receipt = toolReceipt(name, 'success', result);
    final details = receipt['details'] as List;
    expect(details, hasLength(hits.length));
    expect(jsonEncode(details), isNot(contains('2026')));
    for (final (i, hit) in hits.indexed) {
      expect(details[i]['kind'], 'chat');
      for (final key in [
        'sessionId',
        'messageId',
        'answerId',
        'turn',
        'version',
        'role',
        'revision',
        'bookKey',
        'start',
        'end'
      ]) {
        expect(details[i][key], hit[key], reason: key);
      }
      expect(hit['sessionId'], 'current');
      expect(hit.containsKey('text'), false);
      for (final key in expected[i].keys) {
        expect(hit[key], expected[i][key], reason: key);
      }
      final read = (await tool.invoke({
        'sessionId': hit['sessionId'],
        'messageId': hit['messageId'],
        'revision': hit['revision']
      }))['items']
          .single;
      for (final key in ['role', 'turn', 'version', 'messageId', 'answerId']) {
        expect(read[key], hit[key], reason: key);
      }
      expect(read['text'].substring(hit['start'], hit['end']), hit['match']);
    }
    expect(hits.map((h) => h['messageId']),
        ['q', 'old', 'old', 'current_5', 'new', 'edited']);
    expect(hits.map((h) => h['version']), [1, 1, 1, 1, 2, 2]);
    expect(hits.map((h) => h['turn']), [1, 1, 1, 2, 1, 1]);
    expect(hits[1]['start'], 2);
    expect(hits[2]['start'], 11);
    expect((await tool.invoke({'query': 'new follow'}))['items'], isEmpty);
    final filtered = await tool
        .invoke({'sessionId': 'current', 'messageId': 'old', 'query': '2026'});
    expect(filtered['items'], hits.sublist(1, 3));
  });

  test(
      'exclude hidden reasoning, tool outputs, attachments, summaries, metadata, and unsent drafts',
      () async {
    insert('current', change: {
      'draft': 'private unsent',
      'customTags': ['private'],
      'contextSummary': {'text': 'private summary', 'throughId': 'a'},
      'messages': [
        {'type': 'system', 'content': 'private system'},
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'image', 'data': 'private image'},
              {'type': 'text', 'content': '公开提问'},
            ]
          }
        },
        {'type': 'tool', 'content': 'private output'},
        {
          ...answer('<think>private thought</think>公开答复'),
          'reasoningContent': 'private reason'
        },
        {
          'type': 'human',
          'content': {'type': 'image', 'data': 'private attachment'}
        },
        {
          'type': 'human',
          'content': {'type': 'unsupported', 'content': 'private unsupported'}
        },
        {'type': 'image', 'content': 'private attachment-only'},
        {
          'type': 'ai',
          'content': {'image': 'private binary'}
        },
        answer('公开尾句<think>private unfinished'),
      ],
      '_webMeta': [
        null,
        {'id': 'first'},
        null,
        {
          'id': 'a',
          'citations': [
            {'excerpt': 'private context'}
          ],
          'toolSteps': [
            {'name': 'private trace'}
          ],
        }
      ],
    });
    final lookup = tools().values.single;
    expect((await lookup.invoke({'query': 'private'}))['items'], isEmpty);
    final page = await lookup.invoke({});
    expect(jsonEncode(page), isNot(contains('private')));
    expect((page['items'] as List).map((m) => m['text']),
        ['公开提问', '公开答复', '公开尾句']);
    expect((await lookup.invoke({'query': '原生客户端'}))['items'], isEmpty);
    expect(
        (await lookup.invoke(
            {'sessionId': 'current', 'messageId': 'current_4'}))['items'],
        isEmpty);
  });

  test(
      'page through every occurrence and read long text exactly once without splitting Unicode',
      () async {
    final body = '🍐${'渡口' * 17000}终章';
    insert('current', change: {
      'messages': [human('看哪段'), answer(body)]
    });
    final tool = tools().values.single;
    final first = await tool.invoke({'query': '渡口'});
    expect(first['total'], 17000);
    expect(first['returned'], 10);
    expect(first['hasMore'], true);
    expect(first['nextOffset'], 10);
    expect(first['complete'], false);
    expect(jsonEncode(first), isNot(contains(body)));
    final tail =
        await tool.invoke({'query': '渡口', 'offset': 16997, 'limit': 5000});
    expect(tail['returned'], 3);
    expect(tail['hasMore'], false);
    expect(tail['items'].last['start'], body.lastIndexOf('渡口'));
    expect((await tool.invoke({'query': '渡口' * 1000, 'limit': 80}))['returned'],
        17);
    final where = {
      'sessionId': 'current',
      'messageId': 'a',
      'revision': first['items'].first['revision']
    };
    final one =
        (await tool.invoke({...where, 'maxCharacters': 1}))['items'].single;
    expect(one['text'], '🍐');
    expect(one['nextTextOffset'], 2);
    final second = (await tool
            .invoke({...where, 'textOffset': one['nextTextOffset']}))['items']
        .single;
    expect(second['textComplete'], false);
    final third = (await tool.invoke({
      ...where,
      'textOffset': second['nextTextOffset'],
      'maxCharacters': 1000000
    }))['items']
        .single;
    expect(third['textComplete'], true);
    expect(third.containsKey('nextTextOffset'), false);
    expect(one['text'] + second['text'] + third['text'], body);
    expect(
        (await tool.invoke({...where, 'maxCharacters': 100000}))['items']
            .single['text'],
        body);
    for (final invalid in [
      {'query': ' '},
      {'limit': 0},
      {'offset': -1},
      {'maxCharacters': 0},
      {'messageId': 'a'},
      {'revision': 1},
      {'textOffset': 1},
      {...where, 'textOffset': 1},
      {...where, 'textOffset': body.length + 1},
      {...where, 'query': '渡口', 'textOffset': 2},
    ]) {
      await expectLater(tool.invoke(invalid), throwsFormatException);
    }
    app.db.db.execute(
        "UPDATE ai_sessions SET server_seq=server_seq+1 WHERE session_id='current'");
    await expectLater(tool.invoke(where), throwsA(isA<ToolInputError>()));
  });

  test(
      'legacy rows keep IDs, an unreadable record does not hide valid messages',
      () async {
    insert('old', change: {
      'messages': [
        {'role': 'user', 'id': 'old-q', 'content': '问题'},
        {'role': 'assistant', 'id': 'old-a', 'content': 'legacy answer'},
      ],
      'updatedAtMs': 100
    });
    insert('bad');
    app.db.db.execute(
        "UPDATE ai_sessions SET payload_json='{' WHERE session_id='bad'");
    final tool = tools().values.single;
    final found = await tool.invoke({'query': 'legacy'});
    expect(found['unreadableSessions'], 1);
    expect(found['complete'], false);
    expect(found['items'].single['messageId'], 'old-a');
    final read = await tool.invoke({'sessionId': 'old', 'messageId': 'old-a'});
    expect(read['items'].single['text'], 'legacy answer');
  });
}
