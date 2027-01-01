import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/search/semantic_model.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/note_lookup.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

typedef _Map = Map<String, dynamic>;

void main() {
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> browser, peer;
  late String endpoint;
  late List<_Map> web, main;
  late List<String?> searchCredentials;
  late int webStatus, agentStatus;
  late bool noResults, unexpectedAgentTool;
  late List<String> decisions;
  late List<(_Map, String)> changes;
  late List<(String, _Map)> script;
  late FutureOr<void> Function() beforeTool;

  Future<Map<String, String>> visit(String name) async {
    final session =
        await app.auth.createWebSession(deviceName: name, userAgent: 'test');
    return {
      'cookie': app.auth
          .buildSetCookieHeader(session.sessionToken, isHttps: false)
          .split(';')
          .first,
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  }

  Future<String> call(String method, String path, _Map body,
      {bool other = false, int status = 200}) async {
    final res = await handle(Request(
        method, Uri.parse('http://127.0.0.1/api/$path'),
        headers: other ? peer : browser, body: jsonEncode(body)));
    final text = await res.readAsString();
    expect(res.statusCode, status, reason: '$path $text');
    return text;
  }

  Future<void> choice(_Map data, {String? chat}) async {
    final key = chat == null ? 'tool-defaults-v1' : 'chat-tools-v1.$chat';
    final previous = changes.where((r) => r.$2 == key).lastOrNull?.$1;
    await call(
        'PATCH',
        'web/state',
        {
          'updates': [
            {
              'key': key,
              'previous': previous == null ? null : jsonEncode(previous),
              'value': jsonEncode(data)
            }
          ]
        },
        other: true);
    changes.add((data, key));
  }

  Future<_Map> question(String id,
      {String? book,
      String scope = 'general',
      String text = '查阅渡口的公开资料'}) async {
    final q = {
      if (book != null) 'bookKey': book,
      'messages': [
        {'role': 'user', 'id': 'q', 'content': text},
      ]
    };
    final res = jsonDecode(await call('PUT', 'ai/sessions/$id', q));
    return {...q, 'sessionId': id, 'revision': res['seq'], 'scope': scope};
  }

  Future<String> send(_Map q, {int status = 200}) =>
      call('POST', 'ai/chat/stream', q, status: status);
  Future<void> edition(String key, String paragraph) async {
    final epub = Archive();
    for (final item in {
      'META-INF/container.xml':
          '<container><rootfiles><rootfile full-path="main.opf"/></rootfiles></container>',
      'main.opf':
          '<package><metadata/><manifest><item id="part" href="part.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="part"/></spine></package>',
      'part.xhtml': '<html><body><h1>第一章</h1><p>$paragraph</p></body></html>',
    }.entries) {
      epub.addFile(ArchiveFile.string(item.key, item.value));
    }
    final blob = await app.blobStore.putBytes(
        Uint8List.fromList(ZipEncoder().encode(epub)),
        kind: 'book',
        originalFileName: '$key.epub');
    app.db.registerBlob(blob);
    app.db.db.execute('''
      INSERT INTO books(book_key,title,author,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq,is_deleted)
      VALUES (?,?,?, ?,?,'epub','2025-03-01','','2025-03-02','','',1,?)
    ''', [key, '第$key册', '作者', blob.md5, blob.sha256, key == 'old' ? 1 : 0]);
  }

  Future<void> discussion(String book) async {
    final stamp = app.db.nextServerHlc(nodeId: 'fixture');
    await app.db.writeTxn(() {
      for (final part in {
        'reader': 'thought:v1:user:root',
        'assistant': 'thought:v1:ai:second:root',
        'bookmark': 'bookmark',
        'remark': 'highlight'
      }.entries) {
        app.db.upsertMergedNoteInTxn(
            SyncNoteRecord(
              noteKey: '$book-${part.key}',
              bookKey: book,
              cfi: 'epubcfi(/6/2[part]!/4/2/4/1:1)',
              type: part.value,
              content: '渡口摘录',
              chapter: '第一章',
              color: '66CCFF',
              styleHlc: stamp,
              readerNote: '${part.key}-$book',
              readerNoteHlc: stamp,
              createTimeIso: '2025-03-02',
              updateTimeIso: '2025-03-02',
              isDeleted: false,
              deleteHlc: stamp,
            ),
            sourceDevice: 'fixture');
      }
    });
  }

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('reader-search-scope-');
    app = AnxCloudApp(dataDir: dir.path);
    handle = app.buildHandler();
    final mock = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      await mock.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    browser = await visit('first');
    peer = await visit('second');
    endpoint = 'http://127.0.0.1:${mock.port}/search';
    main = [];
    web = [];
    searchCredentials = [];
    webStatus = agentStatus = 200;
    noResults = false;
    unexpectedAgentTool = false;
    decisions = [];
    script = [];
    changes = [];
    beforeTool = () {};
    mock.listen((req) async {
      final result = req.response;
      final decoded = jsonDecode(await utf8.decoder.bind(req).join()) as _Map;
      if (req.uri.path.startsWith('/search')) {
        web.add(decoded);
        searchCredentials.add(req.headers.value('authorization'));
        result.headers.contentType = ContentType.json;
        result.statusCode = webStatus;
        result.write(jsonEncode(webStatus != 200
            ? {'error': 'PRIVATE'}
            : {
                'results': [
                  if (!noResults)
                    {
                      'url': 'https://example.org/source',
                      'title': '检索结果',
                      'content': '合成公开片段'
                    }
                ]
              }));
      } else {
        main.add(decoded);
        result.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        final _Map delta;
        if (decoded['model'] == 'worker' && decisions.isNotEmpty) {
          delta = {'content': decisions.removeAt(0)};
        } else if (decoded['model'] == 'worker' && !unexpectedAgentTool) {
          result.statusCode = agentStatus;
          result.write('PRIVATE');
          await result.close();
          return;
        } else if (script.isNotEmpty) {
          final (tool, args) = script.removeAt(0);
          await beforeTool();
          delta = {
            'tool_calls': [
              {
                'index': 0,
                'type': 'function',
                'id': 'turn-${main.length}',
                'function': {'name': tool, 'arguments': jsonEncode(args)}
              }
            ]
          };
        } else {
          delta = {'content': '合成回答'};
        }
        result.write('data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': delta,
                  'finish_reason':
                      delta.containsKey('tool_calls') ? 'tool_calls' : 'stop'
                }
              ]
            })}\n\ndata: [DONE]\n\n');
      }
      await result.close();
    });
    await call('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'name': '测试',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
            'model': 'main'
          }
        ]
      },
      'search': {'baseUrl': endpoint, 'apiKey': 'local-fixture-private'}
    });
  });
  test(
      'latest news failure is recoverable, sanitized and retries only the failed read',
      () async {
    const sid = 'latest-synthetic';
    const old = 'first-network-search';
    final msg = {
      'role': 'user',
      'id': 'q-news',
      'content': '请联网查询渡口的最新消息，也可以用计算器和时间。'
    };
    final request = <String, dynamic>{
      'sessionId': sid,
      'scope': 'general',
      // The Web client pins the selected provider/model on every dispatch.
      'providerId': 'main',
      'model': 'main',
      'messages': [msg],
      'webSearch': endpoint,
      'grants': ['calculator', 'current_time', 'bookshelf_organize'],
    };
    webStatus = 429;
    script.add(('search_web', {'query': '渡口'}));
    final answer = await send({
      ...request,
      'submissionId': old,
      'sessionWrite': {
        'id': sid,
        'messages': [msg]
      },
      'initialTools': jsonEncode({'search_web': true, 'webSearch': endpoint}),
    });
    expect(answer, contains('search_429'), reason: answer);
    expect(answer, contains('没查到可核实'));
    expect(answer, isNot(contains('PRIVATE')));
    expect(answer, isNot(contains('合成回答')));
    expect(main, hasLength(2));
    final continuation = main.last['tools'] as List;
    expect(continuation.map((t) => t['function']['name']),
        ['calculator', 'current_time']);
    expect(jsonEncode(main.last), contains('search_429'));
    expect(web, hasLength(1));
    final first =
        jsonDecode(await call('GET', 'ai/turns?submissionId=$old', {}))['turns']
            .single;
    expect(first['status'], 'done');
    expect(first['error'], isNull);
    expect(answer, contains('event: done'));
    expect(answer, isNot(contains('event: error')));
    expect(first['canRetryReadOnly'], true);
    expect(first['session']['model'], 'main');
    expect(first['session']['serviceId'], 'main');
    expect(first['session']['modelSelection'], 'explicit');
    expect(first['session']['messages'], hasLength(2));
    final savedReply = first['session']['messages'].last;
    expect(savedReply['role'], 'assistant');
    expect(savedReply['content'], contains('没查到可核实'));
    expect(savedReply['content'], contains('限流'));
    expect(savedReply['toolSteps'].single['code'], 'search_429');
    expect(savedReply['toolSteps'].single['status'], 'failed');
    expect(jsonEncode(first),
        isNot(matches(RegExp('PRIVATE|local-fixture-private|/search'))));
    final retry = {
      ...request,
      'revision': first['revision'],
      'retryMessageId': savedReply['id'],
      'retryReadOnlyOf': old,
      'submissionId': 'repeat-the-failed-search'
    };
    await send({...retry, 'retryMessageId': 'q-news'}, status: 409);
    await send({...retry, 'retryReadOnlyOf': 'unverified-previous-reference'},
        status: 409);
    expect(main, hasLength(2));
    final privateRow = app.db.db.select(
        'SELECT retry_sealed, snapshot FROM ai_turns WHERE submission_id=?',
        [old]).single;
    expect(privateRow['retry_sealed'], isNotNull);
    expect(privateRow.values.join(), isNot(contains('渡口')));
    expect(jsonEncode(first), isNot(contains('retry_sealed')));
    final forbidden = await send({
      ...retry,
      'submissionId': 'revoked-read-only-query',
      'webSearch': null,
      'grants': ['bookshelf_organize'],
    });
    expect(forbidden, contains('tool_access_changed'), reason: forbidden);
    expect(web, hasLength(1));
    expect(main, hasLength(2));
    // The failed query is run by the server, no model call to invent new args.
    webStatus = 200;
    final result = await send(retry);
    expect(result, contains('event: done'), reason: result);
    expect(main, hasLength(3));
    expect(web, hasLength(2));
    expect(web.last, web.first);
    expect(main.last['tools'], isNull);
    expect(jsonEncode(main.last), contains('合成公开片段'));
    final current = jsonDecode(await call('GET',
            'ai/turns?submissionId=repeat-the-failed-search', {}))['turns']
        .single;
    expect(current['status'], 'done');
    // Rechecking adds a second version. It must not erase the first receipt.
    expect(current['session']['messages'], hasLength(3));
    expect(current['session']['messages'][1]['id'], savedReply['id']);
    expect(current['session']['messages'][1]['toolSteps'].single['code'],
        'search_429');
    expect(current['session']['messages'].last['parent'], 0);
    expect(current['session']['messages'].last['content'], '合成回答');
    expect(current['canRetryReadOnly'], false);
    expect(jsonEncode(main.last), isNot(contains('search_429')));
  });

  test('latest news and arithmetic retain the successful item in either order',
      () async {
    await choice({'search_web': true, 'calculator': true});
    webStatus = 429;
    for (final searchFirst in [true, false]) {
      final sid = 'mixed-batch-news-order-$searchFirst';
      final read = ('search_web', <String, dynamic>{'query': '渡口'});
      final calc = ('calculator', <String, dynamic>{'expression': '6*7'});
      script.addAll(searchFirst ? [read, calc] : [calc, read]);
      final beforeModel = main.length, beforeWeb = web.length;
      final messages = [
        {'role': 'user', 'id': 'q-mix', 'content': '请联网查渡口的最新消息，并使用计算器算 6*7。'}
      ];
      final answer = await send({
        'sessionId': sid,
        'scope': 'general',
        'messages': messages,
        'sessionWrite': {'id': sid, 'messages': messages},
        'submissionId': sid,
        'webSearch': endpoint,
        'grants': ['calculator'],
      });
      expect(answer, contains('event: done'), reason: answer);
      expect(answer, contains('没查到可核实'));
      expect(answer, contains('6*7 = 42'));
      expect(answer, isNot(contains('合成回答')));
      expect(answer, isNot(contains('PRIVATE')));
      expect(web.length - beforeWeb, 1);
      expect(main.length - beforeModel, 3);
      if (searchFirst) {
        final next = main[beforeModel + 1]['tools'] as List;
        expect(next.map((t) => t['function']['name']), ['calculator']);
        expect(main.last['tools'], isNull);
      }
      final outputs = (main.last['messages'] as List)
          .where((m) => m['role'] == 'tool')
          .map((m) => jsonDecode(m['content']));
      expect(outputs.where((o) => num.tryParse(o['result'].toString()) == 42),
          hasLength(1), reason: outputs.toString());
      expect(outputs.where((o) => o['code'] == 'search_429'), hasLength(1));
      final saved = jsonDecode(await call(
          'GET', 'ai/turns?submissionId=$sid', {}))['turns'].single;
      expect(saved['status'], 'done');
      expect(saved['canRetryReadOnly'], true);
      final reply = saved['session']['messages'].last;
      expect(reply['content'], contains('没查到可核实'));
      expect(reply['content'], contains('6*7 = 42'));
      expect(reply['content'], isNot(contains('合成回答')));
      final steps = reply['toolSteps'] as List;
      expect(steps, hasLength(2));
      expect(steps.singleWhere((s) => s['name'] == 'calculator')['result'], 42);
      expect(steps.singleWhere((s) => s['name'] == 'search_web')['code'],
          'search_429');
    }
  });

  test(
      'accepted draft and receipt commit once, concurrent next edits survive, hints contain no content',
      () async {
    const key = 'draft.["ai","",""]', draft = '已经发出的原草稿';
    const id = 'accepted-first-draft', sid = 'first-draft';
    final frames = <String>[];
    final events = app.eventBus
        .subscribe(currentSeq: 0, ignoreDevice: browser['x-anx-device'])
        .map(utf8.decode)
        .listen(frames.add);
    addTearDown(events.cancel);
    Future<void> patch(String? previous, String? next,
        {int status = 200}) async {
      await call(
          'PATCH',
          'web/state',
          {
            'updates': [
              {'key': key, 'previous': previous, 'value': next},
            ]
          },
          status: status);
    }

    Future<String?> current() async =>
        jsonDecode(await call('GET', 'web/state', {}))['entries'][key];
    await patch(null, draft);
    const msg = {'role': 'user', 'id': 'q-draft', 'content': draft};
    _Map submit(String submission, String session) => {
          'submissionId': submission,
          'sessionId': session,
          'scope': 'general',
          'messages': [msg],
          'submittedDraft': {'key': key, 'previous': draft},
          'sessionWrite': {
            'id': session,
            'messages': [msg]
          },
        };
    await send({
      ...submit(id, sid),
      'sessionWrite': {'id': sid, 'messages': []}
    }, status: 409);
    expect(await current(), draft);
    final answer = await send(submit(id, sid));
    expect(answer, contains('event: done'), reason: answer);
    expect(answer, contains('"draftConsumed":true'));
    expect(await current(), null);
    await send(submit('another-same-draft', 'other-chat'), status: 409);
    expect(main, hasLength(1));
    final turn =
        jsonDecode(await call('GET', 'ai/turns?submissionId=$id', {}))['turns']
            .single;
    expect(turn['draftConsumed'], true);
    await call(
        'POST', 'ai/turns/read', {'submissionId': id, 'seq': turn['seq']});
    await patch('wrong draft', 'stale', status: 409);
    await patch(draft, '下一条');
    expect(await current(), '下一条');
    expect(await send(submit(id, sid)), contains('"draftConsumed":true'));
    expect(main, hasLength(1));
    expect(await current(), '下一条');
    await patch('下一条', null);
    await patch(draft, '过时的下一条', status: 409);
    expect(await current(), null);
    final hints = frames.where((m) => m.contains('event: ai-turns')).toList();
    expect(hints, [
      for (final hint in ['changed', 'changed', 'read'])
        'event: ai-turns\ndata: $hint\n\n'
    ]);
  });

  test('atomic initial settings roll back with a rejected question', () async {
    final initial = app.db.webRevision;
    const id = 'failed-save-first-try';
    await send({
      'submissionId': id,
      'sessionId': 'atomic',
      'initialTools': '{"search_notes":true}',
      'sessionWrite': {
        'id': 'atomic',
        'messages': [
          {'role': 'assistant', 'id': 'forged', 'content': 'fake'}
        ]
      },
      'messages': [
        {'role': 'user', 'content': 'fake'}
      ]
    }, status: 409);
    expect(app.db.webRevision, initial);
    expect(jsonDecode(await call('GET', 'web/state', {}))['entries'],
        isNot(contains('chat-tools-v1.atomic')));
    expect(
        jsonDecode(await call('GET', 'ai/turns?submissionId=$id', {}))['turns'],
        isEmpty);
    expect(main, isEmpty);
  });

  test(
      'search probe pins the revision, fixed query, destination and key, never saves a draft',
      () async {
    final config = jsonDecode(await call('GET', 'services/config', {}));
    final draft = {'baseUrl': endpoint, 'apiKey': '', 'clearApiKey': false};
    final body = {'revision': config['revision'], 'draft': draft};
    await call('POST', 'services/test-search', {...body, 'revision': -1},
        status: 409);
    await call(
        'POST', 'services/test-search', {...body, 'query': 'private question'},
        status: 400);
    expect(web, isEmpty);
    final hit = jsonDecode(await call('POST', 'services/test-search', body));
    expect(hit, {'ok': true, 'credentialSent': true, 'returned': 1});
    noResults = true;
    final empty = jsonDecode(await call('POST', 'services/test-search', {
      ...body,
      'draft': {...draft, 'baseUrl': '$endpoint/new'}
    }));
    expect(empty, {'ok': true, 'credentialSent': false, 'returned': 0});
    await call('POST', 'services/test-search', {
      ...body,
      'draft': {...draft, 'clearApiKey': true}
    });
    webStatus = 429;
    final failure = await call(
        'POST',
        'services/test-search',
        {
          ...body,
          'draft': {...draft, 'apiKey': 'trial-only'}
        },
        status: 424);
    expect(failure, contains('search_429'));
    expect(failure,
        isNot(matches(RegExp('PRIVATE|trial-only|local-fixture-private'))));
    expect(searchCredentials,
        ['Bearer local-fixture-private', null, null, 'Bearer trial-only']);
    expect(web, everyElement({'query': 'EPUB', 'max_results': 1}));
    expect(main, isEmpty);
    expect(jsonDecode(await call('GET', 'services/config', {})), config);
  });

  test('an existing Tavily root needs no resave and the probe and chat use the same search path', () async {
    final root = Uri.parse(endpoint).origin;
    for (final spelling in [root, '$root/', endpoint]) {
      final result = jsonDecode(await call('PUT', 'services/config', {
        'search': {'baseUrl': spelling}
      }));
      expect(result['config']['search'], {'baseUrl': spelling, 'hasApiKey': true});
      final hit = jsonDecode(await call('POST', 'services/test-search', {
        'revision': result['config']['revision'],
        'draft': {'baseUrl': root, 'apiKey': '', 'clearApiKey': false},
      }));
      expect(hit, {'ok': true, 'credentialSent': true, 'returned': 1});
      expect(web.last, {'query': 'EPUB', 'max_results': 1});
      expect(main, isEmpty);
    }
    // A previous tab granted access to the origin before /search was explicit.
    final oldTurn = await question('same-web');
    await choice({'webSearch': root}, chat: 'same-web');
    script.add(('search_web', {'query': '渡口'}));
    final answer = await send({...oldTurn, 'webSearch': root});
    expect(answer, contains('event: done'), reason: answer);
    expect(web, hasLength(4));
    expect(web.last, {'query': '渡口', 'max_results': 5});
    expect(searchCredentials, everyElement('Bearer local-fixture-private'));
    expect(jsonEncode(main.last), contains('合成公开片段'));
    final moved = jsonDecode(await call('PUT', 'services/config', {
      'search': {'baseUrl': '$endpoint/custom'}
    }));
    expect(moved['config']['search']['hasApiKey'], false);
    await send({...await question('moved'), 'webSearch': root}, status: 409);
    expect(web, hasLength(4));
  });

  test('a rejected search gives an actionable reason without 502 or raw provider data', () async {
    final config = jsonDecode(await call('GET', 'services/config', {}));
    for (final (status, explanation) in [(405, 'POST'), (404, '/search'), (401, '未发送密钥')]) {
      webStatus = status;
      final error = await call('POST', 'services/test-search', {
        'revision': config['revision'],
        'draft': {'baseUrl': endpoint, 'apiKey': '', 'clearApiKey': status == 401},
      }, status: 424);
      expect(jsonDecode(error)['error'], 'search_$status');
      expect(error, contains(explanation));
      expect(error, isNot(matches(RegExp('PRIVATE|local-fixture-private'))));
    }
    expect(web, hasLength(3));
    expect(main, isEmpty);
    expect(searchCredentials.last, isNull);
  });

  Future<String> configureWebAgent() async {
    final url = endpoint.replaceFirst('/search', '/v1');
    await call('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'name': '测试',
            'protocol': 'openai',
            'baseUrl': url,
            'model': 'main',
            'models': ['worker']
          }
        ],
        'taskDefaults': {
          'webAgent': {'id': 'main', 'model': 'worker'}
        }
      }
    });
    await choice({'search_web': true});
    return url;
  }

  test(
      'a delegated malformed result and HTTP error are attributed to the agent only',
      () async {
    final url = await configureWebAgent();
    for (final (status, code, tool) in [
      (401, 'agent_401', false),
      (200, 'agent_format', false),
      (200, 'agent_format', true)
    ]) {
      agentStatus = status;
      unexpectedAgentTool = tool;
      script.add(('search_web', {'query': '渡口'}));
      if (tool) script.add(('search_web', {'query': 'PRIVATE'}));
      final answer = await send({
        ...await question('agent-$status-$tool'),
        'webSearch': endpoint,
        'webAgent': jsonEncode(['main', 'worker']),
        'webTarget': jsonEncode([url, 'openai']),
        'webDefault': true,
      });
      expect(answer, contains('event: done'), reason: answer);
      expect(answer, contains(code));
      expect(answer, isNot(contains('tool_denied')));
      expect(answer, isNot(contains('PRIVATE')));
      expect(jsonEncode(main.last), contains(code));
      expect(jsonEncode(main.last), isNot(contains('PRIVATE')));
      final saved = jsonDecode(await call('GET', 'ai/sessions', {}))['sessions']
          .singleWhere((s) => s['id'] == 'agent-$status-$tool');
      final receipt = saved['messages'].last['toolSteps'].single;
      if (status == 200) {
        expect(receipt['status'], 'success');
        expect(receipt['selectionIssue'], code);
        expect(receipt['details'].single['url'], 'https://example.org/source');
        expect(jsonEncode(main.last), contains('合成公开片段'));
      } else {
        expect(receipt['status'], 'failed');
        expect(receipt['selectionIssue'], isNull);
        expect(jsonEncode(main.last), isNot(contains('合成公开片段')));
      }
    }
    expect(web, hasLength(3));
    expect(web.every((req) => req['query'] == '渡口'), isTrue);
    expect(main.map((m) => m['model']), [
      for (var i = 0; i < 3; i++) ...['main', 'worker', 'main']
    ]);
  });

  for (final (label, decision, fallback) in [
    ('invalid', '{"select":[99]}', true),
    ('repeated', '{"query":"渡口"}', true),
    ('rejected', '{"select":[]}', false),
    ('valid', '{"select":[1]}', false),
  ]) {
    test('web selector after a second lookup preserves only real evidence ($label)', () async {
      final url = await configureWebAgent();
      script.add(('search_web', {'query': '渡口'}));
      decisions = ['{"query":"渡船"}', decision];
      final result = await send({
        ...await question('two-$label', text: '请联网搜索渡口的最新消息。'),
        'webSearch': endpoint,
        'webAgent': jsonEncode(['main', 'worker']),
        'webTarget': jsonEncode([url, 'openai']),
        'webDefault': true,
      });
      expect(result, contains('event: done'), reason: result);
      expect(result, isNot(contains('PRIVATE')));
      expect(web.map((req) => req['query']), ['渡口', '渡船']);
      expect(decisions, isEmpty);
      final saved = jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'].single;
      final reply = saved['messages'].last;
      final receipt = reply['toolSteps'].single;
      expect(receipt['status'], 'success');
      expect(receipt['selectionIssue'], fallback ? 'agent_format' : null);
      expect(receipt['executor'], 'agent');
      if (label == 'rejected') {
        expect(receipt['returned'], 0);
        expect(receipt['details'], isNull);
        expect(reply['content'], contains('未能核实'));
      } else {
        expect(receipt['returned'], 1);
        expect(receipt['details'].single['url'], 'https://example.org/source');
        expect(jsonEncode(main.last), contains('合成公开片段'));
        expect(reply['content'], '合成回答');
      }
      expect(main.where((m) => m['model'] == 'worker'), hasLength(2));
      expect(main.where((m) => m['model'] == 'main').length,
          label == 'rejected' ? 1 : 2);
    });
  }

  test(
      'search failure and zero hits stay distinct in the answer and saved receipts',
      () async {
    await choice({'search_web': true});
    for (final status in [200, 429]) {
      noResults = true;
      webStatus = status;
      script.add(('search_web', {'query': '渡口'}));
      final answer =
          await send({...await question('web-$status'), 'webSearch': endpoint});
      expect(answer, contains('event: done'), reason: answer);
      final saved = jsonDecode(await call('GET', 'ai/sessions', {}))['sessions']
          .singleWhere((s) => s['id'] == 'web-$status');
      final step = saved['messages'].last['toolSteps'].single;
      expect(step['status'], status == 200 ? 'success' : 'failed');
      if (status == 200) {
        expect(step['returned'], 0);
        expect(jsonEncode(main.last), contains('没有找到结果'));
      } else {
        expect(step['code'], 'search_429');
        expect(jsonEncode(main.last), contains('search_429'));
      }
      expect(jsonEncode(saved),
          isNot(matches(RegExp('PRIVATE|local-fixture-private'))));
    }
  });

  test(
      'self-check distinguishes discovery, execution, untested grants and blocked actions',
      () async {
    final grants = [
      'current_time',
      'calculator',
      'bookshelf_lookup',
      'search_chat_metadata',
      'create_book_note'
    ];
    await choice({'search_web': true, for (final id in grants) id: true});
    for (final (id, text) in [
      ('check-a', '你对你能访问的所有工具进行测试，并反馈结果给我。'),
      ('check-b', '测试你能访问的所有工具，并给出你的反馈。'),
    ]) {
      main.clear();
      script.add(('discover_tools', {'query': '书架、当前时间和计算'}));
      script.add(('calculator', {'expression': '6*7'}));
      final answer = await send({
        ...await question(id, text: text),
        'grants': grants,
        'webSearch': endpoint
      });
      expect(answer, contains('event: done'), reason: answer);
      expect(answer, contains('tool_confirmation'));
      expect(answer, contains('tool_untested'));
      expect(answer, contains('tool_external'));
      expect(answer, contains('"result":42'));
      expect((main.first['tools'] as List).map((t) => t['function']['name']),
          ['discover_tools', 'search_chat_metadata']);
      expect(jsonEncode(main[1]['tools']), contains('calculator'));
      expect(jsonEncode(main[1]['tools']),
          isNot(matches(RegExp('search_web|create_book_note'))));
    }
    expect(web, isEmpty);
    await send({
      ...await question('access', text: '你有哪些工具？'),
      'grants': grants,
      'webSearch': endpoint
    });
    expect(main.last['tools'], isNull);
    expect(jsonEncode(main.last['messages']), contains('not tested results'));
  });

  test('revocation of a non-search grant wins while awaiting the model',
      () async {
    await choice({'calculator': true});
    script.add(('calculator', {'expression': '6*7'}));
    beforeTool = () async {
      await choice({'calculator': false});
    };
    final answer = await send({
      ...await question('calc-off', text: '请计算 6*7'),
      'grants': ['calculator']
    });
    expect(answer, contains('event: error'));
    expect(answer, isNot(contains('"result":42')));
    expect(main, hasLength(1));
  });
  test(
      'web default, override, old endpoint and hard block all precede dispatch',
      () async {
    final q = await question('direct');
    final turn = {...q, 'webSearch': endpoint};
    await send(turn, status: 409);
    await choice({'search_web': true});
    await choice({'search_web': false}, chat: 'direct');
    await send(turn, status: 409);
    await choice({'webSearch': endpoint}, chat: 'direct');
    await choice({'search_web': false});
    await send(turn, status: 409);
    await choice({});
    expect(main, isEmpty);
    script.add(('search_web', {'query': '渡口'}));
    final answer = await send(turn);
    expect(answer, contains('event: done'), reason: answer);
    expect(main, hasLength(2));
    expect(web, [
      {'query': '渡口', 'max_results': 5}
    ]);
    expect(jsonEncode(main), isNot(contains('local-fixture-private')));
    expect(jsonEncode(main.last), contains('合成公开片段'));
    expect(answer, contains('"executor":"main"'));
    expect(answer, contains('https://example.org/source'));
    await choice({'search_web': true});
    expect(
        await send({
          ...await question('local', text: '不要联网，请只看看我写的这句话'),
          'webSearch': endpoint
        }),
        contains('event: done'));
    expect(jsonEncode(main.last), isNot(contains('search_web')));
    expect(web, hasLength(1));
  });
  test('revocation on another browser wins between dispatch and a tool call',
      () async {
    await choice({'search_web': true});
    script.add(('search_web', {'query': '渡口'}));
    beforeTool = () async {
      await choice({'search_web': false});
      await choice({
        'search_web': true,
        'changes': {'search_web': 'new-grant'}
      });
    };
    final answer =
        await send({...await question('revoked'), 'webSearch': endpoint});
    expect(answer, contains('搜索权限已变化'), reason: answer);
    expect(main, hasLength(1));
    expect(web, isEmpty);
  });
  test(
      'an unselected book cannot be queried through either authorized search tool',
      () async {
    await edition('A', '只允许这一册');
    await edition('B', '禁止读取的渡口段落');
    await discussion('B');
    await app.fts.reindexLibrary();
    await choice({'search_book': true, 'search_notes': true});
    for (final (name, grant) in [
      ('search_book', 'searchBook'),
      ('search_notes', 'searchNotes')
    ]) {
      main.clear();
      script.add((name, {'bookKey': 'B', 'query': '渡口'}));
      final result = await send(
          {...await question('scope-$grant', book: 'A'), grant: true});
      expect(result, contains('event: done'));
      expect(result, isNot(contains('event: error')));
      expect(result, contains('合成回答'));
      expect(result, contains('"code":"tool_scope"'));
      expect(result, contains('"status":"skipped"'));
      expect(main, hasLength(2));
      expect(main.last['tools'], isNull);
      final outcome = jsonDecode(main.last['messages'].last['content']);
      expect(outcome['status'], 'skipped');
      expect(outcome['code'], 'tool_scope');
      expect(jsonEncode([main, result]),
          isNot(matches(RegExp('禁止读取的渡口段落|reader-B|assistant-B'))));
    }
  });
  test(
      'tag dictionary and per-book assignments may not be substituted in either direction',
      () async {
    for (final grant in ['tags_list', 'books_tags_list']) {
      main.clear();
      await choice({grant: true});
      script.add((
        'query_tags',
        {
          if (grant == 'tags_list') 'bookKeys': ['A']
        }
      ));
      final result = await send({
        ...await question('scope-$grant', text: '查询标签'),
        'grants': [grant]
      });
      expect(result, contains('event: done'));
      expect(result, isNot(contains('event: error')));
      expect(result, contains('合成回答'));
      expect(result, contains('"code":"tool_scope"'));
      expect(result, contains('"status":"skipped"'));
      expect(main, hasLength(2));
      expect(main.last['tools'], isNull);
      final outcome = jsonDecode(main.last['messages'].last['content']);
      expect(outcome['status'], 'skipped');
      expect(outcome['code'], 'tool_scope');
    }
  });
  test('a current-position grant never permits a model-supplied chapter',
      () async {
    await edition('A', '受限的正文样本');
    await choice({'current_chapter_content': true});
    script.add(('read_chapter', {'href': 'epubcfi(/6/2[part]!)'}));
    final result = await send({
      ...await question('scope-chapter', text: '读取当前章节', book: 'A'),
      'currentCfi': 'epubcfi(/6/2[part]!/4/2/4/1:1)',
      'fileSha256': app.db.getBook('A')!.fileSha256,
      'grants': ['current_chapter_content']
    });
    expect(result, contains('event: done'));
    expect(result, isNot(contains('event: error')));
    expect(result, contains('合成回答'));
    expect(result, contains('"code":"tool_scope"'));
    expect(result, contains('"status":"skipped"'));
    expect(main, hasLength(2));
    expect(main.last['tools'], isNull);
    final outcome = jsonDecode(main.last['messages'].last['content']);
    expect(outcome['status'], 'skipped');
    expect(outcome['code'], 'tool_scope');
    expect(jsonEncode([main, result]), isNot(contains('受限的正文样本')));
  });
  test(
      'scope does not grant data and stale book or note permissions cannot be reused',
      () async {
    await edition('A', '秘密甲处夏潮');
    await edition('B', '秘密乙处渡船');
    await discussion('A');
    await discussion('B');
    await app.fts.reindexLibrary();
    for (final scope in ['library', 'whole_book', 'notes']) {
      final q = await question('s-$scope',
          scope: scope, book: scope == 'library' ? null : 'A');
      for (final id in ['searchBook', 'searchNotes']) {
        await send({...q, id: true}, status: 409);
      }
      await send(q);
      expect(
          jsonEncode(main.last),
          isNot(matches(
              RegExp('秘密|reader-A|assistant-A|search_book|search_notes'))));
    }
    await choice({'search_book': true, 'search_notes': true});
    final q = await question('selected', book: 'A');
    await send({...q, 'searchBook': true, 'fileSha256': 'stale'}, status: 409);
    await send({
      ...q,
      'otherBooks': [
        {'bookKey': 'B', 'fileSha256': app.db.getBook('B')!.fileSha256}
      ]
    }, status: 400);
    await choice({'search_notes': false}, chat: 'selected');
    await send({...q, 'searchNotes': true}, status: 409);
    script.add(('search_book', {'bookKey': 'B', 'query': '渡船'}));
    final answer = await send({
      ...q,
      'searchBook': true,
      'otherBooks': [
        {'bookKey': 'B', 'fileSha256': app.db.getBook('B')!.fileSha256}
      ]
    });
    expect(answer, contains('event: done'), reason: answer);
    expect(jsonEncode(main.last), contains('秘密乙处'));
    expect(jsonEncode(main.last),
        isNot(matches(RegExp('秘密甲处|reader-B|assistant-B|search_notes'))));
  });
  test(
      'library notes attribute speakers and separate identical floor IDs at the same CFI',
      () async {
    for (final key in ['A', 'B', 'old']) {
      await edition(key, '渡口$key');
      await discussion(key);
    }
    final notes = NoteLookup.library(app.db, [], check: () {});
    final all = await notes.tool.invoke({});
    expect(all['total'], 8);
    expect(jsonEncode(all), isNot(contains('reader-old')));
    final thread = await notes.tool.invoke({'thread': 'B-reader'});
    expect(thread['notes'].map((row) => row['author']), ['读者想法', 'AI 回复']);
    expect(thread['notes'].every((row) => row['bookKey'] == 'B'), true);
    expect((await notes.tool.invoke({'kind': 'thoughts'}))['total'], 2);
    await choice({'search_notes': true});
    script.add(('search_notes', {'query': '渡口'}));
    final answer = await send(
        {...await question('notes', scope: 'library'), 'searchNotes': true});
    expect(answer, contains('event: done'), reason: answer);
    final prompt = jsonEncode(main.last);
    expect(prompt, contains('assistant-B'));
    expect(prompt, contains('reader-A'));
    expect(prompt, isNot(matches(RegExp('search_book|reader-old'))));
  });
  test(
      'an enabled model automatically supplies semantic-only and combined book results',
      () async {
    await edition('A', '下雨出门带一把伞防止淋湿。');
    final model = SemanticModel.bge.key;
    await app.fts.semantics.change('select', model);
    await app.fts.semantics.change('build', model);
    await app.fts.semantics.idle;
    expect(await app.fts.semantics.ready('A', model), true);
    await choice({'search_book': true});
    for (final mode in ['semantic', 'hybrid', 'library']) {
      if (mode == 'hybrid') await app.fts.indexBookIfNeeded('A');
      final library = mode == 'library';
      final q = await question(mode,
          book: library ? null : 'A',
          scope: library ? 'library' : 'whole_book');
      script.add(('search_book', {'query': '一把伞'}));
      final answer = await send({...q, 'searchBook': true});
      expect(answer, contains('event: done'), reason: answer);
      final tool = jsonDecode(main.last['messages'].last['content']);
      expect(tool['retrieval'], library ? 'hybrid' : mode,
          reason: '$mode: $tool');
      expect(tool['indexStatus'], 'ready');
      expect(tool['passages'].first['excerpt'], contains('防止淋湿'));
    }
  },
      skip: Platform.environment['ANX_LOCAL_MODELS_DIR'] == null
          ? 'Use the offline semantic fixture.'
          : false);
}
