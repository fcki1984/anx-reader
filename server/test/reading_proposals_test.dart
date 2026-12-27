import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:test/test.dart';
import 'package:http/http.dart' as http;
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
      final args = {
        'kind': kind,
        'name': '导读',
        'action': 'create',
        'instructions': '私人原文'
      };
      await apply((await draft('companion_catalog', args)).single);
      final update = (await draft('companion_catalog',
              {...args, 'action': 'edit', 'instructions': '修改内容'}))
          .single;
      expect(jsonEncode(update), isNot(contains('私人原文')));
      await apply(update);
      expect(records('${kind}s').values.single['body'], '修改内容');
      await apply((await draft('companion_catalog',
              {'kind': kind, 'action': 'delete', 'name': '导读'}))
          .single);
      expect(records('${kind}s'), isEmpty);
    }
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
