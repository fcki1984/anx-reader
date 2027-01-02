import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:anx_cloud_server/services/reading_proposals.dart';
import 'package:anx_cloud_server/services/search_permissions.dart';
import 'package:anx_cloud_server/services/shelf_cabinets.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer server;
  late http.Client client;
  late String base;
  late Map<String, String> headers;
  late String bookKey;
  late String epubKey;

  const cases = <String, (Map<String, dynamic>, String?)>{
    'manage_chats': (
      {
        'changes': [
          {'title': 'synthetic confirmed title'}
        ]
      },
      null,
    ),
    'bookshelf_organize': (
      {
        'changes': [
          {'action': 'move', 'name': 'synthetic confirmed shelf'}
        ]
      },
      'comic',
    ),
    'apply_book_tags': (
      {
        'changes': [
          {
            'action': 'set',
            'tags': ['synthetic confirmed tag']
          }
        ]
      },
      'comic',
    ),
    'create_book_note': (
      {'note': 'synthetic confirmed note', 'excerpt': 'synthetic excerpt'},
      'epub',
    ),
    'companion_catalog': (
      {
        'kind': 'role',
        'action': 'create',
        'name': 'synthetic confirmed role',
        'instructions': 'synthetic instruction',
      },
      null,
    ),
    'personal_memory': (
      {'action': 'add', 'text': 'synthetic confirmed memory'},
      null,
    ),
    'chapter_rule': (
      {
        'action': 'create',
        'name': 'synthetic confirmed chapter',
        'pattern': r'^synthetic chapter$',
      },
      'epub',
    ),
    'cleanup_rule': (
      {
        'action': 'create',
        'find': 'synthetic-only advertisement',
        'replacement': '',
      },
      'epub',
    ),
  };

  setUp(() async {
    root = await Directory.systemTemp.createTemp('proposal-permissions-');
    app = AnxCloudApp(dataDir: '${root.path}/cloud');
    await seedShelf(app, count: 1);
    bookKey = comicKey(1);
    epubKey =
        'md5:${DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(32, '0')}';
    final stamp = app.db.nextServerHlc(nodeId: 'fixture');
    await app.db.writeTxn(() => app.db.upsertMergedBookInTxn(
          SyncBookRecord(
            bookKey: epubKey,
            fileMd5: epubKey.substring(4),
            title: 'Synthetic EPUB',
            author: 'fixture',
            coverPath: '',
            filePath: 'synthetic.epub',
            rating: 0,
            groupKey: 'group:root',
            createTimeIso: '2026-01-01T00:00:00Z',
            metaHlc: stamp,
            lastReadPosition: '',
            readingPercentage: 0,
            progressUpdateTimeIso: '2026-01-01T00:00:00Z',
            progressHlc: stamp,
            isDeleted: false,
            deleteHlc: stamp,
          ),
          sourceDevice: 'fixture',
          formatOverride: 'epub',
        ));
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    client = http.Client();
    final device = await app.auth.issueDeviceToken(
        deviceName: 'synthetic proposal test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
    base = 'http://127.0.0.1:${server.port}';
  });

  tearDown(() async {
    await server.close(force: true);
    client.close();
    await app.close();
    await root.delete(recursive: true);
  });

  Future<http.Response> send(String method, String path, [Object? body]) async {
    final request = http.Request(method, Uri.parse('$base/api/$path'))
      ..headers.addAll(headers);
    if (body != null) request.body = jsonEncode(body);
    return http.Response.fromStream(await client.send(request));
  }

  String newSessionId(String tool, String phase) =>
      'proposal-$tool-$phase-${DateTime.now().microsecondsSinceEpoch}';

  Future<Map<String, dynamic>> prepare(
      String tool, String phase, Map<String, dynamic> args,
      {String? scope}) async {
    final id = newSessionId(tool, phase);
    app.db.db.execute('''
      INSERT INTO web_state(state_key,state_value,revision,session_id)
      VALUES(?,?,1,?)
    ''', [
      'chat-tools-v1.$id',
      jsonEncode({tool: true}),
      id
    ]);
    final seedResponse = await send('PUT', 'ai/sessions/$id', {
      'messages': [
        {'role': 'user', 'id': 'seed-question', 'content': 'synthetic question'}
      ],
    });
    expect(seedResponse.statusCode, 200, reason: seedResponse.body);
    final revision = (jsonDecode(seedResponse.body)['seq'] as int);
    final session = <String, dynamic>{
      'id': id,
      if (scope != null) 'bookKey': scope,
      'title': 'Synthetic proposal $tool $phase',
      'createdAtMs': DateTime.now().millisecondsSinceEpoch,
      'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
      'createdAt': DateTime.now().millisecondsSinceEpoch,
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
      'messages': [
        {'type': 'ai', 'content': 'Synthetic pending proposal.'}
      ],
      '_webMeta': [
        {'id': 'assistant-$phase', 'proposals': <Document>[]},
      ],
    };
    app.db.db.execute(
        'UPDATE ai_sessions SET title=?,payload_json=? WHERE session_id=?',
        [session['title'], jsonEncode(session), id]);
    final grants = <String>{tool};
    final proposals = <Document>[];
    final tools = <String, ReaderTool>{};
    addProposalTools(
      tools,
      db: app.db,
      sessionId: id,
      grants: grants,
      proposals: proposals,
      bookKey: scope,
      currentCfi: scope == null ? null : 'epubcfi(/6/2!/4/2/4/1:1)',
    );
    expect(tools, contains(tool), reason: '$tool/$phase should be offered');
    await tools[tool]!.invoke(args);
    expect(proposals, hasLength(1));
    proposals.single['_grant'] = SearchPermissions(app.db,
            session: id,
            webVisit: false,
            books: false,
            notes: false,
            webEndpoint: null)
        .proposalGrant(tool);
    expect(proposals.single['_grant'], isNotNull);

    session['_webMeta'][0]['proposals'] = proposals;
    app.db.db.execute(
        'UPDATE ai_sessions SET payload_json=? WHERE session_id=?',
        [jsonEncode(session), id]);
    return {
      'tool': tool,
      'sessionId': id,
      'bookKey': scope,
      'proposalId': proposals.single['id'],
      'args': args,
      'revision': revision,
    };
  }

  Map<String, dynamic> dataSnapshot({String? sessionId}) => {
        'book': {
          'tags': app.db.getBook(bookKey)!.tagKeys.toList()..sort(),
          'group': app.db.getBook(bookKey)!.record.groupKey,
        },
        'notes': app.db.listNotes(bookKey: epubKey).length,
        for (final kind in [
          'roles',
          'skills',
          'memories',
          'chapters',
          'replacements'
        ])
          kind: app.db.getReadingDataRecords(kind)['records'],
        if (sessionId != null)
          'sessionTitle': (jsonDecode(app.db.db.select(
                  'SELECT payload_json FROM ai_sessions WHERE session_id=?',
                  [sessionId]).single['payload_json'] as String)
              as Map)['customTitle'],
      };

  Future<http.Response> mark(
    Map<String, dynamic> item,
    String state, {
    int? revision,
    bool includeGrant = true,
  }) =>
      send('POST', 'ai/proposals', {
        'sessionId': item['sessionId'],
        'proposalId': item['proposalId'],
        'state': state,
        'revision': revision ?? item['revision'],
        if (item['bookKey'] != null) 'bookKey': item['bookKey'],
        if (state == 'applied' && includeGrant) 'grant': item['tool'],
      });

  Document stored(String sessionId) => jsonDecode(app.db.db.select(
      'SELECT payload_json FROM ai_sessions WHERE session_id=?',
      [sessionId]).single['payload_json'] as String) as Document;

  String? scopeFor(String? kind) => switch (kind) {
        'comic' => bookKey,
        'epub' => epubKey,
        _ => null,
      };

  test(
      'mixed cabinet and folder batch requires a live grant and one confirmation',
      () async {
    const tool = 'bookshelf_organize';
    final args = {
      'atomic': true,
      'changes': [
        {'action': 'createFolder', 'name': '普通合集'},
        {'action': 'createCabinet', 'name': '资料柜'},
        {'action': 'addToCabinet', 'name': '资料柜', 'bookKey': epubKey}
      ]
    };
    final cabinets = ShelfCabinets(app.db);
    final revision = cabinets.revision;
    final cancelled = await prepare(tool, 'cancel', args);
    expect((await mark(cancelled, 'cancelled')).statusCode, 200);
    final revoked = await prepare(tool, 'revoke', args);
    app.db.db.execute(
        'UPDATE web_state SET state_value=?,revision=revision+1 WHERE state_key=?',
        [
          jsonEncode({tool: false}),
          'chat-tools-v1.${revoked['sessionId']}'
        ]);
    expect((await mark(revoked, 'applied')).statusCode, 409);
    final active = await prepare(tool, 'confirm', args);
    expect(cabinets.revision, revision);
    expect(app.db.db.select('SELECT * FROM shelf_cabinets'), isEmpty);
    expect(app.db.listGroups().where((g) => g.name == '普通合集'), isEmpty);
    final response = await mark(active, 'applied');
    expect(response.statusCode, 200, reason: response.body);
    expect(cabinets.revision, revision + 1);
    expect(
        app.db.db
            .select('SELECT book_key FROM shelf_places')
            .single['book_key'],
        epubKey);
    expect(app.db.listGroups().where((g) => g.name == '普通合集'), hasLength(1));
    final again = await mark(active, 'applied',
        revision: jsonDecode(response.body)['seq']);
    expect(again.statusCode, 409);
    expect(cabinets.revision, revision + 1);
  });

  for (final entry in cases.entries) {
    final tool = entry.key;
    final args = entry.value.$1;

    test('$tool can cancel while granted without applying its write', () async {
      final scoped = scopeFor(entry.value.$2);
      final item = await prepare(tool, 'cancel', args, scope: scoped);
      final before = jsonEncode(dataSnapshot(sessionId: item['sessionId']));
      final response = await mark(item, 'cancelled', includeGrant: false);
      expect(response.statusCode, 200, reason: response.body);
      expect(stored(item['sessionId'])['_webMeta'][0]['proposals'][0]['state'],
          'cancelled');
      expect(jsonEncode(dataSnapshot(sessionId: item['sessionId'])), before,
          reason: '$tool cancellation must be read-only');
    });

    test('$tool rejects confirmation after cloud grant revocation', () async {
      final scoped = scopeFor(entry.value.$2);
      final item = await prepare(tool, 'revoke', args, scope: scoped);
      final before = jsonEncode(dataSnapshot(sessionId: item['sessionId']));
      app.db.db.execute(
          'UPDATE web_state SET state_value=?,revision=revision+1 WHERE state_key=?',
          [
            jsonEncode({tool: false}),
            'chat-tools-v1.${item['sessionId']}'
          ]);
      final response = await mark(item, 'applied');
      expect(response.statusCode, 409,
          reason: '$tool must recheck the cloud grant at confirmation');
      expect(stored(item['sessionId'])['_webMeta'][0]['proposals'][0]['state'],
          'pending');
      expect(jsonEncode(dataSnapshot(sessionId: item['sessionId'])), before,
          reason: '$tool revoked proposal must not write');
    });

    test('$tool confirms once and refuses a repeated confirmation', () async {
      final scoped = scopeFor(entry.value.$2);
      final item = await prepare(tool, 'apply', args, scope: scoped);
      final before = jsonEncode(dataSnapshot(sessionId: item['sessionId']));
      final applied = await mark(item, 'applied');
      expect(applied.statusCode, 200, reason: '$tool: ${applied.body}');
      final after = jsonEncode(dataSnapshot(sessionId: item['sessionId']));
      expect(after, isNot(before), reason: '$tool should apply its proposal');
      final appliedRevision = (jsonDecode(applied.body) as Map)['seq'] as int;
      final repeated = await mark(item, 'applied', revision: appliedRevision);
      expect(repeated.statusCode, 409,
          reason: '$tool proposal must not apply twice');
      expect(jsonEncode(dataSnapshot(sessionId: item['sessionId'])), after,
          reason: '$tool repeat confirmation must not write twice');
      expect(stored(item['sessionId'])['_webMeta'][0]['proposals'][0]['state'],
          'applied');
    });
  }
}
