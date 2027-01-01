import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_cloud_server/server.dart';
import 'package:crypto/crypto.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> first, second;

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
    };
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-web-state-');
    app = AnxCloudApp(dataDir: root.path);
    handle = app.buildHandler();
    first = await visit('First browser');
    second = await visit('Second browser');
  });
  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });

  Future<Map> send(
      {String path = 'web/state',
      String method = 'GET',
      Map<String, String>? headers,
      Object? body,
      int expected = 200}) async {
    final res = await handle(Request(
        method, Uri.parse('http://127.0.0.1/api/$path'),
        headers: headers ?? first,
        body: body == null ? null : jsonEncode(body)));
    final data = jsonDecode(await res.readAsString());
    expect(res.statusCode, expected,
        reason: "$method $path ${data['error'] ?? ''}");
    expect(res.headers['cache-control'], contains('no-store'));
    return data;
  }

  Map edit(String key, String? value, [String? previous]) =>
      {'key': key, 'value': value, 'previous': previous};
  Future<Map> save(List<Map> updates,
          {bool peer = false, int expected = 200}) =>
      send(
          method: 'PATCH',
          headers: peer ? second : first,
          expected: expected,
          body: {'updates': updates});

  test('speech cache budgets preserve custom values and reject stale edits',
      () async {
    const key = 'speech.cacheMiB';
    for (final invalid in ['', '-1', '3.2', '1e3', '9007199254740992']) {
      await save([edit(key, invalid)], expected: 400);
    }
    await save([edit(key, '2048')]);
    await save([edit(key, '0', '8')], peer: true, expected: 409);
    expect((await send(headers: second))['entries'][key], '2048');
    await save([edit(key, '0', '2048')], peer: true);
    expect((await send())['entries'][key], '0');
  });

  test('large edition outline is available intact to a new browser', () async {
    const key = 'epub-outline:["book","edition"]';
    final value = jsonEncode({
      'name': '章节',
      'rows': List.generate(
          6000,
          (i) => {
                'href': 'epubcfi(/6/${2 * i + 2})',
                'rank': 1,
                'fraction': i / 6000,
                'label': '第$i章 ${'题' * 180}',
              }),
    });
    expect(value.length, greaterThan(1048576));
    await save([edit(key, value)]);
    expect((await send(headers: second))['entries'][key], value);
  });

  const draft = 'draft.["ai","","book"]';
  const tools = 'tool-defaults-v1';
  const chapter = 'bookChapter.a';
  const choice = 'chat.active-tab';

  test(
      'visits share one set of choices and drafts, including removal after a restore cursor',
      () async {
    final seq = app.db.latestSeq;
    expect(await send(), {'entries': {}, 'revision': 0, 'full': true});
    final firstReceipt = await save([
      edit(draft, '未发送'),
      edit('chat-draft-model-v1."book"', '{"pinned":true}'),
      edit('ai-scene-off-v1.inline', '1'),
      edit('speech.volume', '0.3'),
      edit('epub-outline:["book","edition"]', '{"rows":[]}'),
    ]);
    expect(firstReceipt['revision'], 1);
    expect(firstReceipt['baseRevision'], 0);
    expect((await send(headers: second))['entries'], firstReceipt['entries']);
    expect((await send(path: 'web/state?since=1'))['entries'], isEmpty);
    await save([edit('speech.volume', '0.4', '0.3')], peer: true);
    expect(await send(path: 'web/state?since=1'), {
      'entries': {'speech.volume': '0.4'},
      'revision': 2,
      'full': false
    });
    expect((await save([edit('speech.volume', '0.4', '0.3')]))['revision'], 2);
    await save([edit(draft, null, '未发送')]);
    final removed = await send(path: 'web/state?since=2', headers: second);
    expect(removed['full'], true);
    expect(removed['entries'], isNot(contains(draft)));
    expect((await send(path: 'web/state?since=999'))['full'], true);
    expect(app.db.latestSeq, seq);
  });

  test('HTTP Uint8List chunks can split a UTF-8 character in an edit',
      () async {
    final bytes = utf8.encode(jsonEncode({
      'updates': [edit(draft, '跨块草稿🌱')]
    }));
    final chunks = Stream<Uint8List>.fromIterable([
      for (final byte in bytes) Uint8List.fromList([byte])
    ]);
    final response = await handle(Request(
        'PATCH', Uri.parse('http://127.0.0.1/api/web/state'),
        headers: first, body: chunks));
    expect(response.statusCode, 200);
    expect(
        jsonDecode(await response.readAsString())['entries'][draft], '跨块草稿🌱');
    expect((await send(headers: second))['entries'][draft], '跨块草稿🌱');
  });

  test('large drafts, their previous text and large batches round trip intact',
      () async {
    final text = '合成草稿🌱\n' * 620000;
    final longKey = 'draft.${jsonEncode(['annotation', '书' * 17000])}';
    final many = [for (var i = 0; i < 80; i++) edit('bookChapter.$i', '$i')];
    final firstReceipt =
        await save([edit(draft, text), edit(longKey, '长键'), ...many]);
    expect(firstReceipt['revision'], 1);
    final entries = (await send(headers: second))['entries'] as Map;
    expect(entries, hasLength(many.length + 2));
    expect(entries[draft], text);
    expect(entries[longKey], '长键');
    await save([edit(draft, '${text}末字', text)], peer: true);
    expect((await send())['entries'][draft], '${text}末字');
    await save([edit(draft, null, '${text}末字')]);
    expect((await send(headers: second))['entries'], isNot(contains(draft)));
  });

  test('recovery cannot recreate a new draft that was saved and then sent',
      () async {
    const sent = '已经发送';
    app.db.db.execute(
        'INSERT INTO web_sent_drafts(state_key,session_id,digest) VALUES(?,?,?)',
        [draft, 's', sha256.convert(utf8.encode(sent)).toString()]);
    await save([
      {...edit(draft, sent), 'strict': true}
    ], expected: 409);
    expect((await send())['entries'], isEmpty);
    await save([
      {...edit(draft, '新追问'), 'strict': true}
    ]);
    expect((await send())['entries'][draft], '新追问');
  });

  test('a recovered edit cannot merge into a newer value or duplicate counters',
      () async {
    const key = 'personal-memory-report-v1';
    const original = '{"calls":1,"inputTokens":12,"outputTokens":6}';
    const incoming = '{"calls":2,"inputTokens":16,"outputTokens":9}';
    const remote = '{"calls":3,"inputTokens":24,"outputTokens":16}';
    await save([edit(key, original)]);
    await save([edit(key, remote, original)], peer: true);
    await save([
      {...edit(key, incoming, original), 'strict': true}
    ], expected: 409);
    expect((await send())['entries'][key], remote);
    final confirmed = await save([
      {...edit(key, remote, original), 'strict': true}
    ]);
    expect(confirmed['revision'], 2);
    await save([
      {...edit(key, incoming, remote), 'strict': 'true'}
    ], expected: 400);
    expect(app.db.webRevision, 2);
  });

  test(
      'stale device, wrong generation, unconfirmed visitor and unknown state cannot mutate the library',
      () async {
    await send(headers: {}, expected: 401);
    await send(headers: {...first, 'x-anx-generation': 'old'}, expected: 409);
    await send(
        headers: {...first, 'x-anx-device': second['x-anx-device']!},
        expected: 409);
    await send(headers: {...first}..remove('x-anx-device'), expected: 403);
    await send(
        headers: {...first}..remove('x-anx-client'),
        method: 'PATCH',
        body: {
          'updates': [edit(draft, 'denied')]
        },
        expected: 403);
    await save([edit('services.apiKey', 'no')], expected: 400);
    await save([edit('draft.["other"]', 'no')], expected: 400);
    await save([edit('chat-tools-v1.', '{}')], expected: 400);
    await save([edit(draft, 'one'), edit(draft, 'two')], expected: 400);
    await save([
      {'key': draft, 'value': 'missing base'}
    ], expected: 400);
    await save([
      {'key': draft, 'value': 3, 'previous': null}
    ], expected: 400);
    expect(app.db.webRevision, 0);
    expect((await send())['entries'], isEmpty);
  });

  test(
      'no partial update on conflict, and no overwrite from a stale draft clear or cursor',
      () async {
    await save([edit(draft, '第一稿'), edit(chapter, 'chapter one')]);
    await save([
      edit(draft, '第二稿', '第一稿'),
      edit(chapter, 'chapter two', 'chapter one')
    ], peer: true);
    expect(
        (await save([edit('speech.volume', '1'), edit(draft, null, '第一稿')],
            expected: 409))['error'],
        'web_state_changed');
    final stale = await save([edit(chapter, 'old location', 'chapter one')]);
    expect(stale['entries'], {chapter: 'chapter two'});
    expect((await send())['entries'], {draft: '第二稿', chapter: 'chapter two'});
    expect(app.db.webRevision, 2);
  });

  test(
      'disjoint edits to tool defaults retain both choices including their revocation stamps',
      () async {
    const a = '{"calculator":true,"changes":{"calculator":"on"}}';
    const b = '{"search_notes":false,"changes":{"search_notes":"off"}}';
    await save([edit(tools, a)]);
    final combined =
        (await save([edit(tools, b)], peer: true))['entries'][tools];
    expect(jsonDecode(combined), {
      'calculator': true,
      'search_notes': false,
      'changes': {'calculator': 'on', 'search_notes': 'off'}
    });
    final unselected = jsonEncode({
      'search_notes': false,
      'changes': {'calculator': 'unset', 'search_notes': 'off'}
    });
    await save([edit(tools, unselected, combined)]);
    await save([
      edit(tools, '{"calculator":false,"changes":{"calculator":"off"}}',
          combined)
    ], peer: true, expected: 409);
    expect((await send())['entries'][tools], unselected);
  });

  test('counter receipts merge independent calls without resetting totals',
      () async {
    const key = 'personal-memory-report-v1';
    const base = '{"calls":1,"inputTokens":12,"outputTokens":6}';
    await save([edit(key, base)]);
    await save(
        [edit(key, '{"calls":2,"inputTokens":18,"outputTokens":15}', base)]);
    final next = await save(
        [edit(key, '{"calls":2,"inputTokens":27,"outputTokens":8}', base)],
        peer: true);
    expect(jsonDecode(next['entries'][key]),
        {'calls': 3, 'inputTokens': 33, 'outputTokens': 17});
  });

  test(
      'deleting a conversation removes only its private choices and drafts, a closing tab cannot restore them',
      () async {
    await app.db.writeTxn(() {
      app.db.putAiHistoryBundleInTxn(sourceDevice: 'test', bundle: {
        'baseRevision': app.db.historyRevision,
        'conversations': [
          for (final id in ['s', 'other'])
            {
              'id': id,
              'updatedAt': 100,
              'messages': [
                {
                  'type': 'human',
                  'content': {'type': 'text', 'content': 'question'}
                },
                {'type': 'ai', 'content': 'answer'}
              ],
            },
        ],
      });
    });
    const children = [
      'chat-tools-v1.s',
      'localChatPins.s',
      'autoCompact-result-v1.s',
      'chat.position.["s","m"]',
      'draft.["ai","s",""]:1-2-3-4',
      'draft.["ai-choice","s",""]',
      'draft.["edit-question","s","m"]',
      'chat-materials-v1.["s","m"]',
      'personal-memory-last.s',
      'chat-choice-v1.s',
    ];
    await save([
      for (final key in children) edit(key, 'text'),
      edit(choice, '{"id":"s","bookKey":""}'),
      edit('chat.last.""', 's'),
      edit('chat-tools-v1.other', 'other'),
      edit(draft, 'unrelated'),
    ]);
    final seq = app.db.db
        .select("SELECT server_seq FROM ai_sessions WHERE session_id='s'")
        .single['server_seq'];
    await send(
        path: 'ai/sessions/s?revision=$seq', method: 'DELETE', headers: second);
    final after = await send(path: 'web/state?since=1');
    expect(after['full'], true);
    expect(
        after['entries'], {'chat-tools-v1.other': 'other', draft: 'unrelated'});
    await save([edit('chat-tools-v1.s', 'old')], expected: 409);
    expect(
        (await save([edit(choice, '{"id":"s","bookKey":""}')]))['entries']
            [choice],
        null);
    expect((await send())['entries'], after['entries']);
  });
}
