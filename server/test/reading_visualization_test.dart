import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/routes/passage_discussions.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:anx_cloud_server/services/reading_visualization.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

import 'model_frames.dart';

const view = {
  'title': '本地交互示例',
  'text': '变化量为 1。',
  'html': '''
<style>@import url(https://example.invalid/block);</style>
<a href="https://example.invalid/link">No navigation</a>
<img src="https://example.invalid/image">
<iframe src="https://example.invalid/frame"></iframe>
<p id="status"></p><button id="ask">继续讨论</button>
<script>
openwebui.sendMessage('not a gesture');
document.getElementById('status').textContent =
  [typeof fetch,typeof WebSocket,typeof parent,typeof localStorage,typeof indexedDB].join(' ');
document.getElementById('ask').addEventListener('click',()=>{
  openwebui.sendMessage('请解释第二步。');openwebui.sendMessage('second');
});
</script>'''
};

String receipt({bool accepted = true, String status = 'success', Map? saved}) {
  String encode(Object data) =>
      Uri.encodeComponent(base64Encode(utf8.encode(jsonEncode(data))));
  final input = encode(saved ??
      {
        'title': '原生历史',
        'html': '<p>旧版标签</p><script>const sec="HIDDEN";</script>'
      });
  final output = encode({
    'name': 'render_visualization',
    'status': 'ok',
    'data': {'accepted': accepted}
  });
  return "<tool-step name='render_visualization' status='$status' input_b64='$input' output_b64='$output'/>";
}

Map<String, dynamic> session() => {
      'id': 'example',
      'updatedAt': 123,
      'createdAt': 120,
      'completed': true,
      'messages': <Map<String, dynamic>>[
        {
          'type': 'human',
          'content': {'type': 'text', 'content': '问题'}
        },
        {'type': 'ai', 'content': '同一条回复'},
        {'type': 'ai', 'content': '', 'reasoningContent': receipt()},
        {
          'type': 'ai',
          'content': '',
          'reasoningContent': receipt(accepted: false)
        },
        {
          'type': 'ai',
          'content': '',
          'reasoningContent': receipt(status: 'failed')
        },
        {'type': 'ai', 'content': receipt()},
        {'type': 'ai', 'content': '保留文字'},
        {'type': 'ai', 'content': '界面故障'},
        {'type': 'ai', 'content': '<think>${receipt()}</think>历史答案'},
      ],
      '_webMeta': <Map<String, dynamic>>[
        {'visualization': view},
        {'visualization': view},
        {},
        {},
        {},
        {},
        {
          'visualization': {...view, 'html': null}
        },
        {
          'visualization': {
            ...view,
            'html': '<p>Fail</p><script>throw Error();</script>'
          }
        },
      ]
    };

Future<Map<String, dynamic>> study() async => {
      'title': '抄书与借阅',
      'text': '三天累计抄写 4、9、12 页。小舟把书借给阿青，阿青转交小夏。',
      'html': await File('../test/fixtures/visualization_study.html')
          .readAsString(),
      'sources': [1, 2],
    };

void main() {
  test('visual tool accepts only offline input and returns a small receipt',
      () async {
    final accepted = <Map>[];
    final tool = visualizationTool(accepted.add);
    expect(await tool.invoke(jsonEncode(view)),
        {'accepted': true, 'viewIndex': 0});
    for (final item in [
      {...view, 'html': '', 'action': 'send'},
      {
        ...view,
        'html': '',
        'sources': [0]
      },
      {...view, 'title': ''},
      {...view, 'text': ''},
      {
        ...view,
        'sources': [0]
      },
      {...view, 'action': 'send'},
    ]) {
      await expectLater(tool.invoke(item), throwsFormatException);
    }
    expect(accepted, [view]);
  });

  test(
      'large views and fallback text round trip without sending HTML to history lists',
      () async {
    final record = session();
    final long = {
      'title': '标题' * 100 + '尾',
      'text': '说明' * 10000 + '末字',
      'html': '<p>${'图' * 250000}图尾</p>',
      'sources': List.generate(120, (i) => i + 1),
    };
    final tool = visualizationTool(
        (input) => record['_webMeta'][1]['visualization'] = input);
    expect(await tool.invoke(long), {'accepted': true, 'viewIndex': 0});
    final bad =
        await tool.invoke({...long, 'html': '<p onclick="no()">bad</p>'});
    expect(bad['accepted'], isFalse);
    final restored = jsonDecode(jsonEncode(record));
    final summary = visualizationSummary(restored, 1)!;
    expect(summary['available'], isTrue);
    final fallback = summary['additionalViews'].single;
    expect(fallback['available'], isFalse);
    for (final item in [summary, fallback]) {
      for (final key in ['title', 'text', 'sources']) {
        expect(item[key], long[key]);
      }
      expect(item.containsKey('html'), isFalse);
    }
    expect(jsonEncode(restored), isNot(contains('onclick')));
  });

  test(
      'a saved text-only view keeps its visible sources in passage discussions',
      () async {
    final record = session();
    late Document saved;
    final tool = visualizationTool((input) {
      saved = input;
      record['_webMeta'][1]['visualization'] = input;
    });
    final result = await tool.invoke({
      ...view,
      'html': '<button onclick="blocked()">x</button>',
      'sources': [7]
    });
    expect(result['accepted'], isFalse);
    await tool.invoke({
      ...view,
      'sources': [8]
    });
    final restored = visualizationSummary(jsonDecode(jsonEncode(record)), 1)!;
    expect(restored['available'], isFalse);
    expect(restored['sources'], [7]);
    expect(restored['additionalViews'].single['available'], isTrue);
    for (final value in [saved, restored]) {
      final reply = <String, dynamic>{
        'id': 'reply',
        'role': 'assistant',
        'content': '参考图表',
        'visualization': value,
        'citations': [
          for (final index in [7, 8, 9]) {'index': index, 'locator': 'p$index'}
        ]
      };
      final related = await discussionQuestions({
        'id': 'chart',
        'messages': <Document>[
          {'id': 'q', 'role': 'user', 'content': '问题'},
          reply
        ]
      }, (source) async => source['locator']);
      expect(related.single['answers'].single['locators'], ['p7', 'p8']);
    }
  });

  test('native history retains every chart and a rejected draft only as text',
      () {
    final record = session();
    final text = '旧版替代文字' * 1200 + '末字';
    final failed =
        receipt(status: 'failed', saved: {'text': text, 'oversize': true});
    final large =
        receipt(saved: {'title': '不应激活', 'text': text, 'html': '图' * 90000});
    record['messages'][2]['reasoningContent'] =
        '${receipt()}$failed$large${receipt()}';
    final summary = visualizationSummary(record, 2)!;
    final more = summary['additionalViews'] as List;
    expect(summary['available'], isTrue);
    expect(more, hasLength(3));
    for (final item in more.take(2)) {
      expect(item['text'], text);
      expect(item['available'], isFalse);
      expect(item.containsKey('html'), isFalse);
    }
    expect(more.last['text'], '旧版标签');
    expect(more.last['available'], isTrue);
  });

  test(
      'older native title updates keep Web charts and complete plain alternatives',
      () async {
    final dir = Directory.systemTemp.createTempSync('anx-viz-sync-');
    final app = AnxCloudApp(dataDir: dir.path);
    addTearDown(() async {
      await app.close();
      dir.deleteSync(recursive: true);
    });
    final db = app.db;
    final answer = '图表中的可读说明' * 1600 + '结尾';
    late Document saved;
    final tool = visualizationTool((input) => saved = input);
    await tool.invoke(
        {'title': '示例', 'text': answer, 'html': '<p>${'图' * 90000}</p>'});
    await tool.invoke({'title': '失效示例', 'text': answer, 'html': ''});
    final row = ConversationCodec.append(
        null,
        {
          'id': 'native-test',
          'updatedAtMs': 100,
          '_visualization': saved,
          'messages': [
            {'role': 'user', 'content': '画图', 'id': 'q'},
            {'role': 'assistant', 'content': answer, 'id': 'a'},
          ],
        },
        0);
    Future<void> put(Document data) => db.writeTxn(() {
          db.putAiHistoryBundleInTxn(bundle: {
            'baseRevision': db.historyRevision,
            'conversations': [data],
          }, sourceDevice: 'test');
        });
    await put(row);
    final native = db.getAiHistoryBundle()['conversations'].single;
    expect(native['messages'].last['content'], answer);
    expect(native.containsKey('_webMeta'), isFalse);
    expect(jsonEncode(native), isNot(contains('<p>')));
    await put({...native, 'customTitle': '手机端改名', 'updatedAt': 101});
    final restored = db.getAiHistoryBundle(web: true)['conversations'].single;
    final summary = restored['messages'].last['visualization'];
    expect(summary['available'], isTrue);
    expect(summary['text'], answer);
    expect(summary['additionalViews'].single['available'], isFalse);
    expect(summary['additionalViews'].single['text'], answer);
  });

  test('bad HTML keeps only the verified plain alternative and source numbers',
      () async {
    final record = session();
    for (final html in [
      '<script src="https://example.invalid/code"></script>',
      '<button onclick="bad()">a</button>',
      '<script type="module">import bad</script>',
      '',
    ]) {
      final tool = visualizationTool(
          (input) => record['_webMeta'][1]['visualization'] = input);
      final result = await tool.invoke({
        ...view,
        'html': html,
        'sources': [2, 1]
      });
      expect(result['accepted'], isFalse);
      expect(
          result.keys, unorderedEquals(['accepted', 'fallback', 'viewIndex']));
      expect(result['viewIndex'], 0);
      expect(result['fallback'], contains('plain text'));
      final plain = {
        'title': view['title'],
        'text': view['text'],
        'sources': [2, 1]
      };
      expect(record['_webMeta'][1]['visualization'], plain);
      expect(visualizationSummary(record, 1), {...plain, 'available': false});
    }
  });

  test(
      'repeated views preserve earlier HTML, text fallbacks and stable indices',
      () async {
    final record = session();
    final tool = visualizationTool(
      (input) => record['_webMeta'][1]['visualization'] = input,
    );
    final first = await tool.invoke(view);
    expect(first, {'accepted': true, 'viewIndex': 0});
    await expectLater(
        tool.invoke({
          ...view,
          'additionalViews': [view]
        }),
        throwsFormatException);
    final second = await tool.invoke({...view, 'title': '文字', 'html': ''});
    expect(second['viewIndex'], 1);
    expect(second['accepted'], isFalse);
    final third = await tool.invoke({
      ...view,
      'title': '修正',
      'html': '<p>new</p>',
      'sources': [2]
    });
    expect(third, {'accepted': true, 'viewIndex': 2});
    final stored = record['_webMeta'][1]['visualization'];
    expect(stored['html'], view['html']);
    expect(stored['additionalViews'][0], isNot(contains('html')));
    expect(stored['additionalViews'][1]['html'], '<p>new</p>');
    final summary = visualizationSummary(record, 1)!;
    expect(summary['available'], isTrue);
    expect(summary['additionalViews'], [
      {'title': '文字', 'text': view['text'], 'available': false},
      {
        'title': '修正',
        'text': view['text'],
        'available': true,
        'sources': [2]
      },
    ]);
    expect(jsonEncode(summary), isNot(contains('html')));
    expect(jsonEncode(summary), isNot(contains('example.invalid')));
    // Damage to one entry must not shift later indices in the visible list.
    stored['additionalViews'][0] = <String, dynamic>{};
    final repaired = visualizationSummary(record, 1)!;
    expect(repaired['additionalViews'][0]['available'], isFalse);
    expect(repaired['additionalViews'][1]['title'], '修正');
  });

  test(
      'a saved turn keeps all views through reload and ignores browser-supplied HTML',
      () async {
    late Document stored;
    final tool = visualizationTool((input) => stored = input);
    await tool.invoke({...view, 'title': '文字', 'html': ''});
    await tool.invoke(view);
    await tool.invoke({...view, 'title': '第三项', 'html': '<p>third</p>'});
    final row = ConversationCodec.append(
        null,
        {
          'id': 'stored',
          'updatedAtMs': 100,
          '_visualization': stored,
          'messages': [
            {'role': 'user', 'content': '画图', 'id': 'q'},
            {'role': 'assistant', 'content': '说明', 'id': 'a'},
          ],
        },
        0);
    final reloaded = jsonDecode(jsonEncode(row)) as Document;
    final visible = ConversationCodec.web(reloaded, 1);
    final summary = visible['messages'].last['visualization'];
    expect(summary['available'], isFalse);
    expect(summary['additionalViews'].map((v) => v['title']),
        [view['title'], '第三项']);
    expect(jsonEncode(visible), isNot(contains('example.invalid')));
    expect(jsonEncode(visible), isNot(contains('third</p>')));
    summary['additionalViews'][1]['html'] = '<p>browser override</p>';
    final renamed = ConversationCodec.append(
        reloaded,
        {
          ...visible,
          'customTitle': '改名',
          'updatedAtMs': 200,
        },
        1);
    final saved = renamed['_webMeta'].last['visualization'];
    expect(saved, stored);
    expect(jsonEncode(saved), isNot(contains('browser override')));
    expect(visualizationSummary(renamed, 1), visualizationSummary(reloaded, 1));
  });

  test(
      'same-batch views and a later correction stay ordered in model results and receipts',
      () async {
    const name = 'render_visualization';
    final stored = session();
    final tool = visualizationTool(
        (input) => stored['_webMeta'][1]['visualization'] = input);
    Json call(String id, String html) => {
          ...toolCall(id, name),
          'arguments': jsonEncode({'title': id, 'text': '说明', 'html': html}),
        };
    final frames = [
      [
        call('first', '<p>first</p>'),
        call('bad', ''),
        call('third', '<p>third</p>')
      ],
      [call('fixed', '<p>corrected</p>')],
      <Json>[],
    ];
    final outputs = <List<Json>>[];
    final client = MockClient((req) async {
      final body = jsonDecode(utf8.decode(req.bodyBytes));
      expect(body['tools'].single['name'], name);
      outputs.add([
        for (final item in body['input'])
          if (item['type'] == 'function_call_output')
            jsonDecode(item['output']) as Json,
      ]);
      return http.Response(
          jsonEncode(modelFrame('responses', frames.removeAt(0))), 200,
          headers: {'content-type': 'application/json'});
    });
    addTearDown(client.close);
    List<Json> receipts = [];
    await streamModel(client,
        provider: {
          'model': 'test',
          'baseUrl': 'http://localhost',
          'protocol': 'responses'
        },
        systemPrompt: '',
        messages: const [
          {'role': 'user', 'content': '画几个示例'}
        ],
        chatTurn: true,
        stream: false,
        onDelta: (_) {},
        onToolSteps: (values) => receipts = values,
        tools: {name: tool});
    expect(frames, isEmpty);
    expect(outputs[1].map((e) => e['accepted']), [true, false, true]);
    expect(outputs.last.map((e) => e['viewIndex']), [0, 1, 2, 3]);
    expect(receipts.map((e) => e['status']),
        ['success', 'failed', 'success', 'success']);
    expect(receipts.map((e) => e['viewIndex']), [0, 1, 2, 3]);
    expect(jsonEncode(receipts), isNot(contains('corrected')));
    final summary = visualizationSummary(stored, 1)!;
    expect(summary['title'], 'first');
    expect(summary['additionalViews'].map((v) => v['title']),
        ['bad', 'third', 'fixed']);
  });

  test('one offline tool can combine a chart, relationship map and flashcards',
      () async {
    final accepted = <Map>[];
    final tool = visualizationTool(accepted.add);
    final input = await study();
    expect(await tool.invoke(jsonEncode(input)),
        {'accepted': true, 'viewIndex': 0});
    expect(accepted, [input]);
    expect(tool.schema['required'], ['title', 'text', 'html']);
    final guide = tool.schema['properties']['html']['description'];
    expect(guide, isNot(contains('256 KiB')));
    expect(guide, contains('addEventListener'));
    for (final word in [
      'charts',
      'relationship maps',
      'flashcards',
      'sources',
      'draft'
    ]) {
      expect(tool.description, contains(word));
    }
  });

  test(
      'only assistant metadata or successful native receipts produce view summaries',
      () {
    final record = session();
    final live = visualizationSummary(record, 1)!;
    expect(live['text'], view['text']);
    expect(live.containsKey('html'), isFalse);
    for (final i in [2, 8]) {
      expect(visualizationSummary(record, i),
          {'title': '原生历史', 'text': '旧版标签', 'available': true});
    }
    for (final i in [-1, 0, 3, 4, 5, 9]) {
      expect(visualizationSummary(record, i), isNull, reason: 'position $i');
    }
    expect(visualizationSummary(record, 6), containsPair('available', false));
  });

  test(
      'authenticated explicit view is bound to the exact library, revision and position',
      () async {
    final dir = Directory.systemTemp.createTempSync('anx-viz-');
    final app = AnxCloudApp(dataDir: dir.path);
    final server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    addTearDown(() async {
      await server.close(force: true);
      await app.close();
      dir.deleteSync(recursive: true);
    });
    final id =
        await app.auth.issueDeviceToken(deviceName: 'web-viz', platform: 'web');
    final base = 'http://127.0.0.1:${server.port}';
    final headers = {
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'authorization': 'Bearer ${id.token}',
      'x-anx-visualization': 'open'
    };
    final data = session();
    final combined = visualizationTool(
        (input) => data['_webMeta'][1]['visualization'] = input);
    await combined.invoke(view);
    await combined.invoke({...view, 'html': ''});
    await combined
        .invoke({...view, 'title': '另一个视图', 'html': '<p>Second view</p>'});
    if (Platform.environment.containsKey('ANX_VISUALIZATION_CHECK')) {
      final bond =
          await File('../test/fixtures/visualization_bond.html').readAsString();
      data['_webMeta'].add(<String, dynamic>{});
      Future<Map> addMessage(Map input) => visualizationTool((v) {
            data['messages'].add({'type': 'ai', 'content': v['text']});
            data['_webMeta'].add({'visualization': v});
          }).invoke(input);
      await addMessage(
          {'title': '调整市场利率', 'text': '年利率提高时，债券现价下降。', 'html': bond});
      await addMessage(await study());
      final rejected = await addMessage(
          {...view, 'html': '<button onclick="bad()">a</button>'});
      expect(rejected['accepted'], isFalse);
      expect(visualizationSummary(data, 11), containsPair('available', false));
    }
    app.db.db.execute(
        'INSERT INTO ai_sessions(session_id,payload_json,hlc,server_seq) VALUES(?,?,?,?)',
        [
          'example',
          jsonEncode(data),
          app.db.nextServerHlc(nodeId: 'test').encode(),
          42
        ]);
    Future<http.Response> get(
            {Map<String, String>? h,
            int rev = 42,
            int pos = 1,
            String? index}) =>
        http.get(
            Uri.parse(
                '$base/api/ai/visualization?sessionId=example&revision=$rev&position=$pos&url=https://example.invalid${index == null ? "" : "&viewIndex=$index"}'),
            headers: h ?? headers);
    expect((await get(h: {})).statusCode, 401);
    expect(
        (await get(h: {...headers}..remove('x-anx-visualization'))).statusCode,
        403);
    for (final field in ['x-anx-library', 'x-anx-generation']) {
      expect((await get(h: {...headers, field: 'other'})).statusCode, 409);
    }
    expect((await get(rev: 41)).statusCode, 409);
    expect((await get(rev: 41, index: '2')).statusCode, 409);
    for (final index in ['-1', 'no', '1.5']) {
      expect((await get(index: index)).statusCode, 400);
    }
    expect((await get(index: '0')).statusCode, 200);
    expect((await get(index: '1')).statusCode, 422);
    expect((await get(index: '2')).statusCode, 200);
    expect((await get(index: '3')).statusCode, 422);
    expect((await get(index: '2', pos: 2)).statusCode, 422);
    for (final pos in [0, 3, 4, 5, 6, 11, 12]) {
      expect((await get(pos: pos)).statusCode, 422);
    }
    final first = await get();
    expect(first.statusCode, 200);
    expect(first.headers['cache-control'], contains('no-store'));
    expect(first.headers['content-type'], contains('application/json'));
    expect(first.body, isNot(contains('example.invalid')));
    expect(jsonDecode(first.body)['document'], contains("connect-src 'none'"));
    expect(jsonDecode(first.body)['channel'],
        isNot(jsonDecode((await get()).body)['channel']));
    expect((await get(pos: 2)).statusCode, 200);
    if (Platform.environment['ANX_VISUALIZATION_CHECK']
        case final String script) {
      final proc = await Process.start('node', [
        script
      ], environment: {
        'VIZ_URL': base,
        'VIZ_TOKEN': id.token,
        'VIZ_LIBRARY': app.db.libraryId,
        'VIZ_GENERATION': app.db.generation,
        'VIZ_SUMMARIES': jsonEncode({
          for (final i in [1, 2, 6, 7, 9, 10])
            '$i': visualizationSummary(data, i)
        }),
      });
      final stdout = proc.stdout.transform(utf8.decoder).forEach(print);
      final stderr = proc.stderr.transform(utf8.decoder).forEach(print);
      final result = await proc.exitCode;
      await Future.wait([stdout, stderr]);
      expect(result, 0);
    }
    // A grant can change without changing the saved transcript revision.
    final web = await app.auth
        .createWebSession(deviceName: 'web-viz', userAgent: 'test');
    final browser = {
      ...headers,
      'cookie': 'anx_session=${web.sessionToken}',
      'x-anx-device': web.deviceId,
      'x-anx-client': 'web'
    }..remove('authorization');
    void grant(String key, Map value) {
      app.db.db.execute(
          'INSERT OR REPLACE INTO web_state(state_key,state_value,revision,session_id) VALUES(?,?,1,?)',
          [
            key,
            jsonEncode(value),
            key.startsWith('chat-tools') ? 'example' : null
          ]);
    }

    const local = 'chat-tools-v1.example';
    const defaults = 'tool-defaults-v1';
    const enabled = {'render_visualization': true};
    const disabled = {'render_visualization': false};
    expect((await get(h: browser)).statusCode, 403);
    grant(local, enabled);
    expect((await get(h: browser)).statusCode, 200);
    expect((await get(h: browser, pos: 2)).statusCode, 200);
    grant(defaults, disabled);
    expect((await get(h: browser)).statusCode, 403);
    expect((await get()).statusCode, 403);
    grant(defaults, enabled);
    grant(local, disabled);
    expect((await get(h: browser, index: '2')).statusCode, 403);
    grant(local, {'allOff': true});
    expect((await get(h: browser, pos: 2)).statusCode, 403);
    grant(local, {});
    expect((await get(h: browser, index: '2')).statusCode, 200);
    grant(defaults, {'allOff': true});
    final denied = await get(h: browser);
    expect(denied.statusCode, 403);
    expect(denied.body, isNot(contains('document')));
    expect(visualizationSummary(data, 1)!['text'], view['text']);
    grant(defaults, {});
    app.db.db.execute('UPDATE ai_sessions SET is_deleted=1');
    expect((await get()).statusCode, 409);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
