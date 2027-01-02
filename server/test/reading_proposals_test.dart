import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/ai_failure.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'fixtures/shelf_fixture.dart';

void main() {
  late AnxCloudApp app;
  late Directory dir;
  late Json session;
  final key = comicKey(1), other = comicKey(2);
  const id = 'test-session';
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('reader-draft-');
    app = AnxCloudApp(dataDir: dir.path);
    await seedShelf(app, count: 2);
    session = {
      'id': id,
      'generatedTitle': '原题',
      'updatedAt': 123,
      'messages': [],
      'archived': false,
      'customTags': ['保留', '移除']
    };
    app.db.db.execute(
        'INSERT INTO ai_sessions (session_id,title,payload_json,hlc,is_deleted,server_seq) VALUES(?,?,?,?,0,1)',
        [id, '原题', jsonEncode(session), HlcTimestamp.zero.encode()]);
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });
  Future<List<Json>> draft(String tool, Json args, {String? scope}) async {
    final tools = <String, ReaderTool>{}, items = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: scope,
        currentCfi: 'cbz:1:3:5:0',
        grants: {tool},
        memoryIds: (args['ids'] as List? ?? []).cast<String>().toSet(),
        proposals: items);
    final before = app.db.latestSeq;
    final output = await tools[tool]!.invoke(jsonEncode(args));
    expect(output, {'requiresConfirmation': true, 'count': items.length});
    expect(app.db.latestSeq, before);
    expect(items.map((e) => e['id']).toSet(), hasLength(items.length));
    return List<Json>.from(jsonDecode(jsonEncode(items)));
  }

  Future<void> apply(Json proposal, {String? scope}) => app.db.writeTxn(() {
        if (scope != null) session['bookKey'] = scope;
        applyReadingProposal(app.db, proposal,
            deviceId: 'phone', sessionId: id, session: session, bookKey: scope);
      });
  Map<String, Json> records(String kind) {
    final all = app.db.getReadingDataRecords(kind)['records'] as Map;
    return {
      for (final e in all.entries)
        if (!ThoughtVersions.fromJson(e.value).deleted)
          e.key: jsonDecode(ThoughtVersions.fromJson(e.value).visible!) as Json
    };
  }

  test(
      'grants, session, book, revoked access, invalid actions and cancellation fail closed',
      () async {
    final tools = <String, ReaderTool>{}, items = <Json>[];
    final grants = {'create_book_note', 'cleanup_rule'};
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: grants,
        proposals: items);
    expect(tools.keys, ['create_book_note']);
    final tool = tools.values.single;
    await expectLater(
        tool.invoke({'bookKey': other, 'note': 'x'}), throwsFormatException);
    await expectLater(
        tool.invoke({'note': 'x', 'cfi': 'malicious'}), throwsFormatException);
    grants.clear();
    await expectLater(tool.invoke({'note': 'x'}), throwsFormatException);
    expect(items, isEmpty);
    final proposal =
        (await draft('create_book_note', {'note': 'x'}, scope: key)).single;
    final seq = app.db.latestSeq;
    for (final change in [
      {'sessionId': 'other'},
      {'state': 'cancelled'},
      {'after': 'different'},
      {
        'args': {'note': 'changed'}
      }
    ]) {
      await expectLater(
          apply({...proposal, ...change}, scope: key), throwsFormatException);
    }
    await expectLater(apply(proposal, scope: other), throwsFormatException);
    expect(app.db.latestSeq, seq);
  });
  test(
      'repeated drafts survive a later invalid call and remain independently confirmable',
      () async {
    final tools = <String, ReaderTool>{};
    final proposals = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: {'create_book_note'},
        proposals: proposals);
    expect(tools.keys, ['create_book_note']);
    final notes = tools.values.single;
    final start = app.db.latestSeq;
    final longText = '长' * 33000;
    for (var i = 0; i < 30; i++) {
      final result = await notes.invoke({
        'note': i == 0 ? longText : '提议$i',
        if (i == 0) 'excerpt': '文' * 1300,
        if (i == 0) 'chapter': '章' * 300,
      });
      expect(result, {'requiresConfirmation': true, 'count': 1});
    }
    final before = jsonEncode(proposals);
    await expectLater(
        notes.invoke({'note': '改错书', 'bookKey': other}), throwsFormatException);
    expect(jsonEncode(proposals), before);
    expect(proposals, hasLength(30));
    expect(proposals.map((p) => p['id']).toSet(), hasLength(30));
    expect(proposals.every((p) => p['state'] == 'pending'), isTrue);
    expect(app.db.latestSeq, start);
    await apply(proposals.first, scope: key);
    await apply(proposals.last, scope: key);
    final saved =
        app.db.listNotes(bookKey: key).map((n) => n.record.readerNote);
    expect(saved, containsAll([longText, '提议29']));
    expect(saved, isNot(contains('提议28')));
  });

  test('proposal declarations match the attached book and supplied memories',
      () async {
    final tools = <String, ReaderTool>{};
    final proposals = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: {'bookshelf_organize', 'apply_book_tags', 'personal_memory'},
        proposals: proposals);
    for (final (name, actions) in [
      ('bookshelf_organize', ['move', 'ungroup', 'addToCabinet']),
      ('apply_book_tags', ['set']),
    ]) {
      final fields = tools[name]!.schema['properties'];
      expect(fields.containsKey('atomic'), isFalse);
      final item = fields['changes']['items'];
      expect(item['properties']['action']['enum'], actions);
      expect(item['required'], contains('action'));
    }
    final memory = tools['personal_memory']!;
    final fields = memory.schema['properties'];
    expect(fields['action']['enum'], ['add']);
    expect(fields.containsKey('ids'), isFalse);
    expect(fields['text'].containsKey('maxLength'), isFalse);
    await expectLater(
        memory.invoke({
          'action': 'delete',
          'ids': ['foreign']
        }),
        throwsFormatException);
    expect(proposals, isEmpty);
    await memory.invoke({'action': 'add', 'text': '字' * 9000});
    expect(proposals, hasLength(1));
    expect(records('memories'), isEmpty);
    await apply(proposals.single, scope: key);
    expect(records('memories').values.single['text'], '字' * 9000);
    final one = <String, ReaderTool>{};
    addProposalTools(one,
        db: app.db,
        sessionId: id,
        grants: {'personal_memory'},
        memoryIds: {'42'},
        proposals: proposals);
    expect(one.values.single.schema['properties']['action']['enum'],
        ['add', 'edit', 'delete']);
    await expectLater(
        one.values.single.invoke({
          'action': 'delete',
          'ids': ['43']
        }),
        throwsA(isA<ToolInputError>()));
    expect(proposals, hasLength(1));
  });

  test('a library draft accepts a known exact key without a separate lookup',
      () async {
    final tools = <String, ReaderTool>{};
    final proposals = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        grants: {'create_book_note'},
        proposals: proposals);
    final notes = tools.values.single;
    expect(notes.schema['required'], containsAll(['note', 'bookKey']));
    await expectLater(
        notes.invoke({'note': '目录'}), throwsA(isA<ToolInputError>()));
    await notes.invoke({'note': '目录', 'bookKey': key});
    expect(proposals.single['args']['bookKey'], key);
    expect(proposals.single['state'], 'pending');
    expect(proposals.single.containsKey('cfi'), isFalse);
  });

  test(
      'note uses exact active anchor, preserves progress and AI identity and cannot repeat',
      () async {
    final proposal = (await draft('create_book_note',
            {'note': '我的总结', 'chapter': '第一章', 'excerpt': '山河'},
            scope: key))
        .single;
    await apply(proposal, scope: key);
    final note = app.db
        .listNotes(bookKey: key)
        .map((n) => n.record)
        .singleWhere((n) => n.readerNote == '我的总结');
    expect(note.isAiThought, true);
    expect(note.cfi, 'cbz:1:3:5:0');
    expect(note.chapter, '第一章');
    expect(app.db.getBook(key)!.record.readingPercentage, .6);
    await expectLater(apply(proposal, scope: key), throwsFormatException);
  });
  test(
      'independent cabinet additions share a missing target and preserve folder changes',
      () async {
    final plans = await draft('bookshelf_organize', {
      'changes': [
        {'action': 'createFolder', 'name': '空合集'},
        {'action': 'createCabinet', 'name': '空柜'},
        {'action': 'move', 'bookKey': key, 'name': '合卷'},
        for (final k in [key, other])
          {'action': 'addToCabinet', 'bookKey': k, 'name': '插画'},
      ]
    });
    expect(plans, hasLength(5));
    expect(plans.any((p) => p.containsKey('shelfBatch')), false);
    expect(plans[3]['after'], contains('缺少时新建'));
    for (final i in [0, 1, 2, 4, 3]) {
      await apply(plans[i]);
    }
    expect(
        app.db.groupShelf(SyncKeyBuilder.groupKey(id: 1, name: '空合集')), 'book');
    expect(app.db.getBook(key)!.record.groupKey,
        SyncKeyBuilder.groupKey(id: 1, name: '合卷'));
    expect(
        app.db.db
            .select("SELECT shelf FROM shelf_cabinets WHERE name='空柜'")
            .single['shelf'],
        'book');
    expect(app.db.db.select("""SELECT p.book_key FROM shelf_places p
      JOIN shelf_cabinets c ON p.cabinet_id=c.id WHERE c.name='插画' AND c.shelf='comic'""").map((r) => r['book_key']),
        unorderedEquals([key, other]));
  });

  test(
      'attached shelf tool can add only the current book and cannot create empty targets',
      () async {
    const add = {'action': 'addToCabinet', 'name': '卷集'};
    for (final change in [
      {...add, 'bookKey': other},
      {...add, 'action': 'createFolder'},
      {...add, 'action': 'createCabinet'},
      {...add, 'shelf': 'book'}
    ]) {
      await expectLater(
          draft(
              'bookshelf_organize',
              {
                'changes': [change]
              },
              scope: key),
          throwsFormatException);
    }
    final plan = (await draft(
            'bookshelf_organize',
            {
              'changes': [add]
            },
            scope: key))
        .single;
    await expectLater(apply(plan, scope: other), throwsFormatException);
    expect(app.db.db.select('SELECT * FROM shelf_cabinets'), isEmpty);
    await apply(plan, scope: key);
    expect(
        app.db.db
            .select('SELECT book_key FROM shelf_places')
            .single['book_key'],
        key);
    expect(app.db.db.select('SELECT shelf FROM shelf_cabinets').single['shelf'],
        'comic');
    final pending = (await draft(
            'bookshelf_organize',
            {
              'changes': [add]
            },
            scope: other))
        .single;
    app.db.db.execute("UPDATE shelf_cabinets SET name='另一柜',name_key='另一柜'");
    await expectLater(apply(pending, scope: other), throwsFormatException);
    expect(app.db.db.select('SELECT * FROM shelf_places'), hasLength(1));
  });

  test(
      'non-atomic cabinet, folder and individual memberships can be confirmed separately',
      () async {
    const cabinet = {'name': '书柜A', 'shelf': 'comic'};
    const folder = {...cabinet, 'folderName': '文件夹"一'};
    final plans = await draft('bookshelf_organize', {
      'changes': [
        {...cabinet, 'action': 'createCabinet'},
        {...folder, 'action': 'createCabinetFolder'},
        for (final k in [key, other])
          {...folder, 'action': 'addToCabinet', 'bookKey': k},
      ]
    });
    expect(plans, hasLength(4));
    expect(plans[1]['title'], '新建柜内文件夹');
    expect(plans[1]['after'], contains(jsonEncode(folder['folderName'])));
    await apply(plans.first);
    expect(app.db.db.select('SELECT * FROM shelf_series'), isEmpty);
    await apply(plans[1]);
    expect(app.db.db.select('SELECT * FROM shelf_places'), isEmpty);
    await apply(plans[3]);
    await apply(plans[2]);
    expect(app.db.db.select('SELECT * FROM shelf_series'), hasLength(1));
    expect(
        app.db.db
            .select('SELECT * FROM shelf_places WHERE series_id IS NOT NULL'),
        hasLength(2));
  });

  test(
      'attached book may file itself in a missing cabinet folder without empty creation rights',
      () async {
    const tool = 'bookshelf_organize';
    const add = {'action': 'addToCabinet', 'name': '专题', 'folderName': '文集'};
    for (final change in [
      {...add, 'action': 'createCabinetFolder'},
      {...add, 'bookKey': other}
    ]) {
      await expectLater(
          draft(
              tool,
              {
                'changes': [change]
              },
              scope: key),
          throwsFormatException);
    }
    final plan = (await draft(
            tool,
            {
              'changes': [add]
            },
            scope: key))
        .single;
    expect(plan['after'], contains('文集'));
    await apply(plan, scope: key);
    final next = (await draft(
            tool,
            {
              'changes': [
                {...add, 'folderName': '新位置'}
              ]
            },
            scope: key))
        .single;
    expect(next['title'], '柜内移动');
    expect(next['after'], contains('文件夹 "文集" → 文件夹 "新位置"'));
    await apply(next, scope: key);
    final row = app.db.db.select('''SELECT p.book_key,s.name FROM shelf_places p
      JOIN shelf_series s ON p.series_id=s.id''').single;
    expect(row['book_key'], key);
    expect(row['name'], '新位置');
  });

  test('single moves check shelf and distinguish only matching editions',
      () async {
    const tool = 'bookshelf_organize';
    const move = {'action': 'move', 'name': '新组', 'shelf': 'comic'};
    const ungroup = {'action': 'ungroup', 'shelf': 'comic'};
    for (final change in [move, ungroup]) {
      await expectLater(
          draft(
              tool,
              {
                'changes': [
                  {...change, 'shelf': 'book'}
                ]
              },
              scope: key),
          throwsFormatException);
      final item = (await draft(
              tool,
              {
                'changes': [change]
              },
              scope: key))
          .single;
      expect(item['title'], contains('云帆'));
      expect(item['title'], contains('CBZ'));
      expect(item['title'], isNot(contains('版本 ')));
      expect(item['title'], isNot(contains('md5:')));
    }
    app.db.db.execute("UPDATE books SET title='同名',author=' '");
    final plans = await draft(tool, {
      'changes': [
        {...move, 'bookKey': key},
        {...ungroup, 'bookKey': other}
      ]
    });
    for (final plan in plans) {
      expect(plan['title'], contains('版本 '));
      expect(plan['title'], isNot(contains('""')));
      expect(plan['title'], isNot(contains('md5:')));
      await apply(plan);
    }
    expect(plans.first['title'], isNot(plans.last['title']));
    expect(app.db.getBook(key)!.record.groupKey,
        SyncKeyBuilder.groupKey(id: 1, name: '新组'));
    expect(app.db.getBook(other)!.record.groupKey, 'group:root');
  });

  test(
      'each book is confirmed independently, reuses folder, refuses stale moves and nonempty removal',
      () async {
    final moves = await draft('bookshelf_organize', {
      'changes': [
        for (final k in [key, other])
          {'action': 'move', 'bookKey': k, 'name': '合卷'}
      ]
    });
    await apply(moves.first);
    expect(app.db.getBook(key)!.record.groupKey,
        isNot(app.db.getBook(other)!.record.groupKey));
    await apply(moves.last);
    expect(app.db.getBook(key)!.record.groupKey,
        app.db.getBook(other)!.record.groupKey);
    await expectLater(
        draft('bookshelf_organize', {
          'changes': [
            {'action': 'deleteEmpty', 'name': '合卷'}
          ]
        }),
        throwsFormatException);
    final old = (await draft('bookshelf_organize', {
      'changes': [
        {'action': 'ungroup', 'bookKey': key}
      ]
    }))
        .single;
    await apply((await draft('bookshelf_organize', {
      'changes': [
        {'action': 'rename', 'name': '合卷', 'newName': '精读'}
      ]
    }))
        .single);
    await expectLater(apply(old), throwsFormatException);
    await apply((await draft('bookshelf_organize', {
      'changes': [
        {'action': 'deleteEmpty', 'name': '连载'}
      ]
    }))
        .single);
    expect(app.db.listGroups().where((g) => g.name == '精读'), hasLength(1));
  });
  test('tags respect changed associations and preserve book links on rename',
      () async {
    Future<Json> set(String name) async => (await draft('apply_book_tags', {
          'changes': [
            {
              'action': 'set',
              'bookKey': key,
              'tags': [name]
            }
          ]
        }))
            .single;
    final old = await set('旧');
    await apply(await set('历史'));
    await expectLater(apply(old), throwsFormatException);
    await apply((await draft('apply_book_tags', {
      'changes': [
        {'action': 'edit', 'name': '历史', 'newName': '人文', 'color': 'ff4500'}
      ]
    }))
        .single);
    expect(app.db.getBook(key)!.tagKeys, [SyncKeyBuilder.tagKey('人文')]);
    expect(app.db.listTags().single.colorValue, 0xffff4500);
  });
  test(
      'custom roles and skills retain no old private instructions in proposals',
      () async {
    for (final kind in ['role', 'skill']) {
      final name = '导读' * 80 + '名尾';
      final body = '修改内容' * 2500 + '尾';
      final args = {
        'kind': kind,
        'name': name,
        'action': 'create',
        'instructions': '私人原文'
      };
      final proposed = (await draft('companion_catalog', args)).single;
      expect(records('${kind}s'), isEmpty);
      await apply(proposed);
      final update = (await draft('companion_catalog',
              {...args, 'action': 'edit', 'instructions': body}))
          .single;
      expect(jsonEncode(update), isNot(contains('私人原文')));
      await apply(update);
      expect(records('${kind}s').values.single['body'], body);
      await apply((await draft('companion_catalog',
              {'kind': kind, 'action': 'delete', 'name': name}))
          .single);
      expect(records('${kind}s'), isEmpty);
    }
  });
  test('proposal edits and merges retain distinct original question sources',
      () async {
    final sources = [
      for (var i = 1; i <= 42; i++) {'sessionId': 's', 'messageId': 'q$i'}
    ];
    await app.db.writeTxn(() {
      app.db.putReadingDataRecordsInTxn(
          kind: 'memories',
          sourceDevice: 'peer',
          incomingRecords: {
            for (final i in [1, 2])
              '$i': ThoughtVersions.initial(
                  app.db.nextServerHlc(nodeId: 'peer'),
                  jsonEncode({
                    'text': 'original-$i',
                    'tags': ['tag-$i'],
                    'sources': i == 1 ? [sources.first] : sources
                  })).toJson()
          });
    });
    final edit = (await draft('personal_memory', {
      'action': 'edit',
      'ids': ['1'],
      'text': 'edited'
    }))
        .single;
    expect(jsonEncode(edit), isNot(contains('messageId')));
    await apply(edit);
    expect(records('memories')['1']!['sources'], [sources.first]);
    final merge = (await draft('personal_memory', {
      'action': 'merge',
      'ids': ['1', '2'],
      'text': 'combined'
    }))
        .single;
    expect(jsonEncode(merge), isNot(contains('messageId')));
    await apply(merge);
    final combined = records('memories').values.single;
    expect(combined['sources'], sources);
    expect(combined['tags'], ['tag-1', 'tag-2']);
  });

  test(
      'merge memories is atomic and refuses edits after either original changes',
      () async {
    for (final text in ['自然', '技术']) {
      await apply(
          (await draft('personal_memory', {'action': 'add', 'text': text}))
              .single);
    }
    final ids = records('memories').keys.toList();
    final args = {'action': 'merge', 'ids': ids, 'text': '偏好科技'};
    final old = (await draft('personal_memory', args)).single;
    expect(jsonEncode(old), isNot(contains('自然')));
    await apply((await draft('personal_memory', {
      'action': 'edit',
      'ids': [ids.last],
      'text': '技术类'
    }))
        .single);
    await expectLater(apply(old), throwsFormatException);
    expect(records('memories'), hasLength(2));
    await apply((await draft('personal_memory', args)).single);
    expect(records('memories').values.single['text'], '偏好科技');
    await apply((await draft('personal_memory', {
      'action': 'delete',
      'ids': [ids.first]
    }))
        .single);
    expect(records('memories'), isEmpty);
  });
  test(
      'chat metadata change preserves messages, unrelated tags and updates field clocks',
      () async {
    final proposal = (await draft('manage_chats', {
      'changes': [
        {
          'title': '笔记',
          'archived': true,
          'addTags': ['补充'],
          'removeTags': ['移除']
        }
      ]
    }))
        .single;
    final messages = session['messages'];
    await apply(proposal);
    expect(session['messages'], same(messages));
    expect(session['customTitle'], '笔记');
    expect(session['customTags'], ['保留', '补充']);
    expect(session['archived'], true);
    expect((session['fieldUpdates'] as Map).keys,
        containsAll(['customTags', 'archived', 'customTitle']));
  });

  test(
      'saving a reply advances the active branch without invalidating its own chat draft',
      () async {
    const question = {
      'type': 'human',
      'content': {'type': 'text', 'content': 'question'}
    };
    session.addAll({
      'messages': [
        question,
        {'type': 'ai', 'content': 'first'},
        {'type': 'ai', 'content': 'retry'},
        question
      ],
      'messageParents': {'2': 0},
      'activeTip': 3,
      'fieldUpdates': {'activeTip': 123000, 'pinned': 100},
    });
    app.db.db.execute(
        'UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
        [jsonEncode(session), id]);
    final card = (await draft('manage_chats', {
      'changes': [
        {'title': '分支提议'}
      ]
    }))
        .single;
    final web = ConversationCodec.web(session, 1);
    session = ConversationCodec.append(
        session,
        {
          ...web,
          'updatedAtMs': 456,
          'continueFrom': 3,
          'messages': [
            ...web['messages'],
            {'id': 'answer', 'role': 'assistant', 'content': 'drafted'}
          ],
          '_proposals': [card],
        },
        1);
    expect(session['fieldUpdates']['activeTip'], 456000);
    session['fieldUpdates']['pinned'] = 200;
    await expectLater(apply(card), throwsFormatException);
    session['fieldUpdates']['pinned'] = 100;
    await apply(card);
    expect(session['customTitle'], '分支提议');
    expect(session['fieldUpdates']['activeTip'], 456000);
  });

  void insertChat(String target,
      {String? book,
      List? tags,
      bool archived = false,
      Json extra = const {}}) {
    final data = {
      'id': target,
      'bookKey': book,
      'generatedTitle': '同名',
      'archived': archived,
      'updatedAt': 123,
      if (tags != null) 'customTags': tags,
      'messages': [
        {
          'type': 'ai',
          'content': 'private reply',
          'reasoningContent': 'private reasoning'
        }
      ],
      ...extra
    };
    app.db.db.execute(
        'INSERT INTO ai_sessions (session_id,book_key,title,archived,payload_json,hlc,is_deleted,server_seq) VALUES(?,?,?,?,?,?,0,1)',
        [
          target,
          book,
          data['generatedTitle'],
          archived ? 1 : 0,
          jsonEncode(data),
          HlcTimestamp.zero.encode()
        ]);
  }

  Json storedChat(String target) => jsonDecode(app.db.db.select(
      'SELECT payload_json FROM ai_sessions WHERE session_id=?',
      [target]).single['payload_json'] as String);

  for (final pending in [true, false]) {
    test('removed book blocks chat metadata changes (pending: $pending)',
        () async {
      insertChat('target', book: key);
      Future<List<Json>> rename() => draft('manage_chats', {
            'changes': [
              {'id': 'target', 'title': 'renamed'}
            ]
          });
      final card = pending ? (await rename()).single : null;
      app.db.db
          .execute('UPDATE books SET is_deleted=1 WHERE book_key=?', [key]);
      await expectLater(
          card == null ? rename() : apply(card), throwsFormatException);
      expect(storedChat('target')['customTitle'], isNull);
    });
  }

  for (final busy in ['target', id]) {
    for (final action in ['applied', 'cancelled']) {
      test('proposal $action while $busy is replying preserves the answer',
          () async {
        final started = Completer<void>(), release = Completer<void>();
        final handler = http.runWithClient(
            app.buildHandler,
            () => MockClient((req) async {
                  started.complete();
                  await release.future;
                  return http.Response(
                      'data: {"choices":[{"delta":{"content":"saved answer"}}]}\n\n'
                      'data: [DONE]\n\n',
                      200,
                      headers: {'content-type': 'text/event-stream'});
                }));
        final device = await app.auth
            .issueDeviceToken(deviceName: 'proposals', platform: 'web');
        Future<shelf.Response> send(String path, Json body) async => handler(
            shelf.Request('POST', Uri.parse('http://localhost/api/ai/$path'),
                headers: {
                  'authorization': 'Bearer ${device.token}',
                  'x-anx-library': app.db.libraryId,
                  'x-anx-generation': app.db.generation,
                },
                body: jsonEncode(body)));
        await app.servicesConfig
            .updateConfig(sourceDevice: device.deviceId, incoming: {
          'ai': {
            'activeProviderId': 'test',
            'providers': [
              {
                'id': 'test',
                'name': 'Mock',
                'protocol': 'openai',
                'baseUrl': 'http://localhost/v1',
                'model': 'synthetic'
              }
            ]
          }
        });
        const question = {
          'type': 'human',
          'content': {'type': 'text', 'content': 'question'}
        };
        insertChat('target', extra: {
          'messages': [question]
        });
        final cards = await draft('manage_chats', {
          'changes': [
            {'id': ' target ', 'title': 'new title'}
          ]
        });
        session['messages'] = [
          {'type': 'ai', 'content': 'draft'},
          if (busy == id) question
        ];
        session['_webMeta'] = [
          {'id': 'draft', 'proposals': cards},
          if (busy == id) {'id': 'question'}
        ];
        app.db.db.execute(
            'UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
            [jsonEncode(session), id]);
        Future<shelf.Response> mark(int revision) => send('proposals', {
              'sessionId': id,
              'revision': revision,
              'proposalId': cards.single['id'],
              'state': action,
              if (action == 'applied') 'grant': 'manage_chats',
            });
        String state() =>
            storedChat(id)['_webMeta'].first['proposals'].single['state'];

        final stream = await send('chat/stream', {
          'sessionId': busy,
          'revision': 1,
          'messages': [
            {'role': 'user', 'content': 'question'}
          ],
        });
        expect(stream.statusCode, 200);
        final events = stream.readAsString();
        await started.future.timeout(const Duration(seconds: 3));
        final before = app.db.latestSeq;
        final result = await mark(1);
        final during = app.db.latestSeq;
        release.complete();
        final output = await events;
        expect(output, contains('event: done'),
            reason: 'proposal HTTP ${result.statusCode}\n$output');
        expect(storedChat(busy)['messages'].last['content'], 'saved answer');
        expect(storedChat('target')['customTitle'], isNull);
        if (busy != id && action == 'cancelled') {
          expect(result.statusCode, 200);
          expect(state(), 'cancelled');
          return;
        }
        expect(result.statusCode, 409);
        final error = jsonDecode(await result.readAsString());
        expect(error['error'], 'proposal_busy');
        expect(error['message'], contains('回复结束后'));
        expect(during, before);
        expect(state(), 'pending');
        if (busy == id) {
          expect((await mark(1)).statusCode, 409);
          final reply = jsonDecode(output.split('event: done\ndata: ').last);
          expect((await mark(reply['revision'])).statusCode, 200);
          expect(state(), action);
          expect(storedChat('target')['customTitle'],
              action == 'applied' ? 'new title' : null);
        } else {
          final stale = await mark(1);
          expect(stale.statusCode, 409);
          expect(jsonDecode(await stale.readAsString())['error'],
              'proposal_changed');
          expect(state(), 'pending');
        }
        expect(storedChat(busy)['messages'].last['content'], 'saved answer');
      });
    }
  }

  test(
      'chat metadata filters exact tags, untagged and book without reading messages',
      () async {
    insertChat('a', book: key, extra: {
      'generatedTags': ['Study Group']
    });
    insertChat('b', book: key, tags: ['Study Group 2']);
    insertChat('c', book: key, tags: [], extra: {
      'generatedTags': ['Study Group']
    });
    insertChat('d', book: key, archived: true);
    insertChat('e', book: other, tags: ['Study Group']);
    insertChat('f', book: key, tags: [
      {'content': 'private metadata'}
    ]);
    insertChat('g', book: key, tags: ['Study Group']);
    insertChat('h', book: key, tags: ['  '], extra: {'generatedTitle': ''});
    insertChat('i', book: key, extra: {'bookKey': other});
    app.db.db
        .execute("UPDATE ai_sessions SET is_deleted=1 WHERE session_id='g'");
    final grants = {'search_chat_metadata'};
    final tools = <String, ReaderTool>{};
    addProposalTools(tools,
        db: app.db,
        sessionId: 'a',
        bookKey: key,
        grants: grants,
        proposals: []);
    final lookup = tools.values.single;
    Future<List<String>> ids(Json args) async {
      final result = await lookup.invoke(args);
      expect(jsonEncode(result), isNot(contains('private')));
      return [for (final row in result['items']) row['id']];
    }

    expect(await ids({'query': 'study'}), ['a', 'b']);
    expect(await ids({'query': 'private'}), isEmpty);
    expect(await ids({'tag': '#study group'}), ['a']);
    expect(await ids({'untagged': true}), ['c', 'd', 'h']);
    expect(await ids({'untagged': true, 'archived': false}), ['c', 'h']);
    expect(await ids({'untagged': false}), ['a', 'b']);
    expect(await ids({'offset': 99}), isEmpty);
    expect(await ids({'currentOnly': true}), ['a']);
    for (final args in [
      {'bookKey': other},
      {'tag': 'x', 'untagged': true},
      {'tag': ''},
      {'tag': 'a,b'},
      {'limit': 0},
      {'offset': -1},
      {'offset': 0.5},
      {'offset': '0'},
      {'messages': true},
    ]) {
      await expectLater(lookup.invoke(args), throwsFormatException);
    }
    grants.clear();
    await expectLater(lookup.invoke({}), throwsFormatException);
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        grants: {'search_chat_metadata'},
        proposals: []);
    final all = tools.values.single;
    expect(
        (await all.invoke({'bookKey': other, 'query': '第 2 卷'}))['items']
            .single['id'],
        'e');
  });

  test('long duplicate titles and tags remain searchable only as metadata',
      () async {
    final title = '${'重复' * 900}最后一字';
    final tag = '${'相同' * 700}词尾';
    for (final session in ['one', 'two', 'elsewhere']) {
      insertChat(session,
          book: session == 'elsewhere' ? other : key,
          tags: [tag],
          extra: {'generatedTitle': title});
    }
    final tools = <String, ReaderTool>{};
    addProposalTools(tools,
        db: app.db,
        sessionId: 'one',
        bookKey: key,
        grants: {'search_chat_metadata'},
        proposals: []);
    final lookup = tools.values.single;
    final page = await lookup.invoke({'query': '最后一字', 'limit': 1});
    expect(page['complete'], false);
    expect(page['totalEntries'], 2);
    expect(page['items'].single['title'], title);
    expect(page['items'].single['id'], 'one');
    final last =
        await lookup.invoke({'query': '最后一字', 'offset': page['nextOffset']});
    expect(last['items'].single['id'], 'two');
    expect(last['hasMore'], false);
    final matches = await lookup.invoke({'tag': tag, 'query': '词尾'});
    expect(matches['complete'], true);
    expect(matches['totalEntries'], 2);
    expect(jsonEncode(matches), isNot(contains('private')));
    expect(
        (await lookup.invoke({'query': 'private reply'}))['totalEntries'], 0);
    expect(
        (await lookup.invoke({'query': 'private reasoning'}))['totalEntries'],
        0);
  });

  test(
      'already applied independent changes need no confirmation and never hide invalid targets',
      () async {
    insertChat('ready', book: key, archived: true);
    insertChat('pending', book: key);
    insertChat('wrong-book', book: other, archived: true);
    final tools = <String, ReaderTool>{};
    final proposals = <Json>[];
    final grants = {'manage_chats', 'apply_book_tags', 'bookshelf_organize'};
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: grants,
        proposals: proposals);
    final manage = tools['manage_chats']!;
    const noChange = {
      'count': 0,
      'unchanged': true,
      'unchangedCount': 1,
      'requiresConfirmation': false,
    };
    final before = app.db.latestSeq;
    for (final (name, change) in [
      ('manage_chats', {'id': 'ready', 'archived': true}),
      ('apply_book_tags', {'action': 'set', 'tags': <String>[]}),
      ('bookshelf_organize', {'action': 'move', 'name': '连载'}),
    ]) {
      expect(
          await tools[name]!.invoke({
            'changes': [change]
          }),
          noChange,
          reason: name);
    }
    await expectLater(
        manage.invoke({
          'changes': [
            {'id': 'ready'}
          ]
        }),
        throwsA(isA<ToolInputError>()));
    await expectLater(
        manage.invoke({
          'changes': [
            {'id': 'wrong-book', 'archived': true}
          ]
        }),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
    await expectLater(
        manage.invoke({
          'changes': [
            {'id': 'missing', 'archived': true}
          ]
        }),
        throwsA(isA<AiFailure>()
            .having((e) => e.code, 'code', 'tool_data_unavailable')));
    expect(proposals, isEmpty);
    final mixed = await manage.invoke({
      'changes': [
        {'id': 'ready', 'archived': true},
        {'id': 'pending', 'archived': true},
      ]
    });
    expect(
        mixed, {'requiresConfirmation': true, 'count': 1, 'unchangedCount': 1});
    expect(proposals.single['args']['id'], 'pending');
    expect(app.db.latestSeq, before);
    expect(storedChat('pending')['archived'], isFalse);
    // A concurrent edit to the requested value must invalidate the old preview.
    app.db.db.execute(
        "UPDATE ai_sessions SET archived=1 WHERE session_id='pending'");
    await expectLater(
        apply(proposals.single, scope: key), throwsFormatException);
    grants.clear();
    await expectLater(
        manage.invoke({
          'changes': [
            {'id': 'ready', 'archived': true}
          ]
        }),
        throwsA(isA<AiFailure>().having((e) => e.code, 'code', 'tool_scope')));
    expect(proposals, hasLength(1));
  });

  test(
      'lookup can page through every result and draft large batches without dropping earlier plans',
      () async {
    for (var i = 0; i < 65; i++) {
      insertChat('batch-$i', book: key, tags: ['专题']);
    }
    final tools = <String, ReaderTool>{};
    final proposals = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        grants: {'search_chat_metadata', 'manage_chats'},
        proposals: proposals);
    final lookup = tools['search_chat_metadata']!;
    final found = <String>{};
    var offset = 0;
    for (var i = 0; i < 13; i++) {
      final result =
          await lookup.invoke({'query': '专题', 'offset': offset, 'limit': 5});
      expect(result['returned'], 5);
      expect(result['totalEntries'], 65);
      expect(result['hasMore'], i < 12);
      for (final item in result['items']) {
        expect(found.add(item['id']), isTrue);
      }
      if (i < 12) offset = result['nextOffset'];
    }
    expect(found, hasLength(65));
    final all = await lookup.invoke({'tag': '专题', 'limit': 100});
    expect(all['returned'], 65);
    expect(all['hasMore'], isFalse);
    expect(all.containsKey('nextOffset'), isFalse);
    expect((await lookup.invoke({'query': '长' * 8193}))['returned'], 0);

    final manage = tools['manage_chats']!;
    final items = [
      for (final k in found) {'id': k, 'archived': true}
    ];
    final start = app.db.latestSeq;
    for (final batch in [items.take(30).toList(), items.skip(30).toList()]) {
      final result = await manage.invoke({'changes': batch});
      expect(result, {'requiresConfirmation': true, 'count': batch.length});
    }
    final before = jsonEncode(proposals);
    await expectLater(
        manage.invoke({
          'changes': [items.first, items.first]
        }),
        throwsA(isA<ToolInputError>()));
    expect(jsonEncode(proposals), before);
    expect(proposals, hasLength(65));
    expect(app.db.latestSeq, start);
    await apply(proposals.first);
    await apply(proposals.last);
    expect(storedChat(found.first)['archived'], isTrue);
    expect(storedChat(found.last)['archived'], isTrue);
    expect(storedChat(found.elementAt(1))['archived'], isFalse);
  });

  test(
      'model pages through matching metadata then drafts separate chat changes and preserves transcripts',
      () async {
    for (var i = 0; i < 22; i++) {
      insertChat('target-${i.toString().padLeft(2, '0')}',
          book: key, tags: ['待办'], archived: i == 21);
    }
    insertChat('target-20a', book: other, tags: ['待办']);
    final tools = <String, ReaderTool>{}, drafts = <Json>[];
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        grants: {'search_chat_metadata', 'manage_chats'},
        proposals: drafts);
    var calls = 0;
    List<Json> receipts = [];
    final client = MockClient((request) async {
      final data = jsonDecode(utf8.decode(request.bodyBytes));
      expect(jsonEncode(data), isNot(contains('private')));
      final last = data['messages'].last;
      final previous = calls == 0 ? null : jsonDecode(last['content']);
      final args = {'tag': '待办', 'bookKey': key};
      String tool = 'search_chat_metadata';
      Json input = args;
      switch (++calls) {
        case 2:
          expect(previous['items'], hasLength(20));
          expect(previous['items'].first['id'], 'target-00');
          expect(previous['totalEntries'], 22);
          expect(previous['hasMore'], isTrue);
          expect(previous['nextOffset'], 20);
          input = {...args, 'offset': previous['nextOffset']};
        case 3:
          expect(previous['hasMore'], isFalse);
          expect(previous.containsKey('nextOffset'), isFalse);
          final matches = previous['items'];
          expect(matches.map((e) => e['id']), ['target-20', 'target-21']);
          expect(matches.first['bookKey'], key);
          expect(matches.first['updatedAtMs'], 123);
          expect(matches.first['bookTitle'], '山居手记 · 第 1 卷');
          tool = 'manage_chats';
          input = {
            'changes': [
              {
                'id': matches.first['id'],
                'title': '复习',
                'addTags': ['整理'],
                'removeTags': ['待办'],
                'archived': true
              },
              {'id': matches.last['id'], 'archived': false},
            ]
          };
        case 4:
          expect(previous, {'requiresConfirmation': true, 'count': 2});
          input = {'tag': '待办', 'untagged': true};
        case 5:
          expect(previous['code'], 'tool_input');
          expect(previous['instruction'], contains('untagged'));
          // A separate failed lookup cannot invalidate an already known ID.
          tool = 'manage_chats';
          input = {
            'changes': [
              {'id': 'target-01', 'title': '另一个提议'},
            ],
          };
        case 6:
          expect(previous, {'requiresConfirmation': true, 'count': 1});
          return http.Response(
              jsonEncode({
                'choices': [
                  {
                    'message': {'role': 'assistant', 'content': 'drafted'}
                  }
                ]
              }),
              200);
      }
      expect(data['tools'].map((t) => t['function']['name']), contains(tool));
      return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'tool_calls': [
                    {
                      'type': 'function',
                      'id': 'call-$calls',
                      'function': {'name': tool, 'arguments': jsonEncode(input)}
                    }
                  ]
                }
              }
            ]
          }),
          200,
          headers: {'content-type': 'application/json'});
    });
    await streamModel(client,
        provider: {
          'model': 'test',
          'apiKey': 'fixture',
          'baseUrl': 'http://localhost/v1'
        },
        systemPrompt: '',
        messages: const [
          {'role': 'user', 'content': '整理对话'}
        ],
        onDelta: (_) {},
        onToolSteps: (steps) => receipts = steps,
        tools: tools,
        stream: false);
    expect(calls, 6);
    expect(receipts.map((r) => r['status']),
        ['success', 'success', 'success', 'failed', 'success']);
    expect(drafts, hasLength(3));
    expect(receipts[1]['offset'], 20);
    expect(receipts[1]['returned'], 2);
    expect(jsonEncode(receipts), isNot(contains('待办')));
    expect(jsonEncode(drafts), isNot(contains('private')));
    expect(drafts.first['title'], contains('山居手记'));
    expect(drafts.first['title'], contains('target-20'));
    final old = storedChat('target-20');
    expect(old['archived'], false);
    expect(storedChat('target-21')['archived'], true);
    await apply(drafts.first);
    final edited = storedChat('target-20');
    expect(edited['archived'], true);
    expect(edited['customTitle'], '复习');
    expect(edited['customTags'], ['整理']);
    expect(edited['messages'], old['messages']);
    expect(storedChat('target-21')['archived'], true);
    await apply(drafts[1]);
    expect(storedChat('target-21')['archived'], false);
    expect(storedChat('target-01')['customTitle'], isNull);
    await apply(drafts.last);
    expect(storedChat('target-01')['customTitle'], '另一个提议');
    await expectLater(apply(drafts.first), throwsFormatException);
  });

  test(
      'chat drafts reject duplicate, stale and cross-book targets and accept pending old cards',
      () async {
    insertChat('a', book: key);
    insertChat('b', book: other);
    Json rename(String target) => {'id': target, 'title': '新标题'};
    await expectLater(
        draft(
            'manage_chats',
            {
              'changes': [rename('a'), rename('b')]
            },
            scope: key),
        throwsFormatException);
    await expectLater(
        draft('manage_chats', {
          'changes': [rename('a'), rename('a')]
        }),
        throwsFormatException);
    final cards = await draft('manage_chats', {
      'changes': [rename('a'), rename('b')]
    });
    app.db.db.execute(
        "UPDATE ai_sessions SET server_seq=server_seq+1 WHERE session_id='a'");
    await expectLater(apply(cards.first), throwsFormatException);
    final legacy = {...cards.last, 'title': '整理会话'}..remove('chatVersion');
    await apply(legacy);
    expect(storedChat('b')['customTitle'], '新标题');
  });

  test(
      'editing another legacy chat leaves messages, attachments and unrelated metadata untouched',
      () async {
    insertChat('legacy', tags: [
      '#旧标签',
      '  保留  '
    ], extra: {
      'updatedAt': null,
      'updatedAtMs': 100,
      'fieldUpdates': {'pinned': 321},
      'messages': [
        {
          'role': 'user',
          'content': 'private legacy',
          'upload': 'private attachment'
        }
      ],
      '_webMeta': [
        {
          'id': 'msg',
          'citations': ['private citation']
        }
      ],
    });
    final old = storedChat('legacy');
    final card = (await draft('manage_chats', {
      'changes': [
        {'id': 'legacy', 'archived': true}
      ]
    }))
        .single;
    expect(jsonEncode(card), isNot(contains('private')));
    await apply(card);
    final edited = storedChat('legacy');
    expect(edited['updatedAtMs'], greaterThan(100));
    expect(edited['customTags'], old['customTags']);
    expect(edited['fieldUpdates']['pinned'], 321);
    expect(edited['fieldUpdates']['archived'], isPositive);
    expect(edited['messages'], old['messages']);
    expect(edited['_webMeta'], old['_webMeta']);
    final tools = <String, ReaderTool>{};
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        grants: {'search_chat_metadata'},
        proposals: []);
    for (final tag in ['旧标签', '#旧标签', '＃旧标签']) {
      final result = await tools['search_chat_metadata']!.invoke({'tag': tag});
      expect(result['items'].single['id'], 'legacy');
    }
    await apply((await draft('manage_chats', {
      'changes': [
        {
          'id': 'legacy',
          'removeTags': ['旧标签']
        }
      ]
    }))
        .single);
    expect(storedChat('legacy')['customTags'], ['保留']);
    expect(storedChat('legacy')['messages'], old['messages']);
  });

  test(
      'rule pages keep chapter patterns private and restrict replacements to the active book',
      () async {
    app.db.db.execute("UPDATE books SET format='epub'");
    final tools = <String, ReaderTool>{};
    addProposalTools(tools,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: {'list_chapter_rules', 'list_cleanup_rules'},
        proposals: []);
    final keyword = '字' * 180;
    for (final k in [key, other]) {
      await apply(
          (await draft('cleanup_rule',
                  {'action': 'create', 'find': keyword, 'replacement': k},
                  scope: k))
              .single,
          scope: k);
    }
    final replacements =
        await tools['list_cleanup_rules']!.invoke({'query': keyword});
    expect(replacements['totalEntries'], 1);
    expect(replacements['items'].single['replacement'], key);
    for (var i = 0; i < 21; i++) {
      await apply(
          (await draft(
                  'chapter_rule',
                  {
                    'action': 'create',
                    'name': '分章 $i',
                    'pattern': '^private pattern $i'
                  },
                  scope: key))
              .single,
          scope: key);
    }
    final chapters = tools['list_chapter_rules']!;
    final first = await chapters.invoke({'query': '分章'});
    final second =
        await chapters.invoke({'query': '分章', 'offset': first['nextOffset']});
    expect(first['totalEntries'], 21);
    expect(second['hasMore'], false);
    final all = [...first['items'], ...second['items']];
    expect(all.map((e) => e['id']).toSet(), hasLength(21));
    expect(all.every((e) => e.length == 2 && e['name'] != null), isTrue);
    expect(jsonEncode(all), isNot(contains('private')));
    await expectLater(
        chapters.invoke({'bookKey': other}), throwsFormatException);
  });

  test(
      'EPUB rules validate expressions and cannot edit a replacement on a different book',
      () async {
    final sha = 'e' * 64;
    app.db.db.execute("UPDATE books SET format='epub',file_sha256=?", [sha]);
    await expectLater(
        draft(
            'chapter_rule', {'action': 'create', 'name': '空行', 'pattern': '.*'},
            scope: key),
        throwsFormatException);
    final chapter = (await draft('chapter_rule',
            {'action': 'create', 'name': '提纲', 'pattern': '^第.+章'},
            scope: key))
        .single;
    expect(chapter['rule']['sha'], sha);
    expect(chapter['rule']['kind'], 'chapters');
    app.db.db.execute(
        'UPDATE books SET file_sha256=? WHERE book_key=?', ['f' * 64, key]);
    await expectLater(apply(chapter, scope: key), throwsFormatException);
    app.db.db
        .execute('UPDATE books SET file_sha256=? WHERE book_key=?', [sha, key]);
    await apply(chapter, scope: key);
    expect(records('chapters').keys.single, chapter['rule']['id']);
    expect(records('chapters').values.single['pattern'], '^第.+章');
    await apply(
        (await draft('cleanup_rule',
                {'action': 'create', 'find': '广告', 'replacement': ''},
                scope: key))
            .single,
        scope: key);
    final item = records('replacements').keys.single;
    final args = {'action': 'update', 'id': item, 'translation': true};
    await expectLater(
        draft('cleanup_rule', args, scope: other), throwsFormatException);
    await apply((await draft('cleanup_rule', args, scope: key)).single,
        scope: key);
    expect(records('replacements').values.single['translation'], true);
  });
  test(
      'separate metadata grants reveal matching targets, not messages, disabled tools or cross-book rules',
      () async {
    app.db.db.execute("UPDATE books SET format='epub'");
    session['messages'] = [
      {'type': 'ai', 'content': 'private reply'}
    ];
    app.db.db.execute(
        'UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
        [jsonEncode(session), id]);
    final lookup = <String, ReaderTool>{};
    final proposals = <Json>[];
    addProposalTools(lookup,
        db: app.db,
        sessionId: id,
        grants: {'search_chat_metadata'},
        proposals: proposals);
    final result =
        await lookup['search_chat_metadata']!.invoke({'query': '保留'});
    expect((result['items'] as List).single['id'], id);
    expect(jsonEncode(result), isNot(contains('private reply')));
    expect(lookup, hasLength(1));
    for (final k in [key, other]) {
      await apply(
          (await draft('cleanup_rule',
                  {'action': 'create', 'find': k, 'replacement': '示例'},
                  scope: k))
              .single,
          scope: k);
    }
    await apply(
        (await draft('chapter_rule',
                {'action': 'create', 'name': '目录规则', 'pattern': '^第.+章'},
                scope: key))
            .single,
        scope: key);
    addProposalTools(lookup,
        db: app.db,
        sessionId: id,
        bookKey: key,
        grants: {'list_chapter_rules', 'list_cleanup_rules'},
        proposals: proposals);
    expect(
        ((await lookup['list_cleanup_rules']!.invoke({}))['items'] as List)
            .single['find'],
        key);
    expect(
        ((await lookup['list_chapter_rules']!.invoke({}))['items'] as List)
            .single['name'],
        '目录规则');
    expect(proposals, isEmpty);
  });
  test(
      'authenticated proposal API checks grant, revision, book, duplicate races and irreversible cancellation',
      () async {
    final dev =
        await app.auth.issueDeviceToken(deviceName: 'draft', platform: 'web');
    final httpd = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() => httpd.close(force: true));
    final rows = await draft(
        'apply_book_tags',
        {
          'changes': [
            {
              'action': 'set',
              'tags': ['活动']
            },
            {
              'action': 'set',
              'tags': ['取消']
            }
          ]
        },
        scope: key);
    session['bookKey'] = key;
    session['messages'] = [
      {'type': 'ai', 'content': '草稿'}
    ];
    session['_webMeta'] = [
      {'id': 'msg', 'proposals': rows}
    ];
    final seq = app.db.latestSeq;
    app.db.db.execute(
        'UPDATE ai_sessions SET payload_json=?,server_seq=? WHERE session_id=?',
        [jsonEncode(session), seq, id]);
    final url = Uri.parse('http://127.0.0.1:${httpd.port}/api/ai/proposals');
    Future<http.Response> send(Json patch) => http.post(url,
        headers: {
          'authorization': 'Bearer ${dev.token}',
          'x-anx-library': app.db.libraryId,
          'x-anx-generation': app.db.generation,
        },
        body: utf8.encode(jsonEncode({
          'sessionId': id,
          'bookKey': key,
          'revision': seq,
          'proposalId': rows.first['id'],
          'state': 'applied',
          'grant': 'apply_book_tags',
          ...patch
        })));
    for (final patch in [
      {'revision': seq + 1},
      {'bookKey': other},
      {'grant': 'manage_chats'},
      {'grant': null}
    ]) {
      expect((await send(patch)).statusCode, 409);
    }
    expect(app.db.getBook(key)!.tagKeys, isEmpty);
    final cancelled = await send(
        {'proposalId': rows.last['id'], 'state': 'cancelled', 'grant': null});
    expect(cancelled.statusCode, 200);
    final rev = jsonDecode(cancelled.body)['seq'];
    expect(
        (await send({'revision': rev, 'proposalId': rows.last['id']}))
            .statusCode,
        409);
    final results = await Future.wait([
      send({'revision': rev}),
      send({'revision': rev})
    ]);
    expect(results.map((r) => r.statusCode), unorderedEquals([200, 409]));
    expect(app.db.getBook(key)!.tagKeys, [SyncKeyBuilder.tagKey('活动')]);
    final current = app.db.db.select(
        'SELECT payload_json FROM ai_sessions WHERE session_id=?', [id]).single;
    final states = (jsonDecode(current['payload_json'] as String)['_webMeta']
            .first['proposals'] as List)
        .map((p) => p['state']);
    expect(states, ['applied', 'cancelled']);
  });
}
