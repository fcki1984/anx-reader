import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/reading_visualization.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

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

String receipt({bool accepted = true, String status = 'success'}) {
  String encode(Object data) =>
      Uri.encodeComponent(base64Encode(utf8.encode(jsonEncode(data))));
  final input = encode({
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
          'visualization': {...view, 'html': '界' * 90000}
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
  test(
      'visual tool accepts only bounded offline input and returns a small receipt',
      () async {
    final accepted = <Map>[];
    final tool = visualizationTool(accepted.add);
    expect(await tool.invoke(jsonEncode(view)), {'accepted': true});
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

  test('bad HTML keeps only the verified plain alternative and source numbers',
      () async {
    final record = session();
    final tool = visualizationTool(
        (input) => record['_webMeta'][1]['visualization'] = input);
    for (final html in [
      '图' * 90000,
      '<script src="https://example.invalid/code"></script>',
      '<button onclick="bad()">a</button>',
      '<script type="module">import bad</script>',
      '',
    ]) {
      final result = await tool.invoke({
        ...view,
        'html': html,
        'sources': [2, 1]
      });
      expect(result['accepted'], isFalse);
      expect(result.keys, unorderedEquals(['accepted', 'fallback']));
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

  test('one offline tool can combine a chart, relationship map and flashcards',
      () async {
    final accepted = <Map>[];
    final tool = visualizationTool(accepted.add);
    final input = await study();
    expect(await tool.invoke(jsonEncode(input)), {'accepted': true});
    expect(accepted, [input]);
    expect(tool.maxUses, 1);
    expect(tool.schema['required'], ['title', 'text', 'html']);
    final guide = tool.schema['properties']['html']['description'];
    expect(guide, contains('256 KiB'));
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
    if (Platform.environment.containsKey('ANX_VISUALIZATION_CHECK')) {
      final bond =
          await File('../test/fixtures/visualization_bond.html').readAsString();
      data['_webMeta'].add(<String, dynamic>{});
      final tool = visualizationTool((v) {
        data['messages'].add({'type': 'ai', 'content': v['text']});
        data['_webMeta'].add({'visualization': v});
      });
      await tool
          .invoke({'title': '调整市场利率', 'text': '年利率提高时，债券现价下降。', 'html': bond});
      await tool.invoke(await study());
      final rejected = await tool
          .invoke({...view, 'html': '<button onclick="bad()">a</button>'});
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
            {Map<String, String>? h, int rev = 42, int pos = 1}) =>
        http.get(
            Uri.parse(
                '$base/api/ai/visualization?sessionId=example&revision=$rev&position=$pos&url=https://example.invalid'),
            headers: h ?? headers);
    expect((await get(h: {})).statusCode, 401);
    expect(
        (await get(h: {...headers}..remove('x-anx-visualization'))).statusCode,
        403);
    for (final field in ['x-anx-library', 'x-anx-generation']) {
      expect((await get(h: {...headers, field: 'other'})).statusCode, 409);
    }
    expect((await get(rev: 41)).statusCode, 409);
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
    app.db.db.execute('UPDATE ai_sessions SET is_deleted=1');
    expect((await get()).statusCode, 409);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
