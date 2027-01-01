import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'model_frames.dart';

typedef _Json = Map<String, dynamic>;

_Json _call(String id, String name, [_Json? args]) => {
      ...toolCall(id, name),
      'id': 'fc_$id',
      'status': 'completed',
      if (args != null) 'arguments': jsonEncode(args),
    };

void main() {
  const sid = 'responses-denied';
  const submission = 'responses-tool-denied-turn';
  const answer = 'SYNTHETIC_ANSWER_42';
  const progress = '核对公开资料。';
  const private = 'PRIVATE_TOOL_ARGUMENT';
  late AnxCloudApp app;
  late HttpServer api, upstream;
  late http.Client client;
  late Map<String, String> headers;
  late List<_Json> requests, lookups;
  late List<List<_Json>> script;
  late String searchUrl;
  late String assistantText;
  var firstText = false;

  Future<void> visit(String device) async {
    final session = await app.auth
        .createWebSession(deviceName: device, userAgent: 'synthetic browser');
    headers = {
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

  Future<String> call(String method, String path, [_Json? data]) async {
    final req = http.Request(
        method, Uri.parse('http://127.0.0.1:${api.port}/api/$path'))
      ..headers.addAll(headers);
    if (data != null) req.body = jsonEncode(data);
    final res = await http.Response.fromStream(await client.send(req));
    final body = utf8.decode(res.bodyBytes);
    expect(res.statusCode, 200, reason: '$path $body');
    return body;
  }

  Future<_Json> get(String path) async => jsonDecode(await call('GET', path));

  setUp(() async {
    final root = await Directory.systemTemp.createTemp('reader-denied-api-');
    app = AnxCloudApp(dataDir: root.path);
    api = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    upstream = await HttpServer.bind('127.0.0.1', 0);
    client = http.Client();
    addTearDown(() async {
      client.close();
      await api.close(force: true);
      await app.close();
      await upstream.close(force: true);
      await root.delete(recursive: true);
    });
    assistantText = answer;
    firstText = false;
    requests = [];
    lookups = [];
    script = [];
    upstream.listen((req) async {
      final data = jsonDecode(await utf8.decoder.bind(req).join()) as _Json;
      final res = req.response;
      if (req.uri.path == '/search') {
        lookups.add(data);
        res.headers.contentType = ContentType.json;
        res.write(jsonEncode({
          'results': [
            {
              'title': 'synthetic report',
              'url': 'https://example.org/article',
              'content': 'SOURCE_MARKER'
            }
          ]
        }));
      } else {
        expect(req.uri.path, '/v1/responses');
        requests.add(data);
        res.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        final batch = script.isEmpty ? null : script.removeAt(0);
        final output = batch == null
            ? [
                {
                  'type': 'message',
                  'role': 'assistant',
                  'content': [
                    {'type': 'output_text', 'text': assistantText}
                  ]
                }
              ]
            : [
                {
                  'type': 'reasoning',
                  'id': 'rs_${requests.length}',
                  'encrypted_content': 'opaque-${requests.length}'
                },
                ...batch
              ];
        if (batch != null && requests.length == 1 && firstText) {
          const content = progress;
          final msg = <String, dynamic>{
            'id': 'msg_01',
            'type': 'message',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': content, 'annotations': []}
            ]
          };
          output.insert(0, msg);
          for (final event in [
            {
              'type': 'response.output_item.added',
              'output_index': 0,
              'item': {...msg, 'status': 'in_progress', 'content': []}
            },
            {
              'type': 'response.content_part.added',
              'output_index': 0,
              'content_index': 0,
              'item_id': 'msg_01',
              'part': {'type': 'output_text', 'text': '', 'annotations': []}
            },
            {
              'type': 'response.output_text.delta',
              'output_index': 0,
              'content_index': 0,
              'item_id': 'msg_01',
              'delta': content
            },
            {
              'type': 'response.output_text.done',
              'output_index': 0,
              'content_index': 0,
              'item_id': 'msg_01',
              'text': content
            },
            {
              'type': 'response.content_part.done',
              'output_index': 0,
              'content_index': 0,
              'item_id': 'msg_01',
              'part': msg['content'][0]
            },
            {
              'type': 'response.output_item.done',
              'output_index': 0,
              'item': msg
            },
            {
              'type': 'response.output_item.added',
              'output_index': 2,
              'item': {...batch[0], 'arguments': '', 'status': 'in_progress'}
            },
            {
              'type': 'response.function_call_arguments.delta',
              'output_index': 2,
              'item_id': batch[0]['id'],
              'delta': batch[0]['arguments']
            },
            {
              'type': 'response.function_call_arguments.done',
              'output_index': 2,
              'item_id': batch[0]['id'],
              'arguments': batch[0]['arguments']
            },
            {
              'type': 'response.output_item.done',
              'output_index': 2,
              'item': batch[0]
            },
          ]) {
            res.write('data: ${jsonEncode(event)}\n\n');
            await res.flush();
          }
        }
        if (batch == null) {
          res.write('data: ${jsonEncode({
                'type': 'response.output_text.delta',
                'delta': assistantText,
              })}\n\n');
          await res.flush();
        }
        res.write('data: ${jsonEncode({
              'type': 'response.completed',
              'response': {'status': 'completed', 'output': output}
            })}\n\n');
      }
      await res.close();
    });
    await visit('sender');
    final base = 'http://127.0.0.1:${upstream.port}';
    searchUrl = '$base/search';
    await call('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'model': 'synthetic',
            'protocol': 'responses',
            'baseUrl': '$base/v1',
            'apiKey': 'SYNTHETIC_API_KEY'
          }
        ]
      },
      'search': {'baseUrl': searchUrl, 'apiKey': 'SYNTHETIC_SEARCH_KEY'}
    });
  });

  List<String> offered(int index) => [
        for (final item in requests[index]['tools'] ?? [])
          item['name'] as String,
      ];
  _Json output(String id) {
    final items = (requests.last['input'] as List).cast<_Json>();
    final matching = items.where((item) => item['call_id'] == id).toList();
    expect(matching.map((item) => item['type']),
        ['function_call', 'function_call_output'],
        reason: id);
    return jsonDecode(matching.last['output']);
  }

  void skipped(String id, String code) {
    expect(requests.last['tools'], requests.first['tools']);
    final item = output(id);
    expect(item['status'], 'skipped');
    expect(item['code'], code);
    expect(jsonEncode(item), isNot(contains(private)));
  }

  Future<String> submit(
      {bool network = false,
      bool skill = false,
      List<String> skills = const ['inspection'],
      bool history = false,
      bool rename = false,
      String? question,
      _Json? previous,
      bool latest = false}) async {
    final offset = (previous?['messages'] as List?)?.length ?? 0;
    final questions = [
      {
        'role': 'user',
        'id': previous == null ? 'question' : 'followup-$offset',
        'content': question ??
            (latest
                ? '请查渡口的最新消息。'
                : '用计算器计算 6*7，说明现在的时间和渡口的公开资料。'
                    '${rename ? "再把本次会话改名为渡口。" : ""}')
      }
    ];
    return call('POST', 'ai/chat/stream', {
      'submissionId':
          previous == null ? submission : 'followup-submission-$offset',
      'sessionId': sid,
      'scope': 'general',
      'sessionWrite': {
        'id': sid,
        if (previous != null) 'revision': previous['revision'],
        'messages': [...?previous?['messages'] as List?, ...questions]
      },
      'messages': questions,
      'grants': [
        'calculator',
        'current_time',
        if (history) 'search_chat_metadata',
        if (rename) 'manage_chats'
      ],
      if (skill) ...{'useSkills': true, 'skillIds': skills},
      if (previous == null)
        'initialTools': jsonEncode({
          'calculator': true,
          'current_time': true,
          if (history) 'search_chat_metadata': true,
          if (skill) 'load_reading_skill': true,
          if (rename) 'manage_chats': true,
          'search_web': network,
          if (network) 'webSearch': searchUrl,
        }),
      if (network) 'webSearch': searchUrl,
    });
  }

  String doneText(String stream) {
    final done = stream.split('event: done\n').last.split('\n').first;
    return jsonDecode(done.substring('data: '.length))['text'] as String;
  }

  Future<_Json> reopen(String stream, {bool proposal = false}) async {
    expect(stream, contains('event: done'), reason: stream);
    expect(stream, isNot(contains('event: error')));
    expect(stream, isNot(contains(private)));
    await visit('reopened');
    final turn =
        (await get('ai/turns?submissionId=$submission'))['turns'].single;
    expect(turn['status'], 'done');
    expect(turn['canRetryReadOnly'], isFalse);
    final session = (await get('ai/sessions'))['sessions'].single;
    expect(session['id'], sid);
    final messages = session['messages'] as List;
    expect(messages, hasLength(2));
    final reply = messages.last;
    expect(reply['role'], 'assistant');
    final visible = reply['content'] as String;
    expect(visible.trim(), isNotEmpty);
    expect(doneText(stream), visible);
    expect(reply['content'], turn['session']['messages'].last['content']);
    expect(reply['interruption'], isNull);
    if (!proposal) expect(reply['proposals'] ?? [], isEmpty);
    expect(jsonEncode([turn, session]), isNot(contains(private)));
    expect(visible, isNot(contains(progress)));
    return reply;
  }

  Future<List<_Json>> ask(
      {bool network = false,
      bool skill = false,
      bool rename = false,
      bool latest = false}) async {
    final turns = script.length;
    final stream = await submit(
        network: network, skill: skill, rename: rename, latest: latest);
    final reply = await reopen(stream);
    expect(answer.allMatches(reply['content'] as String), hasLength(1));
    expect(requests, hasLength(turns + 1));
    expect(script, isEmpty);
    expect(offered(0), contains('calculator'));
    for (final request in requests.skip(1)) {
      expect(request['tools'], requests.first['tools']);
    }
    expect(offered(0).contains('search_web'), network);
    if (!network) expect(lookups, isEmpty);
    return (reply['toolSteps'] as List).cast<_Json>();
  }

  test('control: a granted web call and a calculation each finish once',
      () async {
    script.add([
      _call('web', 'search_web', {'query': 'public fixture'}),
      _call('calc', 'calculator', {'expression': '6*7'})
    ]);
    final steps = await ask(network: true);
    expect(lookups, hasLength(1));
    expect(output('web')['results'].single['snippet'], 'SOURCE_MARKER');
    expect(num.parse(output('calc')['result'].toString()), 42);
    expect(steps.map((s) => s['status']), ['success', 'success']);
  });

  test(
      'an out-of-scope skill has no access to the method or effect on siblings',
      () async {
    script.add([
      _call('other', 'load_reading_skill', {'skill': 'terms'}),
      _call('calc', 'calculator', {'expression': '6*7'})
    ]);
    final steps = await ask(skill: true);
    final declaration = (requests.first['tools'] as List)
        .singleWhere((t) => t['name'] == 'load_reading_skill');
    expect(declaration['parameters']['properties']['skill']['enum'],
        ['inspection']);
    skipped('other', 'tool_scope');
    expect(output('other').containsKey('method'), isFalse);
    expect(steps.map((s) => s['status']), ['skipped', 'success']);
    expect(steps.last['result'], 42);
  });

  test('the model can combine multiple full methods from the selected catalog',
      () async {
    script.addAll([
      [
        _call('start', 'load_reading_skill', {'skill': 'inspection'})
      ],
      [
        _call('compare', 'load_reading_skill', {'skill': 'terms'})
      ],
    ]);
    final reply = await reopen(await submit(
        question: '请结合检视阅读和术语辨析回答。',
        skill: true,
        skills: ['inspection', 'terms']));
    final declaration = (requests.first['tools'] as List)
        .singleWhere((t) => t['name'] == 'load_reading_skill');
    expect(declaration['parameters']['properties']['skill']['enum'],
        ['inspection', 'terms']);
    expect(declaration['description'], contains('combine'));
    expect(jsonEncode(requests.first), isNot(contains('Self-check:')));
    expect(
        requests.map((r) => r['tools']), everyElement(requests.first['tools']));
    expect(output('start')['method'], contains('Self-check:'));
    expect(output('compare')['method'], contains('Self-check:'));
    expect(reply['toolSteps'].map((s) => s['skill']), ['inspection', 'terms']);
    expect(jsonEncode(reply), isNot(contains('Self-check:')));
  });

  test('an independent edit remains a pending proposal after a denied lookup',
      () async {
    script.add([
      _call('draft', 'manage_chats', {
        'changes': [
          {'title': '渡口新标题'}
        ]
      }),
      _call('web', 'search_web', {'query': private}),
      _call('calc', 'calculator', {'expression': '6*7'})
    ]);
    final reply = await reopen(await submit(rename: true), proposal: true);
    expect(offered(0), contains('manage_chats'));
    skipped('web', 'tool_denied');
    expect(lookups, isEmpty);
    final steps = reply['toolSteps'] as List;
    expect(steps.map((s) => s['status']), ['success', 'skipped', 'success']);
    expect(steps.last['result'], 42);
    final proposal = reply['proposals'].single;
    expect(proposal['tool'], 'manage_chats');
    expect(proposal['state'], 'pending');
    expect(proposal['after'], contains('渡口新标题'));
    expect(proposal, isNot(contains('args')));
    final saved = (await get('ai/sessions'))['sessions'].single;
    expect(saved['customTitle'], isNot('渡口新标题'));
    expect(saved['title'], isNot('渡口新标题'));
  });

  test(
      'a repeated call_id never dispatches the first authorized lookup or retries the batch',
      () async {
    script.add([
      _call('same', 'search_web', {'query': 'public fixture'}),
      {
        ..._call('same', 'calculator', {'expression': '6*7'}),
        'id': 'fc_different'
      }
    ]);
    final stream = await submit(network: true);
    expect(offered(0), containsAll(['search_web', 'calculator']));
    expect(stream, contains('event: error'));
    expect(stream, isNot(contains('event: done')));
    expect(requests, hasLength(1));
    expect(lookups, isEmpty);
    await visit('reopened');
    final turn =
        (await get('ai/turns?submissionId=$submission'))['turns'].single;
    expect(turn['status'], 'failed');
    expect(turn['error']['code'], 'tool_id');
    expect(turn['session']['messages'], hasLength(1));
    expect(turn['canRetryReadOnly'], isFalse);
  });

  test('a denied news lookup keeps the answer without inventing evidence',
      () async {
    assistantText = '不能核实最新消息，可以先说明背景。';
    script.add([
      _call('denied', 'search_web', {'query': private})
    ]);
    final reply = await reopen(await submit(latest: true));
    expect(reply['content'], assistantText);
    expect(requests, hasLength(2));
    expect(offered(0), isNot(contains('search_web')));
    expect(lookups, isEmpty);
    skipped('denied', 'tool_denied');
    expect(reply['toolSteps'].single['details'], isNull);
  });

  for (final mixed in [false, true]) {
    test(
        'a model may correct a name while keeping all other tools (mixed: $mixed)',
        () async {
      assistantText = '$answer https://example.org/article';
      script.addAll([
        [
          _call('wrong', 'web_search', {'query': private}),
          if (mixed) _call('calc', 'calculator', {'expression': '6*7'}),
        ],
        [
          _call('right', 'search_web', {'query': 'public fixture'})
        ],
      ]);
      final reply = await reopen(await submit(
          network: true, question: '这次搜索渡口消息${mixed ? "，顺便用计算器算 6*7" : ""}'));
      expect(requests, hasLength(3));
      expect(offered(0),
          containsAll(['search_web', 'current_time', 'calculator']));
      expect(offered(0), isNot(contains('web_search')));
      expect(offered(1), offered(0));
      expect(offered(2), offered(0));
      skipped('wrong', 'tool_denied');
      expect(lookups, hasLength(1));
      expect(lookups.single['query'], 'public fixture');
      expect(output('right')['results'].single['snippet'], 'SOURCE_MARKER');
      expect(reply['content'], assistantText);
      final steps = (reply['toolSteps'] as List).cast<_Json>();
      expect(steps.map((s) => s['status']),
          ['skipped', if (mixed) 'success', 'success']);
      expect(
          steps.last['details'].single['url'], 'https://example.org/article');
    });
  }

  test('repeated denial still allows an independent call in the next batch',
      () async {
    script.addAll([
      [
        _call('denied', 'search_web', {'query': private})
      ],
      [
        _call('again', 'search_web', {'query': private}),
        _call('late', 'calculator', {'expression': '7*7'}),
      ],
    ]);
    final steps = await ask();
    skipped('denied', 'tool_denied');
    skipped('again', 'tool_denied');
    expect(steps.map((s) => s['status']), ['skipped', 'skipped', 'success']);
    expect(steps.last['result'], 49);
  });

  test('denied web access is reported to Responses without an outbound lookup',
      () async {
    script.add([
      _call('denied', 'search_web', {'query': private})
    ]);
    final steps = await ask();
    skipped('denied', 'tool_denied');
    expect(steps.single['name'], 'search_web');
    expect(steps.single['status'], 'skipped');
    expect(steps.single['code'], 'tool_denied');
  });

  test(
      'an unadvertised tool never becomes callable or appears as a successful action',
      () async {
    script.add([
      _call('unknown', 'unprovided_action', {'value': private})
    ]);
    final steps = await ask();
    skipped('unknown', 'tool_denied');
    expect(steps.single['status'], 'skipped');
    expect(steps.single['code'], 'tool_denied');
    expect(offered(0), isNot(contains('unprovided_action')));
  });

  test(
      'independent arithmetic survives unadvertised network and write calls in one batch',
      () async {
    script.add([
      _call('web', 'search_web', {'query': private}),
      _call('calc', 'calculator', {'expression': '6*7'}),
      _call('draft', 'create_book_note', {'text': private}),
    ]);
    final steps = await ask();
    skipped('web', 'tool_denied');
    skipped('draft', 'tool_denied');
    expect(num.parse(output('calc')['result'].toString()), 42);
    expect(steps.map((s) => s['status']), ['skipped', 'success', 'skipped']);
    expect(steps[1]['result'], 42);
  });

  test('parallel lookups each return real sources without hidden discovery',
      () async {
    script.add([
      _call('standard', 'search_web', {'query': 'public fixture'}),
      _call('more', 'search_web', {'query': 'another public fixture'}),
    ]);
    final reply = await reopen(await submit(
        network: true,
        history: true,
        question: '请分别搜索两项标准的最新消息，各给一条有链接的官方来源。'));
    expect(requests, hasLength(2));
    expect(
        offered(0),
        unorderedEquals([
          'calculator',
          'current_time',
          'search_chat_metadata',
          'search_web'
        ]));
    expect(offered(1), offered(0));
    expect(lookups.map((m) => m['query']),
        ['public fixture', 'another public fixture']);
    for (final id in ['standard', 'more']) {
      expect(output(id)['results'].single['snippet'], 'SOURCE_MARKER');
    }
    final steps = (reply['toolSteps'] as List).cast<_Json>();
    expect(steps, hasLength(2));
    for (final step in steps) {
      expect(step['name'], 'search_web');
      expect(step['status'], 'success');
      expect(step['details'].single['url'], 'https://example.org/article');
    }
  });

  for (final (label, bad) in <(String, _Json)>[
    ('extra field', {'query': private, 'second': 'not supported'}),
    (
      'list',
      {
        'query': [private, 'not supported']
      }
    ),
    ('empty', {'query': '    '}),
    ('non-string', {'query': 99}),
  ]) {
    test('a malformed search ($label) can be corrected before any dispatch',
        () async {
      script.addAll([
        [_call('malformed', 'search_web', bad)],
        [
          _call('corrected', 'search_web', {'query': 'public fixture'})
        ],
      ]);
      final reply = await reopen(await submit(
          network: true, history: true, question: '请分别联网搜索两项标准的最新消息。'));
      expect(requests, hasLength(3));
      expect(offered(0), containsAll(['search_web', 'search_chat_metadata']));
      final schema = (requests.first['tools'] as List)
          .singleWhere((t) => t['name'] == 'search_web')['parameters'];
      expect(schema['additionalProperties'], isFalse);
      expect(schema['required'], ['query']);
      expect(schema['properties']['query']['type'], 'string');
      expect(schema['properties']['query']['maxLength'], isNull);
      expect(offered(1), offered(0));
      expect(lookups, hasLength(1));
      expect(lookups.single['query'], 'public fixture');
      skipped('malformed', 'tool_input');
      expect(output('corrected')['results'].single['snippet'], 'SOURCE_MARKER');
      expect(reply['content'], answer);
    });
  }

  test('a model can correct repeated argument errors and then search',
      () async {
    script.addAll([
      [
        _call('bad', 'search_web', {
          'query': [private]
        })
      ],
      [
        _call('bad-again', 'search_web', {'query': private, 'bogus': true})
      ],
      [
        _call('recovered', 'search_web', {'query': 'q' * 600})
      ],
    ]);
    final reply = await reopen(await submit(network: true, question: '搜索渡口消息'));
    expect(lookups.single['query'], 'q' * 600);
    expect(requests, hasLength(4));
    skipped('bad', 'tool_input');
    skipped('bad-again', 'tool_input');
    expect(reply['toolSteps'].last['status'], 'success');
    expect(reply['content'], answer);
  });

  for (final question in [
    '请搜索渡口的最新消息。',
    '请上网查明天的天气预报。',
    '别联网，只看本地的最新消息。',
    '搜索我的聊天记录中有关渡口的最新消息。',
    '列出你现在能使用的所有工具，并测试全部工具。',
    'Do you have access to tools?',
  ]) {
    test('the same grants stay available without forcing a lookup ($question)',
        () async {
      final reply = await reopen(await submit(
          network: true, history: true, rename: true, question: question));
      expect(
          offered(0),
          unorderedEquals([
            'calculator',
            'current_time',
            'search_chat_metadata',
            'manage_chats',
            'search_web'
          ]));
      expect(requests, hasLength(1));
      expect(lookups, isEmpty);
      expect(reply['content'], answer);
      expect(reply['toolSteps'] ?? [], isEmpty);
      final raw = jsonEncode(requests.single);
      expect(raw, contains('只向联网服务发送必要的公开检索词'));
      expect(raw, contains('遵守读者指定的资料范围和不联网要求'));
      expect(raw, contains('只依据真实回执'));
      expect(raw, isNot(contains('discover_tools')));
    });
  }

  test('progress in a tool step stays separate from the final answer',
      () async {
    firstText = true;
    script.add([_call('clock', 'current_time')]);
    final stream = await submit(question: '是什么时间？');
    final reply = await reopen(stream);
    expect(stream, contains('event: toolSteps'));
    expect(reply['content'], answer);
    final steps = reply['toolSteps'] as List;
    expect(steps.first, {
      'name': 'assistant_progress',
      'status': 'success',
      'text': progress,
    });
    expect(steps.last['name'], 'current_time');
    expect(steps, hasLength(2));
    expect(jsonEncode(reply), isNot(contains('opaque-')));
    final old = (await get('ai/sessions'))['sessions'].single as _Json;
    expect(doneText(await submit(question: '继续', previous: old)), answer);
    expect(jsonEncode(requests.last), isNot(contains(progress)));
  });

  test(
      'short follow-ups use current grants without inferring an earlier lookup',
      () async {
    await reopen(await submit(network: true, question: '请联网查渡口的最新消息。'));
    for (final text in ['再试一次，查到没有？', '重试', '不用联网。']) {
      final old = (await get('ai/sessions'))['sessions'].single as _Json;
      final stream = await submit(network: true, question: text, previous: old);
      expect(doneText(stream), answer);
      expect(offered(requests.length - 1), offered(0));
      expect(lookups, isEmpty);
    }
    final old = (await get('ai/sessions'))['sessions'].single as _Json;
    script.add([
      _call('ungranted', 'search_web', {'query': private})
    ]);
    expect(doneText(await submit(question: '重试', previous: old)), answer);
    expect(offered(requests.length - 1), isNot(contains('search_web')));
    expect(lookups, isEmpty);
    expect(output('ungranted')['code'], 'tool_denied');
  });

  for (final hidden in [
    '<think>PRIVATE_TOOL_ARGUMENT</think>',
    '<think>PRIVATE_TOOL_ARGUMENT'
  ]) {
    test(
        'private-only text keeps receipts and never creates an answer (${hidden.length})',
        () async {
      assistantText = hidden;
      script.add([
        _call('wrong', 'unprovided_action'),
        _call('ok', 'calculator', {'expression': '6*7'})
      ]);
      final stream = await submit(question: '用计算器计算 6*7。');
      expect(stream, contains('event: error'));
      expect(stream, isNot(contains('event: done')));
      expect(stream, isNot(contains(private)));
      expect(requests, hasLength(2));
      await visit('reopened');
      final turn =
          (await get('ai/turns?submissionId=$submission'))['turns'].single;
      expect(turn['status'], 'failed');
      expect(turn['error']['code'], 'model_empty');
      expect(turn['messageId'], isNull);
      expect(turn['session']['messages'], hasLength(1));
      expect(turn['toolSteps'].last['result'], 42);
      expect(jsonEncode(turn), isNot(contains(private)));
    });
  }

  for (final question in [
    '怎么开启联网搜索？',
    '联网搜索和本地检索有什么区别？',
    '联网搜索失败了怎么办？',
    'What is the difference between search the web and local search?',
  ]) {
    test('an explanation of search itself needs no source ($question)',
        () async {
      final reply =
          await reopen(await submit(network: true, question: question));
      expect(reply['content'], answer);
      expect(lookups, isEmpty);
    });
  }

  for (final question in [
    '帮我搜索《小王子》这本书的最新出版信息。',
    '帮我搜索《小王子》的最新出版信息。',
    '请联网搜索这本书的出版信息。',
  ]) {
    test('public news about a book is not a private text lookup ($question)',
        () async {
      script.add([
        _call('public', 'search_web', {'query': '小王子 出版'})
      ]);
      final reply =
          await reopen(await submit(network: true, question: question));
      expect(offered(0), contains('search_web'));
      expect(lookups, hasLength(1));
      expect(reply['content'], answer);
      expect(reply['toolSteps'].single['status'], 'success');
    });
  }

  test('news lookup still allows an explicitly requested chat lookup',
      () async {
    script.add([
      _call('chat', 'search_chat_metadata', {'currentOnly': true}),
      _call('web', 'search_web', {'query': 'public fixture'}),
    ]);
    final reply = await reopen(await submit(
        network: true, history: true, question: '搜索渡口的最新消息，再查看本次会话的标题。'));
    expect(offered(0), containsAll(['search_web', 'search_chat_metadata']));
    expect(lookups, hasLength(1));
    expect(reply['toolSteps'].map((step) => step['status']),
        ['success', 'success']);
  });

  test('a model may repeat the same lookup across rounds and within a batch',
      () async {
    script.addAll([
      [
        _call('first', 'search_web', {'query': 'public fixture'})
      ],
      [
        for (var i = 0; i < 13; i++)
          _call('repeat-$i', 'search_web', {'query': 'public fixture'})
      ]
    ]);
    final steps = await ask(network: true, latest: true);
    expect(lookups, hasLength(14));
    expect(steps, hasLength(14));
    for (final step in steps) {
      expect(step['status'], 'success');
      expect(step['details'].single['url'], 'https://example.org/article');
    }
    expect(output('first')['results'].single['snippet'], 'SOURCE_MARKER');
    expect(output('repeat-12')['results'].single['snippet'], 'SOURCE_MARKER');
  });

  test('repeated independent clock calls and arithmetic all execute', () async {
    script.add([
      _call('clock', 'current_time'),
      _call('extra', 'current_time'),
      _call('calc', 'calculator', {'expression': '6*7'}),
    ]);
    final steps = await ask();
    expect(output('clock')['utcIso'], isNotEmpty);
    expect(output('extra')['utcIso'], isNotEmpty);
    expect(num.parse(output('calc')['result'].toString()), 42);
    expect(steps.map((s) => s['status']), ['success', 'success', 'success']);
  });
}
