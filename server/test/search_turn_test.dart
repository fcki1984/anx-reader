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
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef _Map = Map<String, dynamic>;

void main() {
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> browser, peer;
  late String endpoint;
  late String finalReply;
  late List<_Map> web, main;
  late List<String?> searchCredentials;
  late int webStatus, agentStatus;
  late bool noResults, unexpectedAgentTool;
  late List<String> decisions;
  late List<(_Map, String)> changes;
  late List<(String, _Map)> script;
  late FutureOr<void> Function() beforeTool;
  Future<void> Function()? rejectTemperature;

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
    finalReply = '合成回答';
    changes = [];
    beforeTool = () {};
    rejectTemperature = null;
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
        if (decoded['model'] == 'worker' && rejectTemperature != null) {
          expect(decoded, contains('temperature'));
          await rejectTemperature!();
          rejectTemperature = null;
          result.statusCode = 400;
          result.write(
              '{"error":{"param":"temperature","code":"unsupported_parameter"}}');
          await result.close();
          return;
        }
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
          delta = {'content': finalReply};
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
      'initialTools': jsonEncode({
        'search_web': true,
        'webSearch': endpoint,
        for (final id in request['grants'] as List) id: true,
      }),
    });
    expect(answer, contains('search_429'), reason: answer);
    expect(answer, isNot(contains('PRIVATE')));
    expect(answer, contains('合成回答'));
    expect(main, hasLength(2));
    final continuation = main.last['tools'] as List;
    expect(continuation, main.first['tools']);
    expect(
        continuation.map((t) => t['function']['name']),
        unorderedEquals([
          'calculator',
          'current_time',
          'bookshelf_organize',
          'search_web'
        ]));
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
    expect(savedReply['content'], '合成回答');
    expect(savedReply['toolSteps'].single['message'], contains('限流'));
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

  for (final sameQuery in [true, false]) {
    test(
        'a successful retry clears only the matching failed lookup (same: $sameQuery)',
        () async {
      await choice({'search_web': true});
      const sid = 'search-recovery-session';
      const id = 'search-recovery-turn';
      final messages = [
        {'role': 'user', 'id': 'q', 'content': '查一下渡口的公开资料。'}
      ];
      var issued = 0;
      beforeTool = () {
        webStatus = ++issued == 1 ? 429 : 200;
      };
      script.addAll([
        ('search_web', {'query': '渡口'}),
        ('search_web', {'query': sameQuery ? '渡口' : '渡船'}),
      ]);
      final result = await send({
        'sessionId': sid,
        'submissionId': id,
        'sessionWrite': {'id': sid, 'messages': messages},
        'messages': messages,
        'webSearch': endpoint,
      });
      expect(result, contains('event: done'), reason: result);
      expect(web.map((m) => m['query']), ['渡口', sameQuery ? '渡口' : '渡船']);
      final turn = jsonDecode(
              await call('GET', 'ai/turns?submissionId=$id', {}))['turns']
          .single;
      final steps = turn['session']['messages'].last['toolSteps'] as List;
      expect(steps.map((s) => s['status']), ['failed', 'success']);
      expect(steps.first['code'], 'search_429');
      expect(steps.last['details'].single['url'], 'https://example.org/source');
      expect(turn['canRetryReadOnly'], !sameQuery);
      expect(turn['retryToolNames'] ?? [], sameQuery ? [] : ['search_web']);
    });
  }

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
      expect(answer, contains('合成回答'));
      expect(answer, contains('search_429'));
      expect(answer, contains('"result":42'));
      expect(answer, isNot(contains('PRIVATE')));
      expect(web.length - beforeWeb, 1);
      expect(main.length - beforeModel, 3);
      final tools = main[beforeModel]['tools'] as List;
      expect(tools.map((t) => t['function']['name']),
          unorderedEquals(['calculator', 'search_web']));
      expect(main[beforeModel + 1]['tools'], tools);
      expect(main.last['tools'], tools);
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
      expect(reply['content'], '合成回答');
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

  Future<String> configureSearchAgent({bool book = false}) async {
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
          (book ? 'bookAgent' : 'webAgent'): {'id': 'main', 'model': 'worker'}
        }
      }
    });
    await choice({(book ? 'search_book' : 'search_web'): true});
    return url;
  }

  for (final book in [false, true]) {
    test(
        'search worker isolates edited questions and answer versions (book: $book)',
        () async {
      const sid = 'worker-branches';
      const trail = '12345678901234567890123456789012';
      final url = await configureSearchAgent(book: book);
      if (book) {
        await edition('A', '渡船甲 渡船乙 渡船丙 渡船丁 渡船戊 渡船己 渡船庚');
        await app.fts.reindexLibrary();
      }
      _Map? current;
      Future<List> search(String tag,
          {String? edit, int? tip, String? retry}) async {
        final saved = current;
        final id = 'submission-for-scope-${tag.codeUnitAt(0)}';
        final old = (saved?['messages'] as List?) ?? [];
        final message = {'role': 'user', 'id': 'q-$tag', 'content': '查阅渡船$tag'};
        script.add((book ? 'search_book' : 'search_web', {'query': '渡船$tag'}));
        decisions.add('{"select":[1]}');
        final answer = await send({
          'sessionId': sid,
          'scope': book ? 'whole_book' : 'general',
          'submissionId': id,
          'providerId': 'main',
          'model': 'main',
          if (saved != null) 'revision': saved['revision'],
          'messages': [message],
          if (retry != null)
            'retryMessageId': retry
          else
            'sessionWrite': {
              'id': sid,
              if (book) 'bookKey': 'A',
              'messages': [...old, message],
              if (saved != null) ...{
                'revision': saved['revision'],
                'continueFrom': tip ?? old.length - 1,
              },
              if (edit != null) 'editMessageId': edit,
            },
          if (book) ...{
            'bookKey': 'A',
            'searchBook': true,
            'bookAgent': jsonEncode(['main', 'worker']),
            'bookTarget': jsonEncode([url, 'openai']),
            'bookDefault': true,
            'bookTrail': trail,
          } else ...{
            'webSearch': endpoint,
            'webAgent': jsonEncode(['main', 'worker']),
            'webTarget': jsonEncode([url, 'openai']),
            'webDefault': true,
            'webTrail': trail,
          }
        });
        expect(answer, contains('event: done'), reason: answer);
        final data =
            jsonDecode(await call('GET', 'ai/turns?submissionId=$id', {}));
        current = data['turns'].single['session'];
        final worker = main.where((m) => m['model'] == 'worker').last;
        final input = jsonDecode(worker['messages'].last['content']);
        expect(input['task'], '渡船$tag');
        if (input['previousSearches'].isEmpty) {
          expect(input['previousSources'], isEmpty);
          expect(input['previousTask'], isNull);
        }
        return input['previousSearches'];
      }

      expect(await search('甲'), isEmpty);
      expect(await search('乙', edit: 'q-甲'), isEmpty);
      final originalAnswer = current!['messages'].last['id'] as String;
      expect(await search('丙'), ['渡船乙']);
      expect(await search('丁', tip: 1), isEmpty);
      expect(await search('戊', tip: 5), ['渡船乙', '渡船丙']);
      expect(await search('己', retry: originalAnswer), isEmpty);
      expect(await search('庚'), isEmpty);
    });
  }

  test(
      'web workers receive public terms and results only, even after a local lookup',
      () async {
    final url = await configureSearchAgent();
    await choice({'search_web': true, 'search_notes': true});
    await edition('A', '本书秘密原文');
    await discussion('A');
    script.addAll([
      ('search_notes', {'query': '渡口'}),
      ('search_web', {'query': 'public bibliography'}),
    ]);
    decisions = ['{"select":[1]}'];
    final answer = await send({
      ...await question('mixed-private',
          book: 'A', text: '私密问题，参考附带的选文和笔记，另查公开书目。'),
      'selectedText': '私密选文',
      'selectedCfi': 'epubcfi(/6/2[part]!)',
      'searchNotes': true,
      'webSearch': endpoint,
      'webAgent': jsonEncode(['main', 'worker']),
      'webTarget': jsonEncode([url, 'openai']),
      'webDefault': true,
    });
    expect(answer, contains('event: done'), reason: answer);
    expect(web, [
      {'query': 'public bibliography', 'max_results': 5}
    ]);
    final worker = main.singleWhere((m) => m['model'] == 'worker');
    expect(worker['tools'], isNull);
    expect(jsonEncode(worker), contains('public bibliography'));
    expect(jsonEncode(worker), contains('合成公开片段'));
    for (final secret in ['私密问题', '私密选文', 'reader-A', 'assistant-A', '渡口摘录']) {
      expect(jsonEncode(main.last), contains(secret));
      expect(jsonEncode([worker, web]), isNot(contains(secret)));
    }
    expect(main.last['tools'], main.first['tools']);
  });

  for (final revoke in [false, true]) {
    test(
        'recheck delegated search before retrying without temperature, revoke=$revoke',
        () async {
      final url = await configureSearchAgent();
      script.add(('search_web', {'query': '渡口'}));
      rejectTemperature = () async {
        if (revoke) await choice({'search_web': false});
      };
      decisions = ['{"select":[1]}'];
      final answer = await send({
        ...await question('delegated-temperature-$revoke'),
        'webSearch': endpoint,
        'webAgent': jsonEncode(['main', 'worker']),
        'webTarget': jsonEncode([url, 'openai']),
        'webDefault': true,
      });
      final calls =
          main.where((request) => request['model'] == 'worker').toList();
      expect(calls, hasLength(revoke ? 1 : 2), reason: answer);
      expect(web, hasLength(1));
      if (revoke) {
        expect(answer, contains('event: error'));
        expect(main.map((m) => m['model']), ['main', 'worker']);
      } else {
        expect(calls.last.containsKey('temperature'), isFalse);
        expect(answer, contains('event: done'));
        expect(jsonEncode(main.last), contains('合成公开片段'));
      }
    });
  }

  test(
      'a delegated malformed result and HTTP error are attributed to the agent only',
      () async {
    final url = await configureSearchAgent();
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

  for (final (label, decision, anotherRound) in [
    ('invalid', '{"select":[99]}', true),
    ('repeated', '{"query":"渡口"}', true),
    ('rejected', '{"select":[]}', false),
    ('valid', '{"select":[1]}', false),
  ]) {
    test(
        'web selector after a second lookup preserves only real evidence ($label)',
        () async {
      final url = await configureSearchAgent();
      script.add(('search_web', {'query': '渡口'}));
      decisions = [
        '{"query":"渡船"}',
        decision,
        if (anotherRound) '{"select":[1]}'
      ];
      final result = await send({
        ...await question('two-$label', text: '请联网搜索渡口的最新消息。'),
        'webSearch': endpoint,
        'webAgent': jsonEncode(['main', 'worker']),
        'webTarget': jsonEncode([url, 'openai']),
        'webDefault': true,
      });
      expect(result, contains('event: done'), reason: result);
      expect(result, isNot(contains('PRIVATE')));
      expect(web.map((req) => req['query']),
          ['渡口', '渡船', if (label == 'repeated') '渡口']);
      expect(decisions, isEmpty);
      final saved =
          jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'].single;
      final reply = saved['messages'].last;
      final receipt = reply['toolSteps'].single;
      expect(receipt['status'], 'success');
      expect(receipt['selectionIssue'], isNull);
      expect(receipt['executor'], 'agent');
      if (label == 'rejected') {
        expect(receipt['returned'], 0);
        expect(receipt['details'], isNull);
        expect(reply['content'], '合成回答');
        expect(jsonEncode(main.last), contains('没有找到结果'));
      } else {
        expect(receipt['returned'], 1);
        expect(receipt['details'].single['url'], 'https://example.org/source');
        expect(jsonEncode(main.last), contains('合成公开片段'));
        expect(reply['content'], '合成回答');
      }
      final workers = main.where((m) => m['model'] == 'worker').toList();
      expect(workers, hasLength(anotherRound ? 3 : 2));
      if (label == 'invalid') {
        expect(
            jsonDecode(workers.last['messages'].last['content'])['lastResult']
                ['error'],
            isNotEmpty);
      }
      expect(main.where((m) => m['model'] == 'main'), hasLength(2));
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
      'self-check and status questions expose real grants without synthetic calls',
      () async {
    final grants = [
      'current_time',
      'calculator',
      'bookshelf_lookup',
      'search_chat_metadata',
      'search_chat_messages',
      'manage_chats',
    ];
    await choice({'search_web': true, for (final id in grants) id: true});
    for (final (id, text, run) in [
      ('check-a', '你对你能访问的所有工具进行测试，并反馈结果给我。', true),
      ('check-b', '测试你能访问的所有工具，并给出你的反馈。', true),
      ('access', '你有哪些工具？', false),
    ]) {
      main.clear();
      if (run) script.add(('calculator', {'expression': '6*7'}));
      final answer = await send({
        ...await question(id, text: text),
        'grants': grants,
        'webSearch': endpoint,
      });
      expect(answer, contains('event: done'), reason: answer);
      expect(main, hasLength(run ? 2 : 1));
      for (final request in main) {
        expect((request['tools'] as List).map((t) => t['function']['name']),
            unorderedEquals([...grants, 'search_web']));
      }
      final session =
          (jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'] as List)
              .singleWhere((s) => s['id'] == id);
      final reply = session['messages'].last;
      expect(reply['content'], '合成回答');
      expect(reply['proposals'] ?? [], isEmpty);
      if (run) {
        expect(reply['toolSteps'].single['name'], 'calculator');
        expect(reply['toolSteps'].single['result'], 42);
      } else {
        expect(reply['toolSteps'] ?? [], isEmpty);
      }
    }
    expect(web, isEmpty);
  });

  test('a Web request cannot grant itself access to private data or proposals',
      () async {
    final q = await question('require-grants', text: '列出对话和可用工具。');
    final grants = ['search_chat_metadata', 'manage_chats'];
    final body = {...q, 'grants': grants};
    await send(body, status: 409);
    await choice({'search_chat_metadata': true});
    await send(body, status: 409);
    await choice({'manage_chats': true, 'search_chat_metadata': false},
        chat: 'require-grants');
    await send(body, status: 409);
    expect(main, isEmpty);
    await choice({'manage_chats': true}, chat: 'require-grants');
    expect(await send(body), contains('event: done'));
    expect((main.single['tools'] as List).map((t) => t['function']['name']),
        unorderedEquals(grants));
  });

  test('chat metadata never implies messages, which are a separate paged read',
      () async {
    const read = 'search_chat_messages';
    const meta = 'search_chat_metadata';
    const term = '舟行水上';
    const content = '书目与内文各查其一。$term，此条在正文中。';
    await question('old-message', text: content);
    await choice({meta: true, 'manage_chats': true});
    final blocked = await question('old-grants', text: '查阅旧对话');
    await send({
      ...blocked,
      'grants': [read],
    }, status: 409);
    expect(main, isEmpty);
    script.add((read, {'query': term}));
    final no = await send({
      ...blocked,
      'grants': [meta],
    });
    expect(no, contains('event: done'), reason: no);
    expect(main, hasLength(2));
    expect(jsonEncode(main), isNot(contains(content)));
    expect(jsonEncode(main.first['tools']), isNot(contains(read)));
    main.clear();
    final requested = await question('message-only', text: '回到原来的回答');
    await choice({read: true}, chat: 'message-only');
    script.addAll([
      (read, {'query': term}),
      (read, {'sessionId': 'old-message', 'messageId': 'q'}),
    ]);
    final yes = await send({
      ...requested,
      'grants': [read],
    });
    expect(yes, contains('event: done'), reason: yes);
    expect(main, hasLength(3));
    for (final request in main) {
      expect(request['tools'].single['function']['name'], read);
    }
    expect(jsonEncode(main.first), isNot(contains(content)));
    final hit = jsonDecode(main[1]['messages'].last['content']);
    expect(hit['totalEntries'], 1);
    expect(hit['items'].single, containsPair('sessionId', 'old-message'));
    expect(hit['items'].single['match'], term);
    expect(hit['items'].single.containsKey('text'), isFalse);
    final full = jsonDecode(main.last['messages'].last['content']);
    expect(full['items'].single['text'], content);
    final visible =
        (jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'] as List)
            .singleWhere((s) => s['id'] == 'message-only')['messages']
            .last;
    expect(visible['content'], '合成回答');
    expect(visible['toolSteps'], hasLength(2));
    for (final step in visible['toolSteps']) {
      final original = step['details'].single;
      expect(original['kind'], 'chat');
      expect(original['sessionId'], 'old-message');
      expect(original['messageId'], 'q');
      expect(original['role'], 'user');
      expect(original, isNot(contains('text')));
      expect(original, isNot(contains('match')));
    }
    expect(visible['toolSteps'][0]['details'].single['start'],
        content.indexOf(term));
    expect(jsonEncode(visible), isNot(contains(content)));
  });

  test('another browser can disable a history read before it starts', () async {
    const read = 'search_chat_messages';
    const content = 'another session must remain private';
    await question('private', text: content);
    await choice({read: true});
    script.add((read, {'sessionId': 'private'}));
    beforeTool = () => choice({read: false});
    final response = await send({
      ...await question('withdrawn'),
      'grants': [read],
    });
    expect(response, contains('event: error'));
    expect(response, isNot(contains(content)));
    expect(main, hasLength(1));
    expect(jsonEncode(main.single), isNot(contains(content)));
  });

  test('a regenerated answer uses the current tool set on the original branch',
      () async {
    const id = 'changed-retry-grants';
    await choice({'search_chat_metadata': true, 'manage_chats': true});
    final q = await question(id, text: '给这个对话改个名字。');
    final first = await send({
      ...q,
      'grants': ['search_chat_metadata', 'manage_chats']
    });
    expect(first, contains('event: done'), reason: first);
    final old =
        jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'].single;
    await choice({'calculator': true, 'manage_chats': false});
    final retry = {
      ...q,
      'revision': old['revision'],
      'retryMessageId': old['messages'].last['id'],
    };
    await send({
      ...retry,
      'grants': ['manage_chats']
    }, status: 409);
    expect(main, hasLength(1));
    script.add(('calculator', {'expression': '7*6'}));
    final replay = await send({
      ...retry,
      'grants': ['calculator']
    });
    expect(replay, contains('event: done'), reason: replay);
    for (final request in main.skip(1)) {
      expect(request['tools'].single['function']['name'], 'calculator');
      expect(jsonEncode(request['messages']), contains('给这个对话改个名字。'));
    }
    final session =
        jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'].single;
    expect(session['messages'], hasLength(3));
    expect(session['messages'][1]['id'], old['messages'].last['id']);
    expect(session['messages'].last['parent'], 0);
    expect(session['messages'].last['toolSteps'].single['result'], 42);
  });

  test(
      'candidate restrictions apply to existing chats even without a tool call',
      () async {
    final q = await question('limited-skills');
    const chosen = ['terms', 'argument'];
    await choice({'load_reading_skill': true, 'skillIds': chosen},
        chat: 'limited-skills');
    final body = {...q, 'useSkills': true};
    await send(body, status: 409);
    await send({
      ...body,
      'skillIds': ['terms', 'critique']
    }, status: 409);
    expect(main, isEmpty);
    expect(
        await send({
          ...body,
          'skillIds': ['terms']
        }),
        contains('event: done'));
    final declaration = main.single['tools'].single['function'];
    expect(declaration['parameters']['properties']['skill']['enum'], ['terms']);
    expect(jsonEncode(declaration), isNot(contains('Self-check:')));
  });

  test(
      'distinguish a built-in from a same-name custom skill before loading either',
      () async {
    const name = '术语辨析';
    const method = 'SYNTHETIC_PRIVATE_SKILL';
    final entry = jsonDecode(await call('PUT', 'reading-data/skills/custom', {
      'data': {'name': name, 'body': method}
    }));
    final enabled = {'custom': entry['revision']};
    await call('PATCH', 'web/state', {
      'updates': [
        {
          'key': 'enabled-skills-v1',
          'previous': null,
          'value': jsonEncode(enabled)
        }
      ]
    });
    await choice({'load_reading_skill': true});
    script.addAll([
      ('load_reading_skill', {'skill': 'terms'}),
      ('load_reading_skill', {'skill': 'custom'}),
    ]);
    final answer = await send({
      ...await question('same-name-skill', text: '先用内置的术语辨析，再用自定义的同名技能。'),
      'useSkills': true,
      'skillIds': ['terms', 'custom'],
      'customSkills': enabled,
    });
    expect(answer, contains('event: done'));
    final description =
        main.first['tools'].single['function']['description'] as String;
    expect(description, contains('内置：术语辨析'));
    expect(description, contains('自定义：术语辨析'));
    expect(jsonEncode(main.first), isNot(contains(method)));
    expect(jsonDecode(main[1]['messages'].last['content'])['method'],
        contains('Self-check:'));
    expect(jsonDecode(main.last['messages'].last['content'])['method'], method);
    expect(answer, isNot(contains(method)));
  });

  test('full custom role and global prompt reach only the requested model turn',
      () async {
    final role = '伴读指令' * 2300 + '角色尾';
    final prompt = '全局指令' * 9000 + '全局尾';
    await call('PUT', 'reading-data/roles/extra', {
      'data': {'name': '自定义角色' * 40, 'body': role}
    });
    await call('PATCH', 'preferences/ai', {'aiCustomSystemPrompt': prompt});
    final reply = await send({...await question('custom-role'), 'roleId': 'extra'});
    expect(reply, contains('event: done'));
    final system = main.single['messages'].first['content'];
    expect(system, contains(role));
    expect(system, contains(prompt));
    expect(main.single['tools'], isNull);
    expect(reply, isNot(contains('角色尾')));
    expect(reply, isNot(contains('全局尾')));
  });

  test(
      'a custom skill requires the exact trusted revision and can be revoked in flight',
      () async {
    final body = 'PRIVATE_METHOD_${'技能内容' * 3500}指令尾';
    final label = '解释术语的用法' * 40 + '名称尾';
    final entry = jsonDecode(await call('PUT', 'reading-data/skills/custom', {
      'data': {'name': label, 'body': body}
    }));
    final enabled = {'custom': entry['revision']};
    Future<void> change(Map? previous, Map next) => call(
        'PATCH',
        'web/state',
        {
          'updates': [
            {
              'key': 'enabled-skills-v1',
              'previous': previous == null ? null : jsonEncode(previous),
              'value': jsonEncode(next),
            }
          ]
        },
        other: true);
    await choice({'load_reading_skill': true});
    Future<_Map> turn(String sid) async => {
          ...await question(sid, text: '请结合术语辨析和自定义方法解读。'),
          'useSkills': true,
          'skillIds': ['terms', 'custom'],
          'customSkills': enabled,
        };
    final q = await turn('custom-skills');
    await send(q, status: 409);
    await change(null, enabled);
    await send({
      ...q,
      'customSkills': {'custom': 'stale'}
    }, status: 409);
    expect(main, isEmpty);
    script.add(('load_reading_skill', {'skill': 'custom'}));
    final result = await send(q);
    expect(result, contains('event: done'), reason: result);
    expect(jsonEncode(main.first), contains(label));
    expect(result, contains(label));
    expect(jsonEncode(main.first), isNot(contains('PRIVATE_METHOD')));
    expect(jsonDecode(main.last['messages'].last['content'])['method'], body);
    expect(result, isNot(contains('PRIVATE_METHOD')));
    main.clear();
    beforeTool = () => change(enabled, {});
    script.add(('load_reading_skill', {'skill': 'custom'}));
    final revoked = await send(await turn('custom-revoked'));
    expect(revoked, contains('event: error'));
    expect(main, hasLength(1));
    expect(jsonEncode(main), isNot(contains('PRIVATE_METHOD')));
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
    expect(jsonEncode(main.last['tools']), contains('search_web'));
    expect(jsonEncode(main.last['messages']), contains('遵守读者指定的资料范围和不联网要求'));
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
      expect(main.last['tools'], main.first['tools']);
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
      expect(main.last['tools'], main.first['tools']);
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
    expect(main.last['tools'], main.first['tools']);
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
      'retry restores the exact selected editions and leaves the next draft alone',
      () async {
    for (final key in ['A', 'B', 'C']) {
      await edition(key, '渡船样本$key');
    }
    await app.fts.reindexLibrary();
    final url = await configureSearchAgent(book: true);
    _Map editionId(String key) =>
        {'bookKey': key, 'fileSha256': app.db.getBook(key)!.fileSha256};
    final selected = [editionId('B'), editionId('A')];
    const sid = 'original-selection';
    const old = 'original-selection-lookup';
    const question = {'role': 'user', 'id': 'q', 'content': '核对这两册'};
    final request = <String, dynamic>{
      'sessionId': sid,
      'scope': 'general',
      'messages': [question],
      'searchBook': true,
      'otherBooks': selected,
      'bookAgent': jsonEncode(['main', 'worker']),
      'bookTarget': jsonEncode([url, 'openai']),
      'bookDefault': true,
    };
    agentStatus = 503;
    script.add(('search_book', {'bookKey': 'B', 'query': '渡船'}));
    final answer = await send({
      ...request,
      'submissionId': old,
      'sessionWrite': {
        'id': sid,
        'messages': [question]
      },
    });
    expect(answer, contains('agent_5xx'), reason: answer);
    expect(main, hasLength(3));
    Future<_Map> receipt() async =>
        jsonDecode(await call('GET', 'ai/turns?submissionId=$old', {}))['turns']
            .single;
    final first = await receipt();
    expect(first['canRetryReadOnly'], isTrue);
    expect(first['retryToolNames'], ['search_book']);
    expect(first['retryScope']['library'], false);
    expect(
        first['retryScope']['otherBooks'],
        unorderedEquals([
          for (final book in selected)
            {...book, 'title': '第${book['bookKey']}册'}
        ]));
    final bySession = jsonDecode(await call(
            'GET', 'ai/turns?sessionId=$sid', {},
            other: true))['turns']
        .single;
    expect(bySession['retryScope'], first['retryScope']);
    final summary =
        jsonDecode(await call('GET', 'ai/turns', {}))['turns'].single;
    expect(summary, isNot(contains('retryScope')));
    expect(
        jsonEncode([bySession, summary]),
        isNot(
            anyOf(contains('渡船'), contains('retry_sealed'), contains('第C册'))));
    final sql = app.db.db;
    sql.execute("UPDATE books SET file_sha256='different' WHERE book_key='B'");
    final changed = await receipt();
    expect(changed['canRetryReadOnly'], isFalse);
    expect(changed['retryScopeIssue'], 'unavailable');
    expect(changed, isNot(contains('retryScope')));
    sql.execute("UPDATE books SET file_sha256=? WHERE book_key='B'",
        [selected.first['fileSha256']]);
    final saved = sql.select(
        'SELECT retry_sealed FROM ai_turns WHERE submission_id=?',
        [old]).single['retry_sealed'];
    sql.execute('UPDATE ai_turns SET retry_sealed=? WHERE submission_id=?',
        ['{}', old]);
    final unknown = await receipt();
    expect(unknown['canRetryReadOnly'], isFalse);
    expect(unknown['retryScopeIssue'], 'unknown');
    expect(unknown, isNot(contains('retryScope')));
    sql.execute('UPDATE ai_turns SET retry_sealed=? WHERE submission_id=?',
        [saved, old]);
    expect((await receipt())['retryScope'], first['retryScope']);
    final retry = {
      ...request,
      'revision': first['revision'],
      'retryMessageId': first['messageId'],
      'retryReadOnlyOf': old,
    };
    const draftKey = 'draft.["ai","original-selection",""]';
    const draft = '下一条未发出的草稿';
    await call('PATCH', 'web/state', {
      'updates': [
        {'key': draftKey, 'previous': null, 'value': draft}
      ]
    });
    final substitute = await send({
      ...retry,
      'submissionId': 'must-not-use-current-book-selection',
      'otherBooks': [editionId('B'), editionId('C')],
    });
    expect(substitute, contains('event: error'), reason: substitute);
    expect(main, hasLength(3));
    final broadened = await send({
      ...retry,
      'submissionId': 'must-not-expand-a-selection-to-library',
      'scope': 'library',
      'otherBooks': [],
    });
    expect(broadened, contains('event: error'), reason: broadened);
    expect(main, hasLength(3));
    final replaced = await send({
      ...retry,
      'submissionId': 'must-not-use-a-new-edition',
      'otherBooks': [
        editionId('A'),
        {...editionId('B'), 'fileSha256': 'changed'}
      ]
    });
    expect(replaced, contains('book_selection_changed'), reason: replaced);
    expect(main, hasLength(3));
    agentStatus = 200;
    decisions.add('{"select":[1]}');
    final replayed = await send({
      ...retry,
      'submissionId': 'requery-selected-editions',
      'otherBooks': [
        for (final item in first['retryScope']['otherBooks'])
          {'bookKey': item['bookKey'], 'fileSha256': item['fileSha256']}
      ],
    });
    expect(replayed, contains('event: done'), reason: replayed);
    expect(main.map((m) => m['model']),
        ['main', 'worker', 'main', 'worker', 'main']);
    expect(main.last['tools'], isNull);
    expect(jsonEncode(main[3]), contains('渡船样本B'));
    expect(jsonEncode(main), isNot(anyOf(contains('渡船样本C'), contains(draft))));
    final state = jsonDecode(await call('GET', 'web/state', {}))['entries'];
    expect(state[draftKey], draft);
  });

  test(
      'nine explicitly selected editions remain isolated from an unselected one',
      () async {
    final selected = <_Map>[];
    for (var n = 1; n <= 10; n++) {
      final key = 'edition-$n';
      await edition(key, '渡口独有材料$n');
      if (n <= 9) {
        selected.add(
            {'bookKey': key, 'fileSha256': app.db.getBook(key)!.fileSha256});
      }
    }
    await app.fts.reindexLibrary();
    await choice({'search_book': true});
    final initial = await question('nine-selected');
    final q = {...initial, 'searchBook': true, 'otherBooks': selected};
    await send({
      ...q,
      'otherBooks': [
        ...selected.take(8),
        {...selected.last, 'fileSha256': 'changed'}
      ]
    }, status: 409);
    expect(main, isEmpty);
    script.addAll([
      ('search_book', {'bookKey': 'edition-10', 'query': '渡口'}),
      ('search_book', {'bookKey': 'edition-9', 'query': '渡口'}),
    ]);
    final answer = await send(q);
    expect(answer, contains('event: done'), reason: answer);
    expect(main, hasLength(3));
    final schema = main.first['tools'].single['function']['parameters'];
    expect(schema['properties']['bookKey']['enum'],
        unorderedEquals(selected.map((b) => b['bookKey'])));
    expect(answer, contains('tool_scope'));
    expect(jsonEncode(main.last), contains('渡口独有材料9'));
    expect(jsonEncode([main, answer]), isNot(contains('渡口独有材料10')));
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
  test('only cited library blocks retain discussion ranges after clearing the index',
      () async {
    await edition('A', '只是候选的渡船。');
    await edition('B', '实际引用的灯塔。');
    await app.fts.reindexLibrary();
    await choice({'search_book': true});
    script.addAll([
      ('search_book', {'bookKey': 'A', 'query': '渡船', 'exact': true}),
      ('search_book', {'bookKey': 'B', 'query': '灯塔', 'exact': true}),
    ]);
    finalReply = '依据 [2]。示例代码 `[1]`。';
    final answer = await send({
      ...await question('actual-discussion', scope: 'library'),
      'searchBook': true,
    });
    expect(answer, contains('event: done'), reason: answer);
    final session = jsonDecode(await call('GET', 'ai/sessions', {}))['sessions'].single;
    final reply = session['messages'].last;
    final refs = reply['citations'];
    expect(refs, hasLength(2));
    expect(refs.first['discussionLocator'], isNull);
    final range = refs.last['discussionLocator'];
    expect(range, startsWith('epubcfi('));
    expect(range, contains(','));
    app.db.db.execute("DELETE FROM fts_sources WHERE kind='passage'");
    Future<List> related(String book) async {
      final sha = app.db.getBook(book)!.fileSha256;
      return jsonDecode(await call('GET',
          'ai/passage-discussions?bookKey=$book&fileSha256=$sha', {}))['questions'];
    }
    expect(await related('A'), isEmpty);
    final row = (await related('B')).single;
    expect(row['sessionId'], session['id']);
    expect(row['messageId'], session['messages'].first['id']);
    expect(row['answers'].single['answerId'], reply['id']);
    expect(row['answers'].single['locators'], [range]);
  });

  test('a library search can page and then narrow to one active book',
      () async {
    await edition('A', '渡船。' * 8);
    await edition('B', '最后一艘渡船。');
    await edition('old', '已删的渡船。');
    await app.fts.reindexLibrary();
    await choice({'search_book': true});
    const exact = {'query': '渡船', 'exact': true};
    script.addAll([
      ('search_book', exact),
      ('search_book', {...exact, 'offset': 5}),
      ('search_book', {...exact, 'bookKey': 'B'}),
    ]);
    final response = await send({
      ...await question('library-pages', scope: 'library'),
      'searchBook': true,
    });
    expect(response, contains('event: done'), reason: response);
    expect(jsonEncode(main), isNot(contains('已删的渡船')));
    final results = [
      for (final m in main.last['messages'])
        if (m['role'] == 'tool') jsonDecode(m['content'])
    ];
    expect(results, hasLength(3));
    expect(results.first['matchedBooks'], 2);
    expect(results.first['nextOffset'], 5);
    expect(results.first['complete'], false);
    expect(results[1]['covered'], 9);
    expect(results[1]['complete'], true);
    expect(results.last['coverage'].single['bookKey'], 'B');
    expect(results.last['passages'].single['excerpt'], contains('最后一艘渡船。'));
    expect(results.last['passages'].single['index'], 10);
  });

  for (final mode in ['whole_book', 'library', 'additional']) {
    test(
        'a delegated $mode search pages, reads a neighbor, and returns only selected evidence',
        () async {
      final prompt = '渡船${'远' * 520}到岸';
      await edition('A', '$prompt</p><p>$prompt</p><p>${'水' * 900}航海日记。');
      await edition('B', '未授权书籍中的渡船。');
      await app.fts.reindexLibrary();
      final url = await configureSearchAgent(book: true);
      final library = mode == 'library', additional = mode == 'additional';
      final request = {'query': prompt, 'exact': true, 'limit': 1};
      script.add(('search_book', {...request, if (additional) 'bookKey': 'A'}));
      decisions = [
        jsonEncode({...request, 'offset': 1}),
        '{"adjacent":{"candidate":2,"direction":"next"}}',
        '{"select":[2,3]}',
      ];
      final response = await send({
        ...await question('agent-$mode',
            scope: additional ? 'general' : mode,
            book: additional || library ? null : 'A'),
        if (additional)
          'otherBooks': [
            {'bookKey': 'A', 'fileSha256': app.db.getBook('A')!.fileSha256}
          ],
        'searchBook': true,
        'bookAgent': jsonEncode(['main', 'worker']),
        'bookTarget': jsonEncode([url, 'openai']),
        'bookDefault': true,
      });
      expect(response, contains('event: done'), reason: response);
      final worker = [
        for (final m in main)
          if (m['model'] == 'worker') jsonDecode(m['messages'].last['content'])
      ];
      expect(worker, hasLength(3), reason: response);
      expect(worker.first['task'], prompt);
      expect(worker.first['lastResult']['hasMore'], true);
      expect(
          worker.first['lastResult']['coverage'], hasLength(library ? 2 : 1));
      expect(worker[1]['lastResult']['offset'], 1);
      expect(worker[1]['candidates'], hasLength(2));
      expect(worker.last['candidates'].last['text'], endsWith('航海日记。'));
      expect(jsonEncode([main, response]), isNot(contains('未授权书籍中的渡船')));
      final result = jsonDecode(main.last['messages'].last['content']);
      expect(result['executor'], 'agent');
      expect(result['covered'], 1);
      expect(result['complete'], false);
      expect(result['agentSearches'].single['offset'], 1);
      expect(result['passages'].first['anchor'],
          worker[1]['candidates'].last['anchor']);
      expect(result['passages'].last['excerpt'], endsWith('航海日记。'));
      expect(result['passages'].map((h) => h['index']), [1, 2]);
    });
  }

  test(
      'missing and partial vectors preserve keyword evidence for the attached book and a mixed library',
      () async {
    await edition('A', '下雨出门带一把伞防止淋湿。');
    await edition('B', '梅雨季节也要带一把伞。');
    await app.fts.reindexLibrary();
    final model = SemanticModel.bge.key;
    await app.fts.semantics.change('select', model);
    await choice({'search_book': true});
    Future<_Map> search(String id,
        {bool library = false, bool exact = false}) async {
      final q = await question(id,
          book: library ? null : 'B',
          scope: library ? 'library' : 'whole_book');
      script.add(('search_book', {'query': '一把伞', 'exact': exact}));
      final answer = await send({...q, 'searchBook': true});
      expect(answer, contains('event: done'), reason: answer);
      final result = jsonDecode(main.last['messages'].last['content']);
      expect(
          result['passages']
              .any((h) => h['bookKey'] == 'B' && h['excerpt'].contains('梅雨季节')),
          isTrue);
      return result;
    }

    final missing = await search('missing-vectors');
    expect(missing['coverage'].single['semantic'], 'missing');
    expect(missing['retrieval'], 'keyword');
    expect(missing['complete'], false);
    await app.fts.semantics.change('build', model);
    await app.fts.semantics.idle;
    expect(await app.fts.semantics.ready('B', model), true);
    final cache = sqlite3.open('${app.db.dbPath}.semantic');
    try {
      cache.execute("UPDATE editions SET done=0 WHERE book='B'");
    } finally {
      cache.dispose();
    }
    final partial = await search('partial-vectors');
    expect(partial['retrieval'], 'keyword');
    expect(partial['coverage'].single['semantic'], 'partial');
    expect(partial['complete'], false);
    final mixed = await search('mixed-vectors', library: true);
    expect(mixed['retrieval'], 'hybrid');
    expect(mixed['complete'], false);
    expect(
        {for (final row in mixed['coverage']) row['bookKey']: row['semantic']},
        {'A': 'current', 'B': 'partial'});
    final literal = await search('literal-only', exact: true);
    expect(literal['retrieval'], 'keyword');
    expect(literal['coverage'].single, isNot(contains('semantic')));
    expect(literal['complete'], true);
    expect(await app.fts.semantics.ready('B', model), false);
  },
      skip: Platform.environment['ANX_LOCAL_MODELS_DIR'] == null
          ? 'Use the offline semantic fixture.'
          : false);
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
      final complete = mode != 'semantic';
      expect(tool['indexStatus'], complete ? 'ready' : 'limited');
      expect(tool['indexComplete'], complete);
      expect(tool['coverage'].single['keywords'],
          complete ? 'current' : 'missing');
      expect(tool['coverage'].single['semantic'], 'current');
      expect(tool['passages'].first['excerpt'], contains('防止淋湿'));
    }
  },
      skip: Platform.environment['ANX_LOCAL_MODELS_DIR'] == null
          ? 'Use the offline semantic fixture.'
          : false);
}
