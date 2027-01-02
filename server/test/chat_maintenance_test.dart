import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer server, model;
  late Map<String, String> headers;
  late Document destination;
  final seen = <Document>[];
  Completer<void>? release, entered;
  const good = '{"title":"江面","tags":["#山水","山水","风景"]}';
  var reply = good;
  const messages = [
    {'role': 'user', 'id': 'q', 'content': '「不应发送」\n> 引文\n[标记]\n原问题'},
    {'role': 'assistant', 'id': 'a', 'content': '<think>隐藏</think>原回答'},
    {'role': 'user', 'id': 'q2', 'content': '不要发后续问题'},
    {'role': 'assistant', 'id': 'a2', 'content': '不要发后续回答'},
  ];
  Future<http.Response> call(String method, String path, [Object? data]) async {
    final req = http.Request(
        method, Uri.parse('http://127.0.0.1:${server.port}/api/$path'))
      ..headers.addAll(headers);
    if (data != null) req.body = jsonEncode(data);
    return http.Response.fromStream(await req.send());
  }

  Future<Document> ok(String method, String path, [Object? data]) async {
    final r = await call(method, path, data);
    expect(r.statusCode, 200, reason: r.body);
    return jsonDecode(utf8.decode(r.bodyBytes));
  }

  Future<Document> save(String id, [Document? data]) async => (await ok(
      'PUT',
      'ai/sessions/$id',
      {'title': '原名', 'messages': messages, ...?data}))['session'];
  Future<List> list() async =>
      (await ok('GET', 'ai/sessions?archived=true'))['sessions'];
  Document target(Document s) => {'id': s['id'], 'revision': s['revision']};
  Document generate(Document s) => {
        ...target(s),
        'tip': 3,
        'action': 'generate',
        'confirmed': true,
        'destination': destination
      };
  Document clear(List<Document> rows) =>
      {'targets': rows.map(target).toList(), 'confirmed': true};
  const title = 'ai/maintenance/title', remove = 'ai/maintenance/clear';
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('chat_maintenance_');
    app = AnxCloudApp(dataDir: dir.path);
    server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final d =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    headers = {
      'authorization': 'Bearer ${d.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json'
    };
    model = await HttpServer.bind('127.0.0.1', 0);
    reply = good;
    seen.clear();
    entered = release = null;
    model.listen((req) async {
      seen.add(jsonDecode(await utf8.decoder.bind(req).join()));
      entered?.complete();
      await release?.future;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'choices': [
          {
            'message': {'content': reply}
          }
        ]
      }));
      await req.response.close();
    });
    final url = 'http://127.0.0.1:${model.port}/v1';
    await ok('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'demo',
        'providers': [
          {
            'id': 'demo',
            'protocol': 'openai',
            'model': 'chat',
            'models': ['chat', 'title'],
            'baseUrl': url,
            'name': '模拟'
          }
        ],
        'routes': {
          'title': {'id': 'demo', 'model': 'title'}
        },
      }
    });
    destination = {
      'id': 'demo',
      'model': 'title',
      'protocol': 'openai',
      'baseUrl': url,
      'revision': app.servicesConfig.revision
    };
  });
  tearDown(() async {
    if (release != null && !release!.isCompleted) release!.complete();
    await server.close(force: true);
    await model.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });

  test('undo restores the original branches once without clearing a deletion tombstone', () async {
    final originalThread = await save('undo-branch', {
      'customTitle': '摘记', 'pinned': true, 'customTags': ['甲'],
      'messages': messages.take(2).toList(),
    });
    final edited = await save('undo-branch', {
      ...originalThread,
      'editMessageId': 'q', 'continueFrom': 1,
      'messages': [
        ...originalThread['messages'],
        {'id': 'alt', 'role': 'user', 'content': '另一种问法'}
      ],
    });
    final s = await save('undo-branch', {...edited, 'activeTip': 1});
    expect(s['leaves'], [1, 2]);
    expect(s['activeTip'], 1);
    final result = await ok('DELETE', 'ai/sessions/undo-branch?revision=${s['revision']}');
    expect(await list(), isEmpty);
    const route = 'ai/sessions/undo-branch/undo-delete';
    final args = {'seq': result['seq'], 'undo': result['undo']};
    expect((await call('POST', route, {...args, 'seq': -1})).statusCode, 409);
    expect((await call('POST', route, {...args, 'undo': 'other'})).statusCode, 409);
    final original = headers['authorization']!;
    final peer = await app.auth.issueDeviceToken(deviceName: 'peer', platform: 'web');
    headers['authorization'] = 'Bearer ${peer.token}';
    expect((await call('POST', route, args)).statusCode, 409);
    headers['authorization'] = original;
    final results = await Future.wait([call('POST', route, args), call('POST', route, args)]);
    expect(results.map((r) => r.statusCode), unorderedEquals([200, 409]));
    final restored = (await list()).single;
    expect(restored['id'], isNot('undo-branch'));
    for (final k in ['customTitle','customTags','pinned','leaves','activeTip','createdAtMs']) {
      expect(restored[k], s[k], reason: k);
    }
    expect(restored['leaves'], [1, 2]);
    expect(restored['messages'].map((m) => m['content']), s['messages'].map((m) => m['content']));
    expect(app.db.getAiHistoryBundle()['tombstones'], contains('undo-branch'));
    expect((await call('PUT', 'ai/sessions/undo-branch', s)).statusCode, 409);
    expect(seen, isEmpty);
  });

  for (final full in [false, true]) {
    test(
        'confirmed manual renaming respects the page’s disclosed scope ($full)',
        () async {
      final question = '开头${'问' * 700}只谈绘画';
      final answer = '说明${'答' * 900}保留法语';
      final saved = await save('s', {
        'messages': [
          {...messages.first, 'content': '「选文不送」\n$question'},
          {...messages[1], 'content': answer},
          ...messages.skip(2),
        ]
      });
      await ok('POST', title, {...generate(saved), if (full) 'fullTurn': true});
      final request = jsonDecode(seen.single['messages'].last['content']);
      expect(request['question'].runes.length, full ? question.length : 200);
      expect(request['answer'].runes.length, full ? answer.length : 240);
      expect(request['question'], endsWith('只谈绘画'));
      expect(request['answer'], endsWith('保留法语'));
      expect(jsonEncode(seen), isNot(anyOf(contains('选文不送'), contains('后续'))));
    });
  }

  test(
      'manual title uses only visible first pair and retains hand-written metadata',
      () async {
    final original = await save('s');
    await ok('POST', title, generate(original));
    final named = (await list()).single;
    expect(named['title'], '江面');
    expect(named['generatedTags'], ['山水', '风景']);
    expect(named['messages'], original['messages']);
    expect(seen.single['model'], 'title');
    expect(jsonDecode(seen.single['messages'].last['content']),
        {'question': '原问题', 'answer': '原回答'});
    expect(seen.single.containsKey('tools'), isFalse);
    final edited = await save('s', {...named, 'customTitle': '手改'});
    await ok('POST', title, generate(edited));
    final tagged = (await list()).single;
    expect(tagged['customTitle'], '手改');
    await ok('POST', title, {...target(tagged), 'action': 'reset'});
    final reset = (await list()).single;
    expect(reset['title'], '江面');
    expect(reset['customTitle'], isNull);
    expect(seen, hasLength(2));
    final emptyTags = await save('s', {...reset, 'customTags': []});
    await ok('POST', title, generate(emptyTags));
    expect((await list()).single['customTags'], isEmpty);
    final both =
        await save('s', {...(await list()).single, 'customTitle': '固定'});
    expect((await call('POST', title, generate(both))).statusCode, 409);
    expect(seen, hasLength(3));
  });
  test(
      'no request without consent, correct model, exact branch and library revision',
      () async {
    final s = await save('s');
    for (final patch in [
      {'confirmed': false},
      {'tip': 1},
      {'revision': 0},
      {
        'destination': {...destination, 'revision': 0}
      },
      {
        'destination': {...destination, 'baseUrl': 'http://127.0.0.1:1/v1'}
      },
    ]) {
      expect((await call('POST', title, {...generate(s), ...patch})).statusCode,
          anyOf(400, 409));
    }
    headers['x-anx-generation'] = 'other';
    expect((await call('POST', title, generate(s))).statusCode, 409);
    expect((await call('POST', remove, clear([s]))).statusCode, 409);
    headers['x-anx-generation'] = app.db.generation;
    expect((await list()).single['title'], '原名');
    expect(seen, isEmpty);
  });
  test('no text is sent after an RPM wait if the confirmed session changed',
      () async {
    await ok('PUT', 'services/config', {
      'ai': {'rpm': 1}
    });
    destination['revision'] = app.servicesConfig.revision;
    final s = await save('waiting');
    final provider = app.servicesConfig.forScene('title')!;
    await app.servicesConfig.acquire(provider);
    final op = call('POST', title, generate(s));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await save('waiting', {...s, 'archived': true});
    expect((await op.timeout(const Duration(seconds: 5))).statusCode, 409);
    expect(seen, isEmpty);
  });

  test(
      'another browser regenerating an answer is protected even before its revision changes',
      () async {
    final s = await save('retry');
    entered = Completer();
    release = Completer();
    reply = '回复乙';
    final pending = call('POST', 'ai/chat/stream', {
      'sessionId': 'retry',
      'revision': s['revision'],
      'retryMessageId': 'a2',
      'messages': [
        {'role': 'user', 'content': 'question'}
      ],
    });
    await entered!.future.timeout(const Duration(seconds: 5));
    final other =
        await app.auth.issueDeviceToken(deviceName: 'other', platform: 'web');
    headers['authorization'] = 'Bearer ${other.token}';
    final deletion =
        await call('DELETE', 'ai/sessions/retry?revision=${s['revision']}');
    expect(deletion.statusCode, 409);
    expect(jsonDecode(utf8.decode(deletion.bodyBytes))['error'],
        'conversation_changed');
    expect((await call('POST', remove, clear([s]))).statusCode, 409);
    expect((await call('POST', title, generate(s))).statusCode, 409);
    expect((await list()).single['revision'], s['revision']);
    release!.complete();
    expect((await pending).body, contains('event: done'));
    final latest = (await list()).single;
    expect(latest['messages'], hasLength(5));
    expect((await ok('POST', remove, clear([latest])))['count'], 1);
  });

  test('native history cannot replace a live turn and can retry a local rename',
      () async {
    final s = await save('busy', {'messages': messages.take(3).toList()});
    await save('other');
    entered = Completer();
    release = Completer();
    reply = '保留这条回答';
    final pending = call('POST', 'ai/chat/stream', {
      'sessionId': s['id'],
      'revision': s['revision'],
      'messages': [
        {'role': 'user', 'content': 'question'}
      ],
    });
    await entered!.future.timeout(const Duration(seconds: 5));
    final native = await app.auth
        .issueDeviceToken(deviceName: 'phone', platform: 'android');
    headers['authorization'] = 'Bearer ${native.token}';
    const endpoint = 'sync/ai-history';
    Future<Document> read() async {
      final result = await ok('GET', endpoint);
      return {...result, 'baseRevision': result['revision']};
    }

    Document entry(Document bundle, String id) =>
        (bundle['conversations'] as List).singleWhere((row) => row['id'] == id)
            as Document;
    void rename(Document bundle) {
      final row = entry(bundle, 'busy');
      row['customTitle'] = '手机改名';
      row['fieldUpdates'] = {
        ...?row['fieldUpdates'] as Map?,
        'customTitle': DateTime.now().microsecondsSinceEpoch,
      };
    }

    final draft = await read();
    rename(draft);
    entry(draft, 'other')['pinned'] = true;
    final conflict = await call('PUT', endpoint, draft);
    if (conflict.statusCode != 409) {
      release!.complete();
      final response = await pending;
      fail('Native write ${conflict.statusCode}; live stream: '
          '${utf8.decode(response.bodyBytes)}');
    }
    expect((await read())['revision'], draft['revision']);
    expect(entry(await read(), 'other')['pinned'], isNot(true));
    final unrelated = await read();
    entry(unrelated, 'other')['pinned'] = true;
    await ok('PUT', endpoint, unrelated);
    expect(entry(await read(), 'other')['pinned'], isTrue);
    final current = await read();
    final busy = entry(current, 'busy');
    for (final patch in [
      {
        'tombstones': {'busy': 1}
      },
      {
        'ordinaryClears': {
          'busy': [ConversationCodec.cleanupVersion(busy)]
        }
      }
    ]) {
      final result = await call(
          'PUT', endpoint, {...current, 'conversations': [], ...patch});
      expect(result.statusCode, 409);
    }
    expect((await list()).singleWhere((row) => row['id'] == 'busy')['revision'],
        s['revision']);
    release!.complete();
    final stream = utf8.decode((await pending).bodyBytes);
    expect(stream, contains('event: done'));
    expect(stream, isNot(contains('event: error')));
    expect((await call('PUT', endpoint, draft)).statusCode, 409);
    final retry = await read();
    rename(retry);
    await ok('PUT', endpoint, retry);
    final saved = (await list()).singleWhere((row) => row['id'] == 'busy');
    expect(saved['customTitle'], '手机改名');
    expect(saved['messages'], hasLength(4));
    expect(saved['messages'].last['content'], reply);
    expect(seen, hasLength(1));
  });

  test('a malformed reply does not change the title or revision, retry works',
      () async {
    final s = await save('broken');
    reply = '{"title":""}';
    final failure = await call('POST', title, generate(s));
    expect(failure.statusCode, 502);
    expect(utf8.decode(failure.bodyBytes), contains('标题模型返回的数据无法读取'));
    expect((await list()).single, s);
    reply = good;
    await ok('POST', title, generate(s));
    expect((await list()).single['title'], '江面');
  });

  test('a late response cannot overwrite another device’s rename', () async {
    final s = await save('s');
    entered = Completer();
    release = Completer();
    final pending = call('POST', title, generate(s));
    await entered!.future.timeout(const Duration(seconds: 5));
    await save('s', {...s, 'customTitle': '另一端'});
    release!.complete();
    expect((await pending).statusCode, 409);
    expect((await list()).single['customTitle'], '另一端');
    expect((await list()).single['title'], '原名');
  });
  test(
      'bulk clear rechecks every version atomically and emits only exact native cleanup versions',
      () async {
    final a = await save('a'), b = await save('b');
    final pinned = await save('p', {'pinned': true});
    final archived = await save('r', {'archived': true});
    final pending = await save('w', {
      'messages': [messages.first]
    });
    for (final protected in [pinned, archived, pending]) {
      expect(
          (await call('POST', remove, clear([a, protected]))).statusCode, 409);
    }
    expect((await call('POST', remove, clear([a, a]))).statusCode, 400);
    final changed = await save('b', {...b, 'pinned': true});
    expect((await call('POST', remove, clear([a, b]))).statusCode, 409);
    expect(await list(), hasLength(5));
    final c = await save('c');
    final live = await save('b', {...changed, 'pinned': false});
    final hash = ConversationCodec.cleanupVersion(jsonDecode(app.db.db
        .select("SELECT payload_json FROM ai_sessions WHERE session_id='a'")
        .single['payload_json']));
    expect((await ok('POST', remove, clear([a, live])))['count'], 2);
    final bundle = app.db.getAiHistoryBundle();
    expect(bundle['ordinaryClears']['a'], [hash]);
    expect(bundle['tombstones'], isEmpty);
    expect((await list()).map((e) => e['id']),
        unorderedEquals(['p', 'r', 'w', c['id']]));
    expect((await call('PUT', 'ai/sessions/a', a)).statusCode, 409);
    expect(seen, isEmpty);
  });
}
