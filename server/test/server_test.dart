import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/events/event_bus.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/search/fts_service.dart' show SearchHit;
import 'package:anx_cloud_server/services/model_transport.dart' show ReaderTool;
import 'package:anx_cloud_server/services/other_book_tools.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List _buildMinimalEpub({
  required String title,
  required String author,
  String bodyText = 'Hello from Anx Cloud EPUB.',
}) {
  final archive = Archive();
  void addStr(String name, String text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  addStr('mimetype', 'application/epub+zip');
  addStr(
    'META-INF/container.xml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''',
  );
  addStr(
    'OEBPS/content.opf',
    '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">urn:uuid:anx-test-epub</dc:identifier>
    <dc:title>$title</dc:title>
    <dc:creator>$author</dc:creator>
    <dc:language>zh</dc:language>
    <dc:description>Test EPUB description</dc:description>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''',
  );
  addStr(
    'OEBPS/nav.xhtml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>TOC</title></head>
  <body><nav epub:type="toc"><ol><li><a href="ch1.xhtml">第一章</a></li></ol></nav></body>
</html>''',
  );
  addStr(
    'OEBPS/ch1.xhtml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head><title>第一章</title></head>
  <body><h1>第一章</h1><p>$bodyText</p></body>
</html>''',
  );
  // Minimal 1x1 PNG bytes
  final png = Uint8List.fromList([
    0x89,
    0x50,
    0x4E,
    0x47,
    0x0D,
    0x0A,
    0x1A,
    0x0A,
    0x00,
    0x00,
    0x00,
    0x0D,
    0x49,
    0x48,
    0x44,
    0x52,
    0x00,
    0x00,
    0x00,
    0x01,
    0x00,
    0x00,
    0x00,
    0x01,
    0x08,
    0x02,
    0x00,
    0x00,
    0x00,
    0x90,
    0x77,
    0x53,
    0xDE,
    0x00,
    0x00,
    0x00,
    0x0C,
    0x49,
    0x44,
    0x41,
    0x54,
    0x08,
    0xD7,
    0x63,
    0xF8,
    0xCF,
    0xC0,
    0x00,
    0x00,
    0x03,
    0x01,
    0x01,
    0x00,
    0x18,
    0xDD,
    0x8D,
    0xB0,
    0x00,
    0x00,
    0x00,
    0x00,
    0x49,
    0x45,
    0x4E,
    0x44,
    0xAE,
    0x42,
    0x60,
    0x82,
  ]);
  archive.addFile(ArchiveFile('OEBPS/cover.png', png.length, png));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  late Directory tempDir;
  late AnxCloudApp app;
  late HttpServer server;
  late String baseUrl;

  Map<String, String> binding() => {
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
      };

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('anx_cloud_srv_test_');
    app = AnxCloudApp(dataDir: p.join(tempDir.path, 'data'));
    await app.auth.setMasterPassword('SuperSecretPass123!');
    server = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
  });

  tearDown(() async {
    await server.close(force: true);
    await app.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test(
      'optional semantic worker: paraphrase, exact terms, different books and second query',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-a', platform: 'web');
    final headers = {...binding(), 'authorization': 'Bearer ${device.token}'};
    Future<String> createBook(String text) async {
      final r = await http.post(Uri.parse('$baseUrl/api/books/import'),
          headers: {...headers, 'x-filename': 'same.txt'},
          body: utf8.encode(text));
      expect(r.statusCode, 201);
      return jsonDecode(r.body)['bookKey'];
    }

    final key = await createBook(
        '第一章 街上\n下雨的时候，小明出门总是带一把伞。\n第二章 球场\n蓝队赢了比赛，代号Zebra740。\n第三章 书房\n猫咪在窗前打盹。');
    final other = await createBook('第一章 月亮\n巷子尽头是一家卖雨具的小店。');
    final model = app.fts.semantics.selected!.key;
    await app.fts.reindexLibrary();
    await app.fts.semantics.change('build', model);
    await app.fts.semantics.idle;
    final word = await app.fts.searchBook(key, 'Zebra740');
    expect(word.first.snippetMatch, 'Zebra740');
    final hits = await app.fts.searchBook(key, '如何防止淋湿', model: model);
    expect(hits.length, greaterThanOrEqualTo(3));
    expect(hits.first.snippetPost, contains('一把伞'));
    expect(hits.every((h) => h.bookKey == key), true);
    expect(
        (await app.fts.searchBook(key, 'Zebra740', model: model))
            .first
            .snippetMatch,
        'Zebra740');
    expect(
        (await app.fts.searchBook(other, '如何防止淋湿', model: model))
            .every((h) => h.bookKey == other),
        true);
    final again = await app.fts.searchBook(key, '如何防止淋湿', model: model);
    expect(again.first.entityKey, hits.first.entityKey);
    // Keep relevant sections far apart. The route imports TXT as EPUB.
    final chapters = [
      for (var i = 1; i <= 120; i++)
        '第$i章 观察日志\n' +
            switch (i) {
              5 => '人在野外怎样确定方向？这本书的标题抄在目录里，正文已被撕去。',
              14 => '夜里寒风入窗，船员烧炭取暖，把羊毛毯裹在身上。',
              42 => '讨论会留下了怎样抵御严寒这个问题，尚未有人回答。',
              78 => '船工在码头找到了多年失踪的信，密封的信封印有QXZ992。',
              118 => '老张在荒原迷路，靠指南针辨别东南西北，最终回到了营地。',
              _ => '清晨编号$i的画家在院子里调色。他把颜料放在桌边，用画笔记录眼前的景象。' * 5,
            },
    ];
    final journal = await createBook(chapters.join('\n'));
    await app.fts.semantics.change('build', model, book: journal);
    await app.fts.semantics.idle;
    final count = await app.fts.indexBookIfNeeded(journal);
    expect(count, greaterThanOrEqualTo(120));
    final timer = Stopwatch()..start();
    for (final (question, target) in [
      ('人在野外怎样确定方向', '指南针'),
      ('怎样抵御严寒', '羊毛毯'),
      ('QXZ992', 'QXZ992'),
    ]) {
      int rank(List<SearchHit> rows) => rows.indexWhere((h) =>
          ('${h.snippetPre}${h.snippetMatch}${h.snippetPost}')
              .contains(target));
      final keyword = rank(await app.fts.searchBook(journal, question));
      final semantic = rank(
          await app.fts.searchSemantic(question, model, book: journal));
      expect(semantic, inInclusiveRange(0, 2), reason: question);
      timer.reset();
      final found = await app.fts.searchBook(journal, question, model: model);
      final pos = rank(found);
      print(
          '$model $count passages, $question: keyword=${keyword + 1}, semantic=${semantic + 1}, hybrid=${pos + 1}, ${timer.elapsedMilliseconds} ms');
      expect(found.every((h) => h.bookKey == journal), isTrue);
      expect(pos, greaterThanOrEqualTo(0), reason: question);
      if (question == 'QXZ992') expect(pos, 0);
      // Exercise the same selected-book tool that receives the model's call.
      final tools = <String, ReaderTool>{};
      final citations = <Map<String, dynamic>>[];
      addOtherBookTools(tools,
          fts: app.fts,
          selected: [
            {
              'bookKey': journal,
              'fileSha256': app.db.getBook(journal)!.fileSha256,
              'passages': true,
              'annotations': false,
              'semanticModel': model,
            }
          ],
          attached: key, citations: citations, check: () {},
          abort: Completer<void>().future, offset: 0);
      await tools['search_book']!.invoke({'query': question, 'bookKey': journal});
      expect(citations[pos]['excerpt'], contains(target));
      expect(citations[pos]['index'], pos + 1);
      expect(citations.every((r) => r['bookKey'] == journal), isTrue);
    }
    await expectLater(
        app.fts.searchBook(key, 'topic', model: 'other'), throwsStateError);
  },
      skip: Platform.environment['ANX_LOCAL_ENCODER'] == null
          ? 'Optional local ONNX model not configured'
          : false);
  test(
      'trash has one 30-day clock, stale actions fail and a reimport needs the original',
      () async {
    final dev =
        await app.auth.issueDeviceToken(deviceName: 'browser', platform: 'web');
    final h = {...binding(), 'authorization': 'Bearer ${dev.token}'};
    final raw = _buildMinimalEpub(title: 'Same', author: 'A');
    Future<http.Response> send() =>
        http.post(Uri.parse('$baseUrl/api/books/import'),
            headers: {...h, 'x-filename': 'test.epub'}, body: raw);
    final first = jsonDecode((await send()).body);
    final key = first['bookKey'];
    final url = Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(key)}');
    Future<http.Response> change(bool restore, [String? version]) {
      final headers = {
        ...h,
        if (version != null)
          'x-anx-delete-version': Uri.encodeComponent(version)
      };
      return restore
          ? http.post(Uri.parse('$url/restore'), headers: headers)
          : http.delete(url, headers: headers);
    }

    Future<List> trash() async => jsonDecode(
        (await http.get(Uri.parse('$baseUrl/api/books?deleted=1'), headers: h))
            .body)['books'];
    final removed = jsonDecode((await change(false, first['deleteHlc'])).body);
    expect((await trash()).single['deletedAtMs'], removed['deletedAtMs']);
    final seq = app.db.latestSeq;
    expect((await change(false)).statusCode, 200);
    expect(app.db.latestSeq, seq);
    expect((await change(true, removed['deleteHlc'])).statusCode, 200);
    expect((await change(false, first['deleteHlc'])).statusCode, 409);
    expect((await change(false)).statusCode, 200);
    expect((await change(true, removed['deleteHlc'])).statusCode, 409);
    expect((await trash()).single['daysLeft'], 30);
    final now = DateTime.now().millisecondsSinceEpoch;
    void age(int ms) => app.db.db.execute(
        'UPDATE books SET deleted_at_ms=? WHERE book_key=?', [now - ms, key]);
    age(const Duration(days: 29, hours: 23).inMilliseconds);
    expect((await trash()).single['daysLeft'], 1);
    age(const Duration(days: 30).inMilliseconds);
    expect(await trash(), isEmpty);
    expect((await change(true)).statusCode, 410);
    expect(app.db.getBook(key)!.record.isDeleted, true);
    final imported = await send();
    expect(imported.statusCode, 201);
    expect(jsonDecode(imported.body)['isDeleted'], false);
    expect(app.db.listBooks(), hasLength(1));
  });

  test(
      'a wrong edition cannot replace the bound original or deduplicate into another book',
      () async {
    final dev = await app.auth
        .issueDeviceToken(deviceName: 'test', platform: 'android');
    final h = {...binding(), 'authorization': 'Bearer ${dev.token}'};
    final first = jsonDecode((await http.post(
            Uri.parse('$baseUrl/api/books/import'),
            headers: {...h, 'x-filename': 'first.epub'},
            body: _buildMinimalEpub(title: 'one', author: 'A')))
        .body);
    final key = first['bookKey'];
    final wrong = _buildMinimalEpub(title: 'two', author: 'B');
    final sha = sha256.convert(wrong).toString();
    Future<http.Response> put(String suffix) =>
        http.put(Uri.parse('$baseUrl/api/blobs/$sha?kind=book$suffix'),
            headers: {...h, 'x-filename': 'first.epub'}, body: wrong);
    expect((await put('&bookKey=${Uri.encodeComponent(key)}')).statusCode, 409);
    expect((await put('')).statusCode, 201);
    final res = await http.post(Uri.parse('$baseUrl/api/sync/push'),
        headers: h,
        body: jsonEncode({
          'books': [
            {...first, 'fileSha256': sha}
          ]
        }));
    expect(res.statusCode, 409);
    expect(app.db.getBook(key)!.fileSha256, first['fileSha256']);
  });

  test(
      'model requests separate translation, role, selected memory, skill and scoped book lookup',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-a', platform: 'web');
    final headers = {
      ...binding(),
      'authorization': 'Bearer ${device.token}',
      'content-type': 'application/json'
    };
    Future<http.Response> post(String path, Map data) =>
        http.post(Uri.parse('$baseUrl/api/$path'),
            headers: headers, body: jsonEncode(data));
    Future<void> put(String path, Map data) async {
      final r = await http.put(Uri.parse('$baseUrl/api/$path'),
          headers: headers, body: jsonEncode(data));
      expect(r.statusCode, 200, reason: r.body);
    }

    Future<String> createBook(String text) async {
      final upload = await http.post(Uri.parse('$baseUrl/api/books/import'),
          headers: {...headers, 'x-filename': 'book.txt'},
          body: utf8.encode(text));
      expect(upload.statusCode, 201);
      return jsonDecode(upload.body)['bookKey'];
    }

    final key = await createBook('Chapter 1\nRemarkable quay in the old city.');
    final otherKey =
        await createBook('Chapter 1\nRemarkable secret in the wrong volume.');
    await app.fts.reindexLibrary();
    await put('reading-data/roles/role1', {
      'data': {'name': '口吻', 'body': 'ROLE_TEXT'}
    });
    await put('reading-data/skills/method1', {
      'data': {'name': '辨析', 'body': 'SKILL_TEXT'}
    });
    final skillRevision = jsonDecode((await http.get(
                Uri.parse('$baseUrl/api/reading-data/skills'),
                headers: headers))
            .body)['items']
        .single['revision'];
    await put('reading-data/skills/not-enabled', {
      'data': {'name': 'Not allowed', 'body': 'private method'}
    });
    await put('reading-data/memories/111', {
      'data': {'text': 'MY_MEMORY', 'tags': <String>[]}
    });
    await put('reading-data/memories/112', {
      'data': {'text': 'OTHER_MEMORY', 'tags': <String>[]}
    });
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => upstream.close(force: true));
    final requests = <Map>[];
    final paths = <String>[];
    final replies = <Object>[];
    final staleStarted = Completer<void>();
    final staleRelease = Completer<void>();
    final webStarted = Completer<void>();
    final webRelease = Completer<void>();
    final delayed = Completer<void>();
    final resume = Completer<void>();
    addTearDown(() {
      if (!staleRelease.isCompleted) staleRelease.complete();
      if (!webRelease.isCompleted) webRelease.complete();
      if (!delayed.isCompleted) delayed.complete();
      if (!resume.isCompleted) resume.complete();
    });
    upstream.listen((req) async {
      if (req.uri.path == '/search') {
        expect(
            req.headers.value('authorization'), 'Bearer local-fixture-private');
      }
      final body = await utf8.decoder.bind(req).join();
      requests.add(jsonDecode(body) as Map);
      paths.add(req.uri.path);
      final reply = replies.isNotEmpty
          ? replies.removeAt(0)
          : {'error': 'unexpected call'};
      if (reply is Map && reply['id'] == 'wait-for-search-change') {
        webStarted.complete();
        await webRelease.future;
      }
      if (reply is String && reply.contains('stale-answer')) {
        staleStarted.complete();
        await staleRelease.future;
      }
      req.response.bufferOutput = false;
      req.response.headers.contentType = reply is String
          ? ContentType('text', 'event-stream', charset: 'utf-8')
          : ContentType.json;
      req.response.write(reply is String ? reply : jsonEncode(reply));
      if (reply is String && reply.contains('hold-this-reply')) {
        await req.response.flush();
        await delayed.future;
      }
      if (reply is String && reply.contains('background-reply')) {
        await req.response.flush();
        await resume.future;
        req.response.write(
            'data: {"choices":[{"delta":{"content":" complete"}}]}\n\ndata: [DONE]\n\n');
      }
      await req.response.close();
    });
    Future<void> configure(String protocol, {String model = 'fixture'}) =>
        put('services/config', {
          'ai': {
            'activeProviderId': 'test',
            'providers': [
              {
                'id': 'test',
                'name': 'Local',
                'protocol': protocol,
                'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
                'model': model
              }
            ]
          },
          'translate': {'provider': 'ai'}
        });
    final h = app.db.nextServerHlc(nodeId: device.deviceId);
    await app.db.writeTxn(() => app.db.upsertPreferenceInTxn(
        prefGroup: 'group_ai',
        payload: {
          'entries': {
            'aiReadingPersona':
                ThoughtVersions.initial(h, jsonEncode('feynman')).toJson(),
            'aiRoute_inline': ThoughtVersions.initial(
                h,
                jsonEncode(jsonEncode(
                    {'providerId': 'test', 'model': 'inline-model'}))).toJson(),
            'aiCustomSystemPrompt':
                ThoughtVersions.initial(h, jsonEncode('TEST_USER_INSTRUCTION'))
                    .toJson()
          }
        },
        hlc: h,
        sourceDevice: device.deviceId));
    final messages = [
      {'role': 'user', 'content': 'Tell me about this book'}
    ];
    final tr = {
      'texts': ['a', 'b'],
      'targetLang': 'zh-CN',
      'glossary': {'a': '甲'}
    };
    const output = '["甲","乙"]';
    for (final protocol in ['openai', 'responses', 'anthropic', 'gemini']) {
      await configure(protocol);
      Object translation(String text) => switch (protocol) {
            'gemini' => {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'thought': true, 'text': 'hidden'},
                        {'text': text}
                      ]
                    }
                  }
                ]
              },
            'anthropic' => {
                'content': [
                  {'type': 'thinking', 'thinking': 'hidden'},
                  {'type': 'text', 'text': text}
                ]
              },
            'responses' => {
                'output': [
                  {
                    'type': 'message',
                    'content': [
                      {'type': 'output_text', 'text': text}
                    ]
                  }
                ]
              },
            _ => {
                'choices': [
                  {
                    'message': {'content': text}
                  }
                ]
              },
          };
      replies.add(translation(output));
      final before = requests.length;
      final r = await post('translate', tr);
      expect(r.statusCode, 200, reason: r.body);
      expect(jsonDecode(r.body)['translations'], ['甲', '乙']);
      expect(requests, hasLength(before + 1));
      expect(
          paths.last,
          switch (protocol) {
            'gemini' => '/v1/models/fixture:generateContent',
            'anthropic' => '/v1/messages',
            'responses' => '/v1/responses',
            _ => '/v1/chat/completions'
          });
      final input = jsonEncode(requests.last);
      expect(input, contains('甲'));
      expect(input, isNot(contains('ROLE_TEXT')));
      expect(input, isNot(contains('MEMORY')));
      expect(
          jsonEncode(requests.last), isNot(contains('TEST_USER_INSTRUCTION')));
      expect(requests.last.containsKey('tools'), false);
      expect(jsonDecode((await post('translate', tr)).body)['cachedCount'], 2);
      expect(requests, hasLength(before + 1));
      final one = {'text': 'single', 'targetLang': 'zh-CN'};
      replies.add(translation('["中断'));
      expect((await post('translate', one)).statusCode, 502);
      replies.add(translation('["完整"]'));
      final retry = jsonDecode((await post('translate', one)).body);
      expect(retry['translation'], '完整');
      expect(retry['cachedCount'], 0);
      expect(jsonDecode((await post('translate', one)).body)['cachedCount'], 1);
      expect(requests, hasLength(before + 3));
    }
    await configure('responses', model: 'changed');
    replies.add({
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': '["甲"]'}
          ]
        }
      ]
    });
    expect((await post('translate', tr)).statusCode, 502);
    replies.add({
      'output': [
        {
          'type': 'message',
          'content': [
            {'type': 'output_text', 'text': output}
          ]
        }
      ]
    });
    expect(jsonDecode((await post('translate', tr)).body)['cachedCount'], 0);
    replies.add(
        'data: {"type":"response.output_text.delta","delta":"公开回答"}\n\ndata: {"type":"response.completed"}\n\n');
    final basic = await post('ai/chat/stream', {'messages': messages});
    expect(basic.body, contains('公开回答'));
    expect(basic.body, contains('event: done'));
    expect(requests.last.containsKey('tools'), false);
    expect(jsonEncode(requests.last), contains('Feynman Technique'));
    expect(jsonEncode(requests.last), contains('TEST_USER_INSTRUCTION'));
    expect(jsonEncode(requests.last), isNot(contains('MEMORY')));
    final prev = requests.length;
    expect(
        (await post('ai/chat/stream', {
          'messages': messages,
          'memory': {'id': '111', 'text': 'obsolete'}
        }))
            .statusCode,
        409);
    expect(requests.length, prev);
    await configure('openai');
    replies.add({
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 'a',
                'type': 'function',
                'function': {
                  'name': 'load_reading_skill',
                  'arguments': '{"skill":"method1"}'
                }
              },
              {
                'id': 'b',
                'type': 'function',
                'function': {
                  'name': 'search_book',
                  'arguments': '{"query":"Remarkable"}'
                }
              }
            ]
          }
        }
      ]
    });
    replies.add(
        'data: {"choices":[{"delta":{"content":"quay [1]"}}]}\n\ndata: [DONE]\n\n');
    final answer = await post('ai/chat/stream', {
      'messages': messages,
      'roleId': 'role1',
      'useSkills': true,
      'customSkills': {'method1': skillRevision, 'not-enabled': 'old-revision'},
      'bookKey': key,
      'memory': {'id': '111', 'text': 'MY_MEMORY'},
      'searchBook': true,
    });
    expect(answer.body, contains('event: done'), reason: answer.body);
    expect(answer.body, contains('quay'));
    expect(answer.body, isNot(contains('SKILL_TEXT')));
    expect(requests.length, prev + 2);
    final first = jsonEncode(requests[prev]);
    expect(first, contains('ROLE_TEXT'));
    expect(first, isNot(contains('Feynman Technique')));
    expect(first, contains('MY_MEMORY'));
    expect(first, isNot(contains('OTHER_MEMORY')));
    expect(first, contains('inspection'));
    expect(first, isNot(contains('Not allowed')));
    expect(first, isNot(contains('SKILL_TEXT')));
    final second = jsonEncode(requests.last);
    expect(second, contains('SKILL_TEXT'));
    expect(second, contains('old city'));
    expect(second, isNot(contains('wrong volume')));
    expect(requests.last['tools'], requests[prev]['tools']);
    replies.add('data: {"choices":[{"delta":{"content":"unfinished"}}]}\n\n');
    final partial = await post(
        'ai/chat/stream', {'messages': messages, 'sessionId': 'partial-web'});
    expect(partial.body, contains('event: error'));
    expect(partial.body, isNot(contains('event: done')));
    expect(
        app.db.db
            .select("SELECT * FROM ai_sessions WHERE session_id='partial-web'"),
        isEmpty);
    // Opening another page should allow generation to finish. Explicit stop
    // is scoped to the requesting device and preserves text already sent.
    Future<Map> seed(String id) async {
      final r = await http.put(Uri.parse('$baseUrl/api/ai/sessions/$id'),
          headers: headers,
          body: jsonEncode({
            'messages': [
              {'role': 'user', 'id': 'q', 'content': 'question'}
            ]
          }));
      expect(r.statusCode, 200);
      final saved = jsonDecode(r.body);
      return {
        'sessionId': id,
        'messages': messages,
        'persistMessages': saved['session']['messages'],
        'revision': saved['seq']
      };
    }

    replies
        .add('data: {"choices":[{"delta":{"content":"first fragment"}}]}\n\n');
    final lost = await post('ai/chat/stream', await seed('interrupted'));
    expect(lost.body, contains('event: stopped'));
    expect(lost.body, contains('"interruption":"interrupted"'));
    final held = await seed('held');
    replies
        .add('data: {"choices":[{"delta":{"content":"hold-this-reply"}}]}\n\n');
    final client = http.Client();
    addTearDown(client.close);
    final stream = await client
        .send(http.Request('POST', Uri.parse('$baseUrl/api/ai/chat/stream'))
          ..headers.addAll(headers)
          ..body = jsonEncode(held));
    String? rid;
    final lines = <String>[];
    await for (final line in stream.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .timeout(const Duration(seconds: 5))) {
      lines.add(line);
      if (!line.startsWith('data: ')) continue;
      final data = jsonDecode(line.substring(6));
      if (data['requestId'] != null) rid = data['requestId'];
      if (data['text'] == 'hold-this-reply' && data['interruption'] == null) {
        expect(rid, isNotNull);
        final second = await app.auth
            .issueDeviceToken(deviceName: 'other', platform: 'web');
        final wrong = await http.post(Uri.parse('$baseUrl/api/ai/chat/stop'),
            headers: {...headers, 'authorization': 'Bearer ${second.token}'},
            body: jsonEncode({'requestId': rid}));
        expect(wrong.statusCode, 409);
        expect(
            (await post('ai/chat/stop', {'requestId': rid})).statusCode, 200);
      }
    }
    expect(lines, contains('event: stopped'));
    delayed.complete();
    final native = app.db
        .getAiHistoryBundle()['conversations']
        .singleWhere((doc) => doc['id'] == 'held');
    expect(native['completed'], false);
    expect(native['interruption'], 'stopped');
    expect(native['messages'].last['content'], 'hold-this-reply');
    final web = app.db
        .getAiHistoryBundle(web: true)['conversations']
        .singleWhere((doc) => doc['id'] == 'held');
    expect(web['readOnly'], false);
    expect(web['messages'].last['interruption'], 'stopped');
    await put('ai/sessions/held', {
      ...web,
      'messages': [
        ...web['messages'],
        {'id': 'follow', 'role': 'user', 'content': 'continue'}
      ]
    });
    final after = app.db
        .getAiHistoryBundle()['conversations']
        .singleWhere((doc) => doc['id'] == 'held');
    expect(after['messages'].length, 3);
    expect(after.containsKey('interruption'), false);
    final bg = await seed('background');
    replies.add(
        'data: {"choices":[{"delta":{"content":"background-reply"}}]}\n\n');
    final detached = await client
        .send(http.Request('POST', Uri.parse('$baseUrl/api/ai/chat/stream'))
          ..headers.addAll(headers)
          ..body = jsonEncode(bg));
    await detached.stream
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((line) => line.contains('background-reply'))
        .timeout(const Duration(seconds: 5));
    client.close();
    resume.complete();
    bool finished() => app.db.getAiHistoryBundle()['conversations'].any((doc) =>
        doc['id'] == 'background' &&
        doc['messages'].last['content'] == 'background-reply complete');
    for (var i = 0; i < 100 && !finished(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(finished(), isTrue);
    Future<Map> addPost(String op, String text, String cfi) async {
      final result = await http.post(
          Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(key)}/notes'),
          headers: {...headers, 'x-anx-operation': op},
          body: jsonEncode({
            'type': 'thought',
            'content': 'passage',
            'readerNote': text,
            'cfi': cfi
          }));
      expect(result.statusCode, 201, reason: result.body);
      return jsonDecode(result.body);
    }

    Map prompt(String op, String text) => {
          'thought': {'operationId': op, 'cfi': 'cfi1'},
          'scope': 'thought',
          'bookKey': key,
          'messages': [
            {'role': 'user', 'content': text}
          ]
        };
    const q = '@AI why?';
    const op = 'web-operation-00001';
    const op2 = 'web-operation-00002';
    const op3 = 'web-operation-00003';
    final ordinary = await addPost(op, 'first-floor', 'cfi1');
    await addPost(op2, 'other-place', 'cfi2');
    final mine = await addPost(op3, q, 'cfi1');
    final calls = requests.length;
    expect((await post('ai/chat/stream', prompt(op, 'first-floor'))).statusCode,
        409);
    expect(
        (await post('ai/chat/stream', prompt(op2, 'other-place'))).statusCode,
        409);
    expect(requests, hasLength(calls));
    replies.add(
        'data: {"choices":[{"delta":{"content":"stale-answer"}}]}\n\ndata: [DONE]\n\n');
    final response = post('ai/chat/stream', prompt(op3, q));
    await staleStarted.future.timeout(const Duration(seconds: 5));
    final peer = await app.auth
        .issueDeviceToken(deviceName: 'other-reader', platform: 'android');
    // The first upstream request is still open. Neither a double submit nor
    // another device may start a second model call for this same floor.
    expect((await post('ai/chat/stream', prompt(op3, q))).statusCode, 409);
    final concurrent = await http.post(Uri.parse('$baseUrl/api/ai/chat/stream'),
        headers: {...headers, 'authorization': 'Bearer ${peer.token}'},
        body: jsonEncode(prompt(op3, q)));
    expect(concurrent.statusCode, 409);
    expect(requests, hasLength(calls + 1));
    final changed = await http.put(
        Uri.parse('$baseUrl/api/notes/${Uri.encodeComponent(mine['noteKey'])}'),
        headers: {
          ...headers,
          'authorization': 'Bearer ${peer.token}',
          'x-anx-base-seq': mine['serverSeq'].toString()
        },
        body: jsonEncode({'readerNote': 'edited', 'branch': {}}));
    expect(changed.statusCode, 200, reason: changed.body);
    staleRelease.complete();
    expect((await response).body, contains('event: error'));
    expect(
        app.db.listNotes(bookKey: key).any((n) => n.record.isAiThought), false);
    expect(requests.last['model'], 'inline-model');
    expect(jsonEncode(requests.last), contains(ordinary['readerNote']));
    expect(jsonEncode(requests.last), isNot(contains('other-place')));
    expect(jsonEncode(requests.last), isNot(contains('MY_MEMORY')));
    expect(requests.last.containsKey('tools'), false);
    expect((await post('ai/chat/stream', prompt(op3, q))).statusCode, 409);
    expect(requests, hasLength(calls + 1));
    // Two roles on one local HTTP fixture. Never contact an external service.
    await put('services/config', {
      'ai': {
        'activeProviderId': 'test',
        'taskDefaults': {
          'bookAgent': {'id': 'worker', 'model': 'worker', 'effort': 'low'},
          'webAgent': {'id': 'worker', 'model': 'review', 'effort': 'high'},
          'memory': {'id': 'worker', 'model': 'worker', 'effort': 'medium'},
          'followUp': {'id': 'worker', 'model': 'review', 'effort': 'medium'},
          'compression': {'id': 'worker', 'model': 'review', 'effort': 'low'},
        },
        'providers': [
          for (final name in ['test', 'worker', 'disabled'])
            {
              'id': name,
              if (name == 'worker') 'models': ['review'],
              if (name == 'disabled') 'enabled': false,
              'name': name,
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
              'model': name,
              'contextLimit': 64000
            }
        ]
      }
    });
    Future<Map> saveTurn(String id, String question) async {
      final r = await http.put(Uri.parse('$baseUrl/api/ai/sessions/$id'),
          headers: headers,
          body: jsonEncode({
            'bookKey': key,
            'messages': [
              {
                'role': 'user',
                'content': 'private earlier turn',
                'id': 'user1'
              },
              {
                'role': 'assistant',
                'content': 'private assistant text',
                'id': 'assistant1'
              },
              {'role': 'user', 'content': question, 'id': 'user2'}
            ]
          }));
      expect(r.statusCode, 200, reason: r.body);
      return {
        'sessionId': id,
        'revision': jsonDecode(r.body)['seq'],
        'bookKey': key,
        'messages': [
          {'role': 'user', 'content': 'stale forged context'}
        ]
      };
    }

    String sse(String s, {bool measured = false}) => 'data: ${jsonEncode({
              if (measured)
                'usage': {
                  'prompt_tokens': 456,
                  'completion_tokens': 12,
                  'prompt_tokens_details': {'cached_tokens': 32},
                },
              'choices': [
                {
                  'delta': {'content': s}
                }
              ]
            })}\n\ndata: [DONE]\n\n';
    final turn =
        await saveTurn('book-worker', 'I prefer concise explanations.');
    var n = requests.length;
    final staleDefault = await post('ai/chat/stream', {
      ...turn,
      'searchBook': true,
      'bookAgent': '["worker","review"]',
      'bookDefault': true,
    });
    expect(staleDefault.statusCode, 409);
    expect(requests, hasLength(n));
    expect(
        (await post('ai/chat/stream', {...turn, 'bookAgent': 'worker'}))
            .statusCode,
        400);
    // A withdrawn optional extraction route must neither block a normal
    // reply nor silently send the question to a different memory model.
    final staleMemory = await saveTurn('disabled-extraction', 'A new question.');
    replies.add(sse('respond without extracting'));
    final mainOnly = await post('ai/chat/stream', {...staleMemory, 'memoryAgent': 'removed'});
    expect(mainOnly.body, contains('event: done'));
    expect(requests, hasLength(n + 1));
    expect(requests.last['model'], isNot('worker'));
    n = requests.length;
    replies.addAll([
      {
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'b',
                  'type': 'function',
                  'function': {
                    'name': 'search_book',
                    'arguments': '{"query":"Remarkable"}'
                  }
                }
              ]
            }
          }
        ]
      },
      sse('{"select":[1]}', measured: true),
      sse('Answer [1]'),
      sse('{"selected":[0]}')
    ]);
    final savedTurn = await post('ai/chat/stream', {
      ...turn,
      'searchBook': true,
      'bookAgent': '["worker","worker"]',
      'bookDefault': true,
      'memoryAgent': '["worker","worker"]',
      'memoryDefault': true,
      'memoryEffort': 'high',
      'roleId': 'role1'
    });
    expect(savedTurn.body, contains('event: memory'), reason: savedTurn.body);
    expect(savedTurn.body, contains('event: done'));
    final upstreamCalls = requests.skip(n).toList();
    expect(upstreamCalls, hasLength(4));
    expect(upstreamCalls[1]['reasoning_effort'], 'low');
    expect(upstreamCalls[3]['reasoning_effort'], 'medium');
    expect(jsonEncode(upstreamCalls.first), contains('private earlier turn'));
    expect(jsonEncode(upstreamCalls), isNot(contains('stale forged context')));
    expect(jsonEncode(upstreamCalls[1]), contains('quay'));
    expect(jsonEncode(upstreamCalls[2]), contains('quay'));
    expect(jsonEncode(upstreamCalls), isNot(contains('wrong volume')));
    for (final req in [upstreamCalls[1], upstreamCalls[3]]) {
      expect(req['model'], 'worker');
      expect(req.containsKey('tools'), false);
      for (final excluded in [
        'private earlier turn',
        'private assistant text',
        'ROLE_TEXT',
        'TEST_USER_INSTRUCTION',
        'MY_MEMORY',
        'Answer [1]'
      ]) {
        expect(jsonEncode(req), isNot(contains(excluded)));
      }
    }
    expect(jsonEncode(upstreamCalls[3]), isNot(contains('quay')));
    expect(jsonEncode(app.db.getReadingDataRecords('memories')),
        contains('I prefer concise explanations.'));
    final stored = jsonDecode((await http
                .get(Uri.parse('$baseUrl/api/ai/sessions'), headers: headers))
            .body)['sessions']
        .singleWhere((s) => s['id'] == 'book-worker');
    final mainUsage = stored['messages'].last['usage'] as Map;
    expect(mainUsage['requestCount'], 2);
    expect(mainUsage.containsKey('inputTokens'), isFalse);
    expect(mainUsage['searchRequests'], [
      {
        'request': 1,
        'task': 'book',
        'model': 'worker',
        'inputTokens': 456,
        'outputTokens': 12,
        'totalTokens': 468,
        'cacheReadTokens': 32
      }
    ]);
    final follow = {
      'sessionId': stored['id'],
      'messageId': stored['messages'].last['id'],
      'revision': stored['revision'],
      'followUpDefault': true,
      'followUpEffort': 'high',
      'followUpTarget': jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'openai']),
    };
    final unavailable = await post('ai/turn-assistance',
        {...follow, 'followUp': '["worker","worker"]'});
    expect(jsonDecode(unavailable.body)['unavailable'], ['followUp'],
        reason: unavailable.body);
    expect(requests, hasLength(n + 4));
    replies.add(sse('["What next?"]'));
    final suggested = await post('ai/turn-assistance',
        {...follow, 'followUp': '["worker","review"]'});
    expect(jsonDecode(suggested.body)['suggestions'], ['What next?'],
        reason: suggested.body);
    expect(requests.last['model'], 'review');
    expect(requests.last['reasoning_effort'], 'medium');
    final extra = await saveTurn('book-additional', 'What is in another book?');
    final edition = {
      'bookKey': otherKey,
      'fileSha256': app.db.getBook(otherKey)!.fileSha256,
    };
    final extraTurn = {
      ...extra,
      'searchBook': true,
      'otherBooks': [edition],
      'bookAgent': jsonEncode(['worker', 'worker']),
      'bookTarget': jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'openai']),
      'bookDefault': true,
    };
    final prior = requests.length;
    for (final (override, code) in <(Map, int)>[
      ({'scope': 'library'}, 400),
      ({'searchBook': false}, 400),
      ({'otherBooks': [{...edition, 'annotations': true, 'passages': false}]}, 400),
      ({'otherBookTarget': 'removed'}, 409),
      ({'bookTarget': 'changed'}, 409),
      ({'bookAgent': 'disabled'}, 409),
      ({'bookAgent': jsonEncode(['worker', 'review'])}, 409),
      ({'otherBooks': [{...edition, 'semanticModel': 'unavailable'}]}, 400),
      ({'otherBooks': [{...edition, 'fileSha256': 'another'}]}, 409),
    ]) {
      final response = await post('ai/chat/stream', {...extraTurn, ...override});
      expect(response.statusCode, code, reason: response.body);
    }
    expect(requests, hasLength(prior));
    replies.addAll([
      {
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'lookup-other',
                  'type': 'function',
                  'function': {
                    'name': 'search_book',
                    'arguments': jsonEncode({'query': 'Remarkable', 'bookKey': otherKey}),
                  }
                }
              ]
            }
          }
        ]
      },
      sse('{"select":[1]}'),
      sse('From this edition [1]'),
    ]);
    final extraReply = await post('ai/chat/stream', extraTurn);
    expect(extraReply.body, contains('event: done'), reason: extraReply.body);
    final callsForExtra = requests.skip(prior).toList();
    expect(callsForExtra.map((r) => r['model']), ['test', 'worker', 'test']);
    final workerRequest = callsForExtra[1];
    expect(workerRequest.containsKey('tools'), isFalse);
    expect(jsonEncode(workerRequest), contains('wrong volume'));
    for (final secret in ['quay', 'first-floor', 'private earlier turn', 'MY_MEMORY']) {
      expect(jsonEncode(workerRequest), isNot(contains(secret)));
    }
    expect(jsonEncode(callsForExtra.last), contains('wrong volume'));
    expect(jsonEncode(callsForExtra.last), isNot(contains('quay')));
    final beforeNotes = requests.length;
    final plainTurn = await saveTurn('private-discussion', 'first-floor');
    replies.add(sse('no access'));
    final plainReply =
        await post('ai/chat/stream', {...plainTurn, 'scope': 'notes'});
    expect(plainReply.body, contains('event: done'));
    expect(jsonEncode(requests.last), isNot(contains('读者想法：first-floor')));
    expect(
        (await post('ai/chat/stream',
                {...plainTurn, 'scope': 'notes', 'discussionGrant': 'other'}))
            .statusCode,
        isNot(200));
    final notesTurn = await saveTurn('notes-worker', 'first-floor');
    replies.addAll([
      {
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'note-search', 'type': 'function',
                  'function': {'name':'search_notes', 'arguments': jsonEncode({'query':'first-floor'})}
                },
              ]
            }
          }
        ]
      },
      sse('note reply')
    ]);
    final notesReply = await post('ai/chat/stream',
        {...notesTurn, 'scope': 'notes', 'searchNotes': true});
    expect(notesReply.body, contains('event: done'), reason: notesReply.body);
    expect(jsonEncode(requests[beforeNotes + 1]), isNot(contains('读者想法：first-floor')));
    expect(jsonEncode(requests.last), contains('读者想法：first-floor'));
    expect(jsonEncode(requests.last), isNot(contains('other-place')));
    expect((await post('ai/compress', {...turn, 'tip': 2})).statusCode, 409);
    expect(requests, hasLength(beforeNotes + 3));
    final compact = await saveTurn('to-compact', 'protected new question');
    replies.add(sse('earlier conversation'));
    final summary = await post('ai/compress', {
      ...compact,
      'tip': 2,
      'settings': {'route': 'default', 'effort': 'high'},
    });
    expect(requests.last['model'], 'review', reason: summary.body);
    expect(requests.last['reasoning_effort'], 'low');
    expect(jsonDecode(summary.body)['throughId'], 'assistant1',
        reason: summary.body);
    expect(
        jsonEncode(requests.last), isNot(contains('protected new question')));
    expect(jsonEncode(requests.last), contains('private earlier turn'));
    expect(jsonEncode(requests.last), isNot(contains('stale forged context')));
    final endpoint = 'http://127.0.0.1:${upstream.port}/search';
    final searchConfig =
        await http.put(Uri.parse('$baseUrl/api/services/config'),
            headers: headers,
            body: jsonEncode({
              'search': {'baseUrl': endpoint, 'apiKey': 'local-fixture-private'}
            }));
    expect(searchConfig.statusCode, 200);
    expect(searchConfig.body, isNot(contains('local-fixture-private')));
    expect(
        jsonDecode(searchConfig.body)['config']['search']['hasApiKey'], true);
    final webTurn = await saveTurn('internet', 'how was it published?');
    final worker = jsonEncode(['worker', 'review']);
    final webGrant = {
      'webSearch': endpoint,
      'webAgent': worker,
      'webDefault': true,
      'webTarget':
          jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'openai'])
    };
    final beforeWeb = requests.length;
    // A worker is assigned here. A stale page cannot turn this into direct
    // lookup or name another provider. Neither model may be called.
    for (final invalid in [
      {'webSearch': endpoint},
      {'webSearch': endpoint, 'webAgent': 'worker'},
      {'webSearch': endpoint, 'webAgent': '['},
      {
        'webSearch': endpoint,
        'webAgent': jsonEncode(['worker', 'removed'])
      },
      {
        'webSearch': endpoint,
        'webAgent': jsonEncode(['missing', 'worker'])
      },
      {
        'webSearch': endpoint,
        'webAgent': jsonEncode(['disabled', 'disabled'])
      },
      {'webAgent': worker},
      {'webTarget': webGrant['webTarget']},
    ]) {
      final result = await post('ai/chat/stream', {...webTurn, ...invalid});
      expect(result.statusCode, 400,
          reason: 'Rejected $invalid: ${result.body}');
      expect(jsonDecode(result.body)['message'], contains('联网'));
      expect(requests, hasLength(beforeWeb));
    }
    for (final stale in [
      {'webSearch': 'https://different.invalid/search'},
      {
        'webTarget': jsonEncode(['https://different.invalid/v1', 'openai'])
      },
      {
        'webTarget':
            jsonEncode(['http://127.0.0.1:${upstream.port}/v1', 'gemini'])
      },
      {'revision': 0},
    ]) {
      final result =
          await post('ai/chat/stream', {...webTurn, ...webGrant, ...stale});
      expect(result.statusCode, 409, reason: 'Stale $stale: ${result.body}');
      expect(requests, hasLength(beforeWeb));
    }
    expect(
        (await post('ai/chat/stream', {...webTurn, 'webAgent': 'worker'}))
            .statusCode,
        400);
    expect(
        (await post('ai/chat/stream',
                {...webTurn, 'webSearch': 'https://different.invalid/search'}))
            .statusCode,
        409);
    expect(requests, hasLength(beforeWeb));
    final webCall = {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'tool_calls': [
              {
                'id': 'web-1',
                'type': 'function',
                'function': {
                  'name': 'search_web',
                  'arguments': '{"query":"public bibliography"}'
                }
              }
            ]
          }
        }
      ]
    };
    replies.addAll([
      webCall,
      {
        'results': [
          {
            'url': 'https://source.example/book',
            'title': 'Catalogue',
            'content': 'book date'
          },
          {
            'url': 'https://ignore.example',
            'title': 'Other',
            'content': 'discarded-result'
          },
          {'url': 'file:///hidden', 'content': 'private-data'}
        ]
      },
      sse('{"select":[1]}'),
      sse('public result')
    ]);
    final webReply = await post('ai/chat/stream', {...webTurn, ...webGrant});
    expect(webReply.body, contains('event: done'), reason: webReply.body);
    expect(requests[beforeWeb]['model'], 'test');
    expect(jsonEncode(requests[beforeWeb]['tools']), contains('search_web'));
    expect(paths[beforeWeb + 1], '/search');
    expect(requests[beforeWeb + 1],
        {'query': 'public bibliography', 'max_results': 5});
    expect(requests[beforeWeb + 2]['model'], 'review');
    expect(requests[beforeWeb + 2]['reasoning_effort'], 'high');
    expect(requests[beforeWeb + 2].containsKey('tools'), false);
    expect(jsonEncode(requests[beforeWeb + 2]),
        isNot(contains('private earlier turn')));
    expect(
        jsonEncode(requests[beforeWeb + 2]), isNot(contains('private-data')));
    expect(jsonEncode(requests.last), isNot(contains('discarded-result')));
    expect(jsonEncode(requests.last), contains('https://source.example/book'));
    expect(jsonEncode(requests.last), isNot(contains('local-fixture-private')));
    // Grants live in the library settings and are rechecked every turn.
    // Message history by itself must never grant any access.
    final otherDevice =
        await app.auth.issueDeviceToken(deviceName: 'web-b', platform: 'web');
    final savedWeb = jsonDecode((await http
                .get(Uri.parse('$baseUrl/api/ai/sessions'), headers: headers))
            .body)['sessions']
        .singleWhere((s) => s['id'] == 'internet');
    expect(savedWeb.containsKey('webSearch'), isFalse);
    expect(savedWeb.containsKey('webAgent'), isFalse);
    expect(savedWeb['messages'].last['usage']['searchRequests'], [
      {'request': 1, 'task': 'web', 'model': 'review'}
    ]);
    expect(savedWeb.containsKey('webTarget'), isFalse);
    final switchedHeaders = {
      ...headers,
      'authorization': 'Bearer ${otherDevice.token}'
    };
    final otherTurn =
        await http.put(Uri.parse('$baseUrl/api/ai/sessions/internet'),
            headers: switchedHeaders,
            body: jsonEncode({
              ...savedWeb,
              'messages': [
                ...savedWeb['messages'],
                {'role': 'user', 'content': 'Continue offline', 'id': 'user3'}
              ],
            }));
    expect(otherTurn.statusCode, 200, reason: otherTurn.body);
    replies.add(sse('no web tool'));
    final countBeforeSwitch = requests.length;
    final answerWithoutWeb = await http.post(
        Uri.parse('$baseUrl/api/ai/chat/stream'),
        headers: switchedHeaders,
        body: jsonEncode(
            {...webTurn, 'revision': jsonDecode(otherTurn.body)['seq']}));
    expect(answerWithoutWeb.body, contains('event: done'),
        reason: answerWithoutWeb.body);
    expect(requests, hasLength(countBeforeSwitch + 1));
    expect(jsonEncode(requests.last['tools']), isNot(contains('search_web')));
    expect(requests.last['model'], 'test');
    // Previous web versions pinned a provider/model pair but no URL for
    // the agent. Keep that explicit selection and never infer it from a grant.
    final legacy = await saveTurn('legacy-web', 'old page with a chosen model');
    replies.add(sse('no need to search'));
    final oldClient = await post('ai/chat/stream',
        {...legacy, 'webAgent': worker, 'webSearch': endpoint});
    expect(oldClient.body, contains('event: done'), reason: oldClient.body);
    expect(jsonEncode(requests.last['tools']), contains('search_web'));
    expect(paths.where((path) => path == '/search'), hasLength(1));
    // The main model can take a while to decide whether to call a tool.
    // Replacing the service in another tab must invalidate that pending call.
    final pendingWeb = await saveTurn('pending-web', 'Look this up');
    replies.add({...webCall, 'id': 'wait-for-search-change'});
    final inFlight = post('ai/chat/stream', {...pendingWeb, ...webGrant});
    await webStarted.future.timeout(const Duration(seconds: 5));
    final priorCalls = requests.length;
    final newSearch = await http.put(Uri.parse('$baseUrl/api/services/config'),
        headers: headers,
        body: jsonEncode({
          'search': {'baseUrl': 'http://127.0.0.1:${upstream.port}/replacement'}
        }));
    expect(jsonDecode(newSearch.body)['config']['search']['hasApiKey'], false);
    webRelease.complete();
    final staleWeb = await inFlight;
    expect(staleWeb.body, contains('event: error'), reason: staleWeb.body);
    expect(requests, hasLength(priorCalls));
    expect(paths.where((path) => path == '/search'), hasLength(1));
    final beforeUnavailable = requests.length;
    final next = app.db.nextServerHlc(nodeId: device.deviceId);
    await app.db.writeTxn(() => app.db.upsertPreferenceInTxn(
        prefGroup: 'group_ai',
        payload: {
          'entries': {
            for (final scene in ['translate', 'chat'])
              'aiRoute_$scene': ThoughtVersions.initial(
                  next,
                  jsonEncode(jsonEncode({
                    'providerId': scene == 'chat' ? 'unavailable' : 'test',
                    'model': 'translator'
                  }))).toJson()
          }
        },
        hlc: next,
        sourceDevice: device.deviceId));
    expect(
        (await post('ai/chat/stream', {'messages': messages})).statusCode, 400);
    expect(requests, hasLength(beforeUnavailable));
    replies.add({
      'choices': [
        {
          'message': {'content': output}
        }
      ]
    });
    expect(jsonDecode((await post('translate', tr)).body)['cachedCount'], 0);
    expect(requests.last['model'], 'translator');
    final cfg = jsonDecode((await http
            .get(Uri.parse('$baseUrl/api/services/config'), headers: headers))
        .body);
    expect(cfg['ai']['scenes']['chat'], isNull);
    expect(cfg['ai']['scenes']['translate'],
        {'id': 'test', 'model': 'translator'});
    expect(replies, isEmpty);
  });

  test(
      'editing a thought checks nested replies, other anchors and late mobile writes',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-a', platform: 'web');
    final headers = {
      ...binding(),
      'authorization': 'Bearer ${device.token}',
      'content-type': 'application/json'
    };
    final upload = await http.post(Uri.parse('$baseUrl/api/books/import'),
        headers: {...headers, 'x-filename': 'book.txt'},
        body: utf8.encode('Chapter 1\nJust a test'));
    final key = jsonDecode(upload.body)['bookKey'];
    final url =
        Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(key)}/notes');
    Future<Map> add(String body,
        {String? parent, String cfi = 'same', int status = 201}) async {
      final r = await http.post(url,
          headers: headers,
          body: jsonEncode({
            'type': 'thought',
            'content': 'quote',
            'cfi': cfi,
            'readerNote': body,
            if (parent != null) 'replyTo': parent,
            'isAi': body == 'AI'
          }));
      expect(r.statusCode, status, reason: r.body);
      return jsonDecode(r.body);
    }

    final root = await add('first'), other = await add('another');
    final reply = await add('AI', parent: root['thoughtId']);
    expect(reply['isAiThought'], true);
    await add('bad', parent: root['thoughtId'], cfi: 'different', status: 409);
    final stale = {reply['noteKey']: reply['serverSeq']};
    final nested = await add('late', parent: reply['thoughtId']);
    final path = Uri.parse('$baseUrl/api/notes/${root['noteKey']}');
    Future<http.Response> edit(Map branch) => http.put(path,
        headers: {...headers, 'x-anx-base-seq': '${root['serverSeq']}'},
        body: jsonEncode({'readerNote': 'edited', 'branch': branch}));
    // Even an older client sending a branch cannot cascade an edit/delete.
    expect((await edit(stale)).statusCode, 200);
    expect((await edit(stale)).statusCode, 409);
    expect(app.db.listNotes().map((n) => n.record.readerNote),
        unorderedEquals(['edited', 'another', 'AI', 'late']));
    final current = app.db.getNote(root['noteKey'])!;
    expect(current.record.createTimeIso, root['createTimeIso']);
    final again = await add('again', parent: root['thoughtId']);
    expect(
        (await http.delete(path,
                headers: {...headers, 'x-anx-base-seq': '${current.serverSeq}'},
                body: jsonEncode({
                  'branch': {again['noteKey']: again['serverSeq']}
                })))
            .statusCode,
        200);
    await add('orphan', parent: root['thoughtId'], status: 409);
    for (final n in [other, reply, nested, again]) {
      expect(app.db.getNote(n['noteKey'])!.toApiJson(), n);
    }
    expect(app.db.listNotes(), hasLength(4));
  });

  test('lost acknowledgements, stale edits, and delayed progress replay',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'web-a', platform: 'web');
    final headers = {
      ...binding(),
      'authorization': 'Bearer ${device.token}',
      'content-type': 'application/json'
    };
    final upload = await http.post(Uri.parse('$baseUrl/api/books/import'),
        headers: {...headers, 'x-filename': 'book.txt'},
        body: utf8.encode('Chapter 1\nJust a test'));
    expect(upload.statusCode, 201);
    final key = jsonDecode(upload.body)['bookKey'];
    final url = '$baseUrl/api/books/${Uri.encodeComponent(key)}';
    final op = {...headers, 'x-anx-operation': 'test-web-00000001'};
    Future<http.Response> send(String body) =>
        http.post(Uri.parse('$url/notes'),
            headers: op,
            body: jsonEncode({
              'type': 'thought',
              'content': 'source',
              'readerNote': body,
              'cfi': 'cfi1'
            }));
    final results = await Future.wait([send('first'), send('first')]);
    expect(results.map((e) => e.statusCode), unorderedEquals([200, 201]));
    final note = app.db.listNotes().single;
    final path = Uri.parse('$baseUrl/api/notes/${note.record.noteKey}');
    expect((await send('different')).statusCode, 409);
    final update = {
      ...headers,
      'x-anx-operation': 'test-web-00000002',
      'x-anx-base-seq': '${note.serverSeq}'
    };
    Future<http.Response> edit() => http.put(path,
        headers: update,
        body: jsonEncode({'bookKey': key, 'readerNote': 'second'}));
    expect((await edit()).statusCode, 200);
    final n = app.db.latestSeq;
    expect((await edit()).statusCode, 200);
    expect((await send('first')).statusCode, 200);
    expect(
        (await http.delete(path,
                headers: {...update, 'x-anx-operation': 'test-web-00000003'}))
            .statusCode,
        409);
    expect(app.db.latestSeq, n);
    expect(app.db.listNotes().single.record.readerNote, 'second');
    final current = app.db.listNotes().single.serverSeq;
    final del = {
      ...headers,
      'x-anx-operation': 'test-web-00000004',
      'x-anx-base-seq': '$current'
    };
    expect((await http.delete(path, headers: del)).statusCode, 200);
    final after = app.db.latestSeq;
    expect((await edit()).statusCode, 200);
    expect((await http.delete(path, headers: del)).statusCode, 200);
    expect(app.db.latestSeq, after);
    expect(app.db.listNotes(), isEmpty);
    const tab = '1234567890abcdef1234567890abcdef';
    Future<Map<String, dynamic>> read(String pos, DateTime at,
        {String? resolve, String? base}) async {
      final r = await http.patch(Uri.parse('$url/progress'),
          headers: {...headers, 'x-anx-tab': tab},
          body: jsonEncode({
            'lastReadPosition': pos,
            'readingPercentage': 0.4,
            'readAt': at.toIso8601String(),
            if (resolve != null) 'resolveProgressHlc': resolve,
            if (base != null) 'baseProgressHlc': base,
          }));
      expect(r.statusCode, 200);
      return jsonDecode(r.body);
    }

    await app.fts.reindexLibrary();
    expect(app.fts.getStatus()['metadataPending'], isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    final now = DateTime.now().toUtc();
    final before = now.subtract(const Duration(minutes: 1));
    final event = app.eventBus
        .subscribe(currentSeq: app.db.latestSeq)
        .map(utf8.decode)
        .firstWhere((frame) => frame.contains('book.progress'));
    final newer = await read('newer', now);
    expect(app.fts.getStatus()['metadataPending'], isFalse);
    expect(await event.timeout(const Duration(seconds: 2)),
        contains('"sourceTab":"$tab"'));
    final seq = app.db.latestSeq;
    final stale = await read('older', before);
    expect(stale['lastReadPosition'], 'newer');
    expect(stale['progressHlc'], newer['progressHlc']);
    await read('newer', now);
    expect(app.db.latestSeq, seq);
    expect(app.db.getBook(key)!.record.lastReadPosition, 'newer');

    final choice = await read('older', before, resolve: stale['progressHlc']);
    expect(choice['lastReadPosition'], 'older');
    expect(choice['progressHlc'], isNot(stale['progressHlc']));
    final chosenSeq = app.db.latestSeq;
    final late = await read(
        'later but stale', now.add(const Duration(hours: 1)),
        base: newer['progressHlc']);
    expect(late['lastReadPosition'], 'older');
    // A lost response and another tab's obsolete choice must both be safe.
    await read('older', before, resolve: stale['progressHlc']);
    final outdated = await read('other', now, resolve: stale['progressHlc']);
    expect(outdated['lastReadPosition'], 'older');
    expect(app.db.latestSeq, chosenSeq);
    for (var i = 0; i < 2; i++) {
      final r = await http.post(Uri.parse('$url/reading-time'),
          headers: headers,
          body: jsonEncode({
            'deltaSeconds': 8,
            'date': '2026-03-01',
            'idempotencyKey': 'time-lost-response'
          }));
      expect(r.statusCode, 200);
    }
    expect(app.db.getBook(key)!.totalReadingSeconds, 8);
  });

  test(
      'web TXT keeps raw bytes and emits a portable EPUB, repeat import preserves progress and trash',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: 'browser', platform: 'web');
    final headers = {...binding(), 'authorization': 'Bearer ${device.token}'};
    Future<http.Response> send(String name, List<int> data) =>
        http.post(Uri.parse('$baseUrl/api/books/import'),
            headers: {
              ...headers,
              'x-filename': Uri.encodeComponent(name),
              'content-type': 'application/octet-stream'
            },
            body: data);
    const name = r'C:\folder\同名:旧书.txt';
    final input =
        utf8.encode('第十二章 开始\r\n他说 A < B & C。\r\nChapter 13 Next\nhello');
    final first = await send(name, input);
    expect(first.statusCode, 201, reason: first.body);
    final book = jsonDecode(first.body);
    final key = book['bookKey'];
    final url = '$baseUrl/api/books/${Uri.encodeComponent(key)}';
    final digest = md5.convert(input).toString();
    expect(key, 'md5:$digest');
    expect(book['format'], 'epub');
    expect(book['filePath'], matches(r'^file/[a-f0-9]{64}\.epub$'));
    final epub =
        await http.get(Uri.parse('$url/file/book.epub'), headers: headers);
    expect(epub.statusCode, 200);
    final archive = ZipDecoder().decodeBytes(epub.bodyBytes, verify: true);
    String content(String path) => utf8.decode(archive.findFile(path)!.content);
    expect(content('META-INF/anx-txt.md5'), digest);
    expect(content('OEBPS/xhtml/0.xhtml'), contains('A &lt; B &amp; C'));
    expect(content('OEBPS/xhtml/1.xhtml'), contains('Chapter 13 Next'));
    final original =
        await http.get(Uri.parse('$url/original'), headers: headers);
    expect(original.bodyBytes, input);
    expect(original.headers['content-disposition'], isNot(contains('folder')));
    final patch = await http.patch(Uri.parse('$url/progress'),
        headers: {...headers, 'content-type': 'application/json'},
        body: jsonEncode(
            {'readingPercentage': 0.48, 'lastReadPosition': 'pos-48'}));
    expect(patch.statusCode, 200);
    final n = app.db.latestSeq;
    final again = await send('renamed.txt', input);
    expect(again.statusCode, 200);
    expect(jsonDecode(again.body)['readingPercentage'], 0.48);
    expect(app.db.latestSeq, n);
    final other = jsonDecode((await send(name, utf8.encode('另一版本的正文'))).body);
    expect(other['filePath'], isNot(book['filePath']));
    expect(other['bookKey'], isNot(key));
    expect(
        (await http.delete(Uri.parse(url), headers: headers)).statusCode, 200);
    expect(jsonDecode((await send(name, input)).body)['isDeleted'], true);
    expect((await send('empty.txt', utf8.encode(' \n'))).statusCode, 400);
    expect((await send('fake.any', input)).statusCode, 400);
    expect(app.db.listBooks(), hasLength(1));
  });

  test(
      'preview creates no device, stale bindings cannot write, old private groups cannot leak',
      () async {
    Future<http.Response> auth(String mode, {String? generation}) =>
        http.post(Uri.parse('$baseUrl/api/auth/login'),
            headers: {'content-type': 'application/json'},
            body: jsonEncode({
              'password': 'SuperSecretPass123!',
              'mode': mode,
              if (generation != null) ...{
                'libraryId': app.db.libraryId,
                'generation': generation
              }
            }));
    final preview = await auth('preview');
    expect(preview.statusCode, 200);
    expect(jsonDecode(preview.body), isNot(contains('token')));
    expect(preview.headers['set-cookie'], isNull);
    expect((await auth('device', generation: 'stale')).statusCode, 409);
    expect(app.db.db.select('SELECT * FROM devices'), isEmpty);
    final token = jsonDecode(
        (await auth('device', generation: app.db.generation)).body)['token'];
    final headers = {
      ...binding(),
      'authorization': 'Bearer $token',
      'content-type': 'application/json'
    };
    final uri = Uri.parse('$baseUrl/api/sync/preferences/group_search');
    final before = app.db.latestSeq;
    for (final field in binding().keys) {
      final result = await http.put(uri,
          headers: {...headers, field: 'stale'}, body: '{}');
      expect(result.statusCode, 409);
    }
    expect(app.db.latestSeq, before);
    for (final kind in ['book_memories', 'book_methods', 'topics']) {
      for (final path in ['sync/reading-data/$kind', 'reading-data/$kind/id']) {
        final res = await http.put(Uri.parse('$baseUrl/api/$path'),
            headers: headers, body: '{}');
        expect(res.statusCode, 410);
      }
    }
    final archive = Uri.parse('$baseUrl/api/legacy-reading');
    expect(
        jsonDecode((await http.get(archive, headers: headers)).body)['items'],
        isEmpty);
    final original =
        jsonEncode({'bookKey': 'book-42', 'body': 'original note'});
    await app.db.writeTxn(() => app.db.putReadingDataRecordsInTxn(
        kind: 'topics',
        incomingRecords: {
          'saved': ThoughtVersions.initial(
                  app.db.nextServerHlc(nodeId: 'old'), original)
              .toJson(),
          'deleted':
              ThoughtVersions.initial(app.db.nextServerHlc(nodeId: 'old'), null)
                  .toJson(),
        },
        sourceDevice: 'old'));
    final items =
        jsonDecode((await http.get(archive, headers: headers)).body)['items']
            as List;
    expect(items.single['id'], 'saved');
    expect(items.single['versions'], [original]);
    expect(jsonDecode(items.single['source'])['heads'].values.single, original);
    expect(
        (await http.delete(Uri.parse('$baseUrl/api/reading-data/topics/saved'),
                headers: headers))
            .statusCode,
        410);
    for (final name in [
      'group_search',
      'group_credentials',
      'legacy_settings'
    ]) {
      await app.db.writeTxn(() => app.db.upsertPreferenceInTxn(
          prefGroup: name,
          payload: {
            'entries': {
              'httpProxyHost': 'user:fixture-secret@proxy.test',
              'endpoint': 'https://user:fixture-secret@example.org',
              's3Info': {'secretAccessKey': 'fixture-secret'},
              for (final field in ['refreshToken', 'secretKey', 'X-API-Key'])
                field: jsonEncode({
                  'heads': {field: 'fixture-secret'}
                }),
              'ttsVolume': 0.5,
              'aiProviders': 'fixture-secret',
              'search': {
                'heads': [
                  {
                    'value': jsonEncode({'api_key': 'fixture-secret'})
                  }
                ]
              }
            }
          },
          hlc: app.db.nextServerHlc(nodeId: 'old'),
          sourceDevice: 'old'));
    }
    for (final path in [
      'preferences/all',
      'preferences',
      'sync/preferences/group_search',
      'sync/preferences/legacy_settings',
      'sync/preferences/group_credentials',
      'sync/preferences/_cloud_services'
    ]) {
      final res =
          await http.get(Uri.parse('$baseUrl/api/$path'), headers: headers);
      expect(
          res.statusCode,
          path.endsWith('credentials') || path.endsWith('_cloud_services')
              ? 400
              : 200,
          reason: path);
      expect(res.body, isNot(contains('fixture-secret')), reason: path);
    }
  });

  test(
      'auth: cookie CSRF guard, device token issuance, revocation, and rate limit',
      () async {
    // Unauthenticated API rejected
    final unauth = await http.get(Uri.parse('$baseUrl/api/books'));
    expect(unauth.statusCode, 401);

    // Web Cookie login
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'password': 'SuperSecretPass123!', 'mode': 'web'}),
    );
    expect(loginRes.statusCode, 200);
    final rawCookie = loginRes.headers['set-cookie']!;
    expect(rawCookie, contains('anx_session='));
    expect(rawCookie, contains('HttpOnly'));
    final cookiePair = rawCookie.split(';').first;

    // Cookie GET works
    final meRes = await http.get(
      Uri.parse('$baseUrl/api/auth/me'),
      headers: {'cookie': cookiePair},
    );
    expect(meRes.statusCode, 200);

    for (final path in [
      'events',
      'books',
      'books/example/cover',
      'books/example/file/test.epub',
      'comics/example/page/0'
    ]) {
      final missing = await http.get(Uri.parse('$baseUrl/api/$path'),
          headers: {'cookie': cookiePair});
      expect(missing.statusCode, 409);
      final stale = await http.get(
          Uri.parse(
              '$baseUrl/api/$path?libraryId=${app.db.libraryId}&generation=other'),
          headers: {'cookie': cookiePair});
      expect(stale.statusCode, 409);
    }
    final pinned = await http.get(
        Uri.parse(
            '$baseUrl/api/books?libraryId=${app.db.libraryId}&generation=${app.db.generation}'),
        headers: {'cookie': cookiePair});
    expect(pinned.statusCode, 200);

    // Cookie POST without X-Anx-Client rejected (CSRF defense)
    final csrfBlocked = await http.post(
      Uri.parse('$baseUrl/api/tags'),
      headers: {'cookie': cookiePair, 'content-type': 'application/json'},
      body: jsonEncode({'name': 'CSRF'}),
    );
    expect(csrfBlocked.statusCode, 403);

    // Cookie POST with X-Anx-Client: web succeeds
    final csrfAllowed = await http.post(
      Uri.parse('$baseUrl/api/tags'),
      headers: {
        'cookie': cookiePair,
        ...binding(),
        'x-anx-client': 'web',
        'content-type': 'application/json',
      },
      body: jsonEncode({'name': '科幻'}),
    );
    expect(csrfAllowed.statusCode, 201);

    // Issue device Bearer token & revoke immediately
    final devLogin = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'Pixel 9',
        'platform': 'android',
      }),
    );
    expect(devLogin.statusCode, 200);
    final devBody = jsonDecode(devLogin.body) as Map<String, dynamic>;
    final devId = devBody['deviceId'] as String;
    final token = devBody['token'] as String;
    expect(token, startsWith('anx_dev_'));

    final devOk = await http.get(
      Uri.parse('$baseUrl/api/sync/status'),
      headers: {...binding(), 'authorization': 'Bearer $token'},
    );
    expect(devOk.statusCode, 200);

    // Revoke device from Web session -> Bearer token immediately returns 401
    final revokeRes = await http.delete(
      Uri.parse('$baseUrl/api/devices/$devId'),
      headers: {...binding(), 'cookie': cookiePair, 'x-anx-client': 'web'},
    );
    expect(revokeRes.statusCode, 200);

    final devRevoked = await http.get(
      Uri.parse('$baseUrl/api/sync/status'),
      headers: {...binding(), 'authorization': 'Bearer $token'},
    );
    expect(devRevoked.statusCode, 401);

    final openClient = http.Client();
    addTearDown(openClient.close);
    final events = await openClient.send(
        http.Request('GET', Uri.parse('$baseUrl/api/events'))
          ..headers.addAll({...binding(), 'cookie': cookiePair}));
    expect(events.statusCode, 200);
    final received = events.stream.bytesToString();
    final logout = await http.post(Uri.parse('$baseUrl/api/auth/logout'),
        headers: {...binding(), 'cookie': cookiePair, 'x-anx-client': 'web'});
    expect(logout.statusCode, 200);
    expect(app.auth.listDevices().where((d) => d['revoked'] != true), isEmpty);
    app.eventBus.publish(const CloudSyncEvent(
        seq: 88,
        sourceDevice: 'other',
        sourceName: 'later',
        timestampMs: 1,
        changes: [
          {'type': 'books'}
        ]));
    final frames = await received.timeout(const Duration(seconds: 3));
    expect(frames, contains('event: ready'));
    expect(frames, isNot(contains('later')));
    // Rate limit after 5 bad passwords
    for (var i = 0; i < 5; i++) {
      final bad = await http.post(
        Uri.parse('$baseUrl/api/auth/login'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'password': 'wrong-$i'}),
      );
      expect(bad.statusCode, 401);
    }
    final limited = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {
        'content-type': 'application/json',
        'x-forwarded-for': '192.0.2.1'
      },
      body: jsonEncode({'password': 'wrong-again'}),
    );
    expect(limited.statusCode, 429);
  });

  test('lost service key leaves books available and requires explicit reset',
      () async {
    final login = await http.post(Uri.parse('$baseUrl/api/auth/login'),
        headers: {'content-type': 'application/json'},
        body:
            jsonEncode({'mode': 'device', 'password': 'SuperSecretPass123!'}));
    final headers = {
      ...binding(),
      'authorization': 'Bearer ${jsonDecode(login.body)['token']}',
      'content-type': 'application/json'
    };
    final config = Uri.parse('$baseUrl/api/services/config');
    final reset = Uri.parse('$config/reset-locked');
    expect(
        (await http.put(config, headers: headers, body: '{}')).statusCode, 200);
    final key = File(p.join(tempDir.path, 'data', 'secrets', 'services.key'));
    final original = key.readAsBytesSync();
    key.deleteSync();
    expect((await http.get(config, headers: headers)).statusCode, 503);
    expect(
        (await http.put(config, headers: headers, body: '{}')).statusCode, 503);
    expect(
        (await http.get(Uri.parse('$baseUrl/api/books'), headers: headers))
            .statusCode,
        200);
    expect(
        (await http.post(reset, headers: headers, body: '{}')).statusCode, 400);
    expect(key.existsSync(), isFalse);
    key.writeAsBytesSync(original);
    expect((await http.get(config, headers: headers)).statusCode, 200);
    key.deleteSync();
    Future<http.Response> confirm() => http.post(reset,
        headers: headers, body: jsonEncode({'confirmReset': true}));
    key.writeAsBytesSync([1, 2, 3]);
    expect((await confirm()).statusCode, 503);
    expect(key.readAsBytesSync(), [1, 2, 3]);
    key.deleteSync();
    expect((await confirm()).statusCode, 200);
    expect((await confirm()).statusCode, 409);
    expect((await http.get(config, headers: headers)).statusCode, 200);
  });

  test(
      'books, Range stream, reading time idempotency, conflict thoughts, delta sync, SSE & backup',
      () async {
    Future<Map<String, dynamic>> loginDevice(
        String name, String platform) async {
      final res = await http.post(
        Uri.parse('$baseUrl/api/auth/login'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'password': 'SuperSecretPass123!',
          'mode': 'device',
          'deviceName': name,
          'platform': platform,
        }),
      );
      return jsonDecode(res.body) as Map<String, dynamic>;
    }

    final webDev = await loginDevice('Web Chrome', 'web');
    final phoneDev = await loginDevice('Pixel Phone', 'android');
    final webHeaders = {
      ...binding(),
      'authorization': 'Bearer ${webDev['token']}',
      'content-type': 'application/json',
    };
    final phoneHeaders = {
      ...binding(),
      'authorization': 'Bearer ${phoneDev['token']}',
      'content-type': 'application/json',
    };

    // 1. Upload EPUB -> extracts title, author, cover
    final epubBytes = _buildMinimalEpub(title: '山中来信', author: '林清');
    final importRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        ...binding(),
        'authorization': 'Bearer ${webDev['token']}',
        'x-filename': Uri.encodeComponent('山中来信.epub'),
        'content-type': 'application/epub+zip',
      },
      body: epubBytes,
    );
    expect(importRes.statusCode, 201);
    final book = jsonDecode(importRes.body) as Map<String, dynamic>;
    final bookKey = book['bookKey'] as String;
    expect(book['title'], '山中来信');
    expect(book['author'], '林清');
    expect(book['hasFile'], isTrue);
    expect(book['hasCover'], isTrue);

    // 2. Serve book via filename-preserving URL with Range + 304 ETag
    final encodedKey = Uri.encodeComponent(bookKey);
    final rangeRes = await http.get(
      Uri.parse('$baseUrl/api/books/$encodedKey/file/book.epub'),
      headers: {
        ...binding(),
        'authorization': 'Bearer ${webDev['token']}',
        'range': 'bytes=0-15',
      },
    );
    expect(rangeRes.statusCode, 206);
    expect(rangeRes.bodyBytes.length, 16);
    expect(rangeRes.headers['content-range'], startsWith('bytes 0-15/'));
    final etag = rangeRes.headers['etag']!;

    final notMod = await http.get(
      Uri.parse('$baseUrl/api/books/$encodedKey/file/book.epub'),
      headers: {
        ...binding(),
        'authorization': 'Bearer ${webDev['token']}',
        'if-none-match': etag,
      },
    );
    expect(notMod.statusCode, 304);

    // 3. Subscribe to SSE before phone pushes progress
    final sseClient = http.Client();
    final sseReq = http.Request('GET', Uri.parse('$baseUrl/api/events'))
      ..headers.addAll(binding())
      ..headers['authorization'] = 'Bearer ${webDev['token']}';
    final sseStream = await sseClient.send(sseReq);
    final sseCompleter = Completer<String>();
    final sseBuf = StringBuffer();
    final sseSub = sseStream.stream.transform(utf8.decoder).listen((chunk) {
      sseBuf.write(chunk);
      if (sseBuf.toString().contains('event: sync') &&
          sseBuf.toString().contains('epubcfi(/6/8)')) {
        if (!sseCompleter.isCompleted) sseCompleter.complete(sseBuf.toString());
      }
    });

    final seqBeforeProgress = app.db.latestSeq;

    // 4. Phone pushes tiny delta progress + reading time via /api/sync/push
    final phoneClock = HlcClock(nodeId: phoneDev['deviceId'] as String);
    final progressHlc = phoneClock.tick();
    final pushPayload = jsonEncode({
      'idempotencyKey': 'push-progress-1',
      'books': [
        {
          ...book,
          'lastReadPosition': 'epubcfi(/6/8)',
          'readingPercentage': 0.42,
          'progressUpdateTimeIso': DateTime.now().toUtc().toIso8601String(),
          'progressHlc': progressHlc.encode(),
        }
      ],
      'readingTimeCounters': [
        {
          'deviceId': phoneDev['deviceId'],
          'bookKey': bookKey,
          'date': '2026-12-25',
          'seconds': 180,
        }
      ],
    });
    final pushRes = await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: pushPayload,
    );
    expect(pushRes.statusCode, 200);
    // Retrying same idempotencyKey returns cached result without inflating seq
    final seqAfterPush = app.db.latestSeq;
    final pushRetry = await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: pushPayload,
    );
    expect(pushRetry.statusCode, 200);
    expect(app.db.latestSeq, seqAfterPush);

    // SSE receives live progress update
    final sseText =
        await sseCompleter.future.timeout(const Duration(seconds: 3));
    expect(sseText, contains('Pixel Phone'));
    expect(sseText, contains('0.42'));
    await sseSub.cancel();
    sseClient.close();

    // 5. Delta pull since before progress is tiny (< 2 KB)
    final pullRes = await http.get(
      Uri.parse('$baseUrl/api/sync/pull?since=$seqBeforeProgress'),
      headers: webHeaders,
    );
    expect(pullRes.statusCode, 200);
    expect(pullRes.bodyBytes.length, lessThan(2048));
    final pullJson = jsonDecode(pullRes.body) as Map<String, dynamic>;
    expect((pullJson['books'] as List).length, 1);
    expect((pullJson['books'] as List).first['readingPercentage'], 0.42);

    // 6. Web adds reading time delta with idempotency retry -> total = 180 + 45 = 225
    for (var attempt = 0; attempt < 2; attempt++) {
      final rtRes = await http.post(
        Uri.parse('$baseUrl/api/books/$encodedKey/reading-time'),
        headers: webHeaders,
        body: jsonEncode({
          'deltaSeconds': 45,
          'date': '2026-12-25',
          'idempotencyKey': 'web-rt-1',
        }),
      );
      expect(rtRes.statusCode, 200);
    }
    final refreshedBook = jsonDecode(
      (await http.get(Uri.parse('$baseUrl/api/books/$encodedKey'),
              headers: webHeaders))
          .body,
    ) as Map<String, dynamic>;
    expect(refreshedBook['totalReadingSeconds'], 225);

    // 7. Create a thought on Web, then simulate concurrent offline edit from Phone -> conflict retained & resolved
    final noteRes = await http.post(
      Uri.parse('$baseUrl/api/books/$encodedKey/notes'),
      headers: webHeaders,
      body: jsonEncode({
        'type': 'thought',
        'cfi': 'epubcfi(/6/8!/4/2)',
        'content': '他把信折好，又放回抽屉',
        'chapter': '第一章',
        'color': '66CCFF',
        'readerNote': '网页端初稿',
      }),
    );
    expect(noteRes.statusCode, 201);
    final createdNote = jsonDecode(noteRes.body) as Map<String, dynamic>;
    final noteKey = createdNote['noteKey'] as String;

    // Phone offline edit using an independent HLC that hasn't seen Web's later edit
    final baseHlc = HlcTimestamp.parse(createdNote['readerNoteHlc'] as String);
    final baseVersions = ThoughtVersions.initial(baseHlc, '网页端初稿');

    // Web edits to v2
    await http.put(
      Uri.parse('$baseUrl/api/notes/$noteKey'),
      headers: webHeaders,
      body: jsonEncode({'readerNote': '网页端修改版'}),
    );

    // Phone pushes concurrent offline edit branched from baseVersions
    final phoneOfflineHlc = HlcTimestamp(
      wallTimeMs: baseHlc.wallTimeMs + 5000,
      counter: 0,
      nodeId: phoneDev['deviceId'] as String,
    );
    final phoneBranch = baseVersions.write(phoneOfflineHlc, '手机离线修改版');
    final phoneNotePayload = SyncNoteRecord(
      noteKey: noteKey,
      bookKey: bookKey,
      cfi: createdNote['cfi'] as String,
      type: createdNote['type'] as String,
      content: createdNote['content'] as String,
      chapter: '第一章',
      color: '66CCFF',
      styleHlc: baseHlc,
      readerNote: phoneBranch.visible,
      readerNoteHlc: phoneOfflineHlc,
      updateTimeIso: DateTime.now().toUtc().toIso8601String(),
      isDeleted: false,
      deleteHlc: baseHlc,
      versions: phoneBranch,
    );
    await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: jsonEncode({
        'notes': [phoneNotePayload.toJson()]
      }),
    );

    final bookNotes = jsonDecode(
      (await http.get(Uri.parse('$baseUrl/api/books/$encodedKey/notes'),
              headers: webHeaders))
          .body,
    ) as Map<String, dynamic>;
    final mergedNote =
        (bookNotes['notes'] as List).first as Map<String, dynamic>;
    expect(mergedNote['hasConflict'], isTrue);
    expect((mergedNote['conflictHeads'] as List).length, 2);

    // A stale resolver must not accept one version over an unseen edit.
    final staleResolve = await http.post(
      Uri.parse('$baseUrl/api/notes/$noteKey/resolve-conflict'),
      headers: webHeaders,
      body: jsonEncode({
        'readerNote': '过时选择',
        'serverSeq': (mergedNote['serverSeq'] as int) - 1
      }),
    );
    expect(staleResolve.statusCode, 409);
    // Resolve conflict on Web
    final resolveRes = await http.post(
      Uri.parse('$baseUrl/api/notes/$noteKey/resolve-conflict'),
      headers: webHeaders,
      body: jsonEncode({'readerNote': '最终合并想法'}),
    );
    expect(resolveRes.statusCode, 200);
    final resolvedNote = jsonDecode(resolveRes.body) as Map<String, dynamic>;
    expect(resolvedNote['hasConflict'], isFalse);
    expect(resolvedNote['readerNote'], '最终合并想法');

    final duplicateResolve = await http.post(
      Uri.parse('$baseUrl/api/notes/$noteKey/resolve-conflict'),
      headers: webHeaders,
      body: jsonEncode(
          {'readerNote': '过时选择', 'serverSeq': mergedNote['serverSeq']}),
    );
    expect(duplicateResolve.statusCode, 409);
    // 8. Hot backup via VACUUM INTO
    final backupRes = await http.post(
      Uri.parse('$baseUrl/api/admin/backup'),
      headers: webHeaders,
    );
    expect(backupRes.statusCode, 200);
    final backupJson = jsonDecode(backupRes.body) as Map<String, dynamic>;
    final backupFile = File(
      p.join(tempDir.path, 'data', 'backups', backupJson['fileName'] as String),
    );
    expect(backupFile.existsSync(), isTrue);
    final verifyDb = sqlite3.open(backupFile.path, mode: OpenMode.readOnly);
    try {
      expect(
          verifyDb
              .select("SELECT value FROM server_meta WHERE key='generation'")
              .single['value'],
          isNot(app.db.generation));
      expect(
          verifyDb.select("SELECT * FROM devices WHERE revoked_at_ms IS NULL"),
          isEmpty);
      expect(verifyDb.select("SELECT * FROM web_sessions"), isEmpty);
      final cnt = verifyDb.select('SELECT COUNT(*) AS c FROM books').first['c'];
      expect(cnt, 1);
    } finally {
      verifyDb.dispose();
    }
    final generations = {app.db.generation};
    for (final copy in ['restore-a', 'restore-b']) {
      final destination = p.join(tempDir.path, copy);
      Directory(p.join(destination, 'db')).createSync(recursive: true);
      await backupFile.copy(p.join(destination, 'db', 'anx_cloud.db'));
      final restored = AnxCloudApp(dataDir: destination);
      final endpoint =
          await shelf_io.serve(restored.buildHandler(), '127.0.0.1', 0);
      try {
        expect(restored.db.libraryId, app.db.libraryId);
        expect(generations.add(restored.db.generation), isTrue);
        final oldSession = await http.get(
            Uri.parse('http://127.0.0.1:${endpoint.port}/api/books'),
            headers: webHeaders);
        expect(oldSession.statusCode, 401);
      } finally {
        await endpoint.close(force: true);
        await restored.close();
      }
      final reopened = AnxCloudApp(dataDir: destination);
      expect(generations, contains(reopened.db.generation));
      await reopened.close();
    }
  });

  test(
      'M3: CBZ natural-order per-page streaming, auto cover, & CRDT reading-time editing',
      () async {
    // Login as Web device & phone device
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'M3-Web',
        'platform': 'web',
      }),
    );
    expect(loginRes.statusCode, 200);
    final token = (jsonDecode(loginRes.body) as Map)['token'] as String;
    final authHeaders = {...binding(), 'authorization': 'Bearer $token'};

    // Build a minimal valid PNG (1x1 pixel) and a CBZ archive with out-of-order names + junk entries
    final png1 = Uint8List.fromList([
      0x89,
      0x50,
      0x4e,
      0x47,
      0x0d,
      0x0a,
      0x1a,
      0x0a,
      0x00,
      0x00,
      0x00,
      0x0d,
      0x49,
      0x48,
      0x44,
      0x52,
      0x00,
      0x00,
      0x00,
      0x01,
      0x00,
      0x00,
      0x00,
      0x01,
      0x08,
      0x06,
      0x00,
      0x00,
      0x00,
      0x1f,
      0x15,
      0xc4,
      0x89,
      0x00,
      0x00,
      0x00,
      0x0a,
      0x49,
      0x44,
      0x41,
      0x54,
      0x78,
      0x9c,
      0x63,
      0x00,
      0x01,
      0x00,
      0x00,
      0x05,
      0x00,
      0x01,
      0x0d,
      0x0a,
      0x2d,
      0xb4,
      0x00,
      0x00,
      0x00,
      0x00,
      0x49,
      0x45,
      0x4e,
      0x44,
      0xae,
      0x42,
      0x60,
      0x82,
    ]);
    final png2 =
        Uint8List.fromList([...png1, 0x00]); // distinct payload for page 2
    final png10 = Uint8List.fromList(
        [...png1, 0x00, 0x00]); // distinct payload for page 10

    final cbz = Archive()
      ..addFile(ArchiveFile('__MACOSX/._page1.png', png1.length, png1))
      ..addFile(ArchiveFile('.hidden.png', png1.length, png1))
      ..addFile(ArchiveFile('ch1/page10.png', png10.length, png10))
      ..addFile(ArchiveFile('ch1/page2.png', png2.length, png2))
      ..addFile(ArchiveFile('ch1/page3.AVIF', png2.length, png2))
      ..addFile(ArchiveFile('ch1/page4.avif', png2.length, png2))
      ..addFile(ArchiveFile('ch1/.cover.jxl', png2.length, png2))
      ..addFile(ArchiveFile('__MACOSX/._scan.tiff', png2.length, png2))
      ..addFile(ArchiveFile('ch1/page1.png', png1.length, png1))
      ..addFile(ArchiveFile('notes.txt', 5, utf8.encode('hello')));
    final cbzBytes = Uint8List.fromList(ZipEncoder().encode(cbz));

    final importRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        ...authHeaders,
        'x-filename': Uri.encodeComponent('Test Manga Vol.1.cbz'),
        'content-type': 'application/octet-stream',
      },
      body: cbzBytes,
    );
    expect(importRes.statusCode, 201);
    final imported = jsonDecode(importRes.body) as Map<String, dynamic>;
    final bookKey = imported['bookKey'] as String;
    expect(imported['format'], 'cbz');
    expect(imported['hasCover'], isTrue); // auto-extracted from page 1!

    // Cover endpoint returns auto-extracted first page PNG
    final coverRes = await http.get(
      Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/cover'),
      headers: authHeaders,
    );
    expect(coverRes.statusCode, 200);
    expect(coverRes.bodyBytes, png1);

    // Manifest lists ONLY 3 valid image pages in natural order: page1, page2, page10
    final manifestRes = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/manifest'),
      headers: authHeaders,
    );
    expect(manifestRes.statusCode, 200);
    final manifest = jsonDecode(manifestRes.body) as Map<String, dynamic>;
    expect(manifest['pageCount'], 3);
    expect(manifest['unsupportedImages'], {'avif': 2});
    final pages = (manifest['pages'] as List).cast<Map<String, dynamic>>();
    expect(pages.map((e) => e['name']).toList(), [
      'ch1/page1.png',
      'ch1/page2.png',
      'ch1/page10.png',
    ]);

    // Single-page streaming returns exact bytes + immutable ETag + 304 on re-fetch
    final p1Res = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/1'),
      headers: authHeaders,
    );
    expect(p1Res.statusCode, 200);
    expect(p1Res.headers['content-type'], 'image/png');
    expect(p1Res.bodyBytes, png2);
    final p1Etag = p1Res.headers['etag']!;
    final p1Cached = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/1'),
      headers: {...authHeaders, 'if-none-match': p1Etag},
    );
    expect(p1Cached.statusCode, 304);

    // Out-of-range page returns 404
    final p99Res = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/99'),
      headers: authHeaders,
    );
    expect(p99Res.statusCode, 404);

    // Reading time statistics + CRDT-safe PATCH (increase -> decrease -> increase) & DELETE
    final addRes = await http.post(
      Uri.parse(
          '$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'deltaSeconds': 600, 'date': '2026-12-24'}),
    );
    expect(addRes.statusCode, 200);

    // Decrease 600 -> 240 via PATCH /api/reading-time
    final decRes = await http.patch(
      Uri.parse('$baseUrl/api/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode(
          {'bookKey': bookKey, 'date': '2026-12-24', 'seconds': 240}),
    );
    expect(decRes.statusCode, 200);
    expect((jsonDecode(decRes.body) as Map)['seconds'], 240);

    // Increase 240 -> 420 via PATCH /api/reading-time
    final incRes = await http.patch(
      Uri.parse('$baseUrl/api/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode(
          {'bookKey': bookKey, 'date': '2026-12-24', 'seconds': 420}),
    );
    expect(incRes.statusCode, 200);
    expect((jsonDecode(incRes.body) as Map)['seconds'], 420);

    // Add a second day to test streak & entries breakdown
    await http.post(
      Uri.parse(
          '$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'deltaSeconds': 300, 'date': '2026-12-25'}),
    );

    final statsRes = await http.get(
      Uri.parse('$baseUrl/api/statistics?today=2026-12-25'),
      headers: authHeaders,
    );
    expect(statsRes.statusCode, 200);
    final stats = jsonDecode(statsRes.body) as Map<String, dynamic>;
    expect(stats['totalSeconds'], 720);
    expect(stats['todaySeconds'], 300);
    expect(stats['activeDays'], 2);
    expect(stats['currentStreakDays'], 2);
    expect(stats['longestStreakDays'], 2);
    expect((stats['entries'] as List).length, 2);

    // DELETE 2026-12-24 cleanly zeroes it via reading_time_cleared (syncs to native clients)
    final delRes = await http.delete(
      Uri.parse(
          '$baseUrl/api/reading-time?bookKey=${Uri.encodeComponent(bookKey)}&date=2026-12-24'),
      headers: authHeaders,
    );
    expect(delRes.statusCode, 200);

    final statsAfter = jsonDecode(
      (await http.get(
        Uri.parse('$baseUrl/api/statistics?today=2026-12-25'),
        headers: authHeaders,
      ))
          .body,
    ) as Map<String, dynamic>;
    expect(statsAfter['totalSeconds'], 300);
    expect(statsAfter['currentStreakDays'], 1);
    expect((statsAfter['entries'] as List).length, 1);

    // Pull delta exposes readingTimeCleared so Android/Windows converge to 0
    final pullRes = await http.get(
      Uri.parse('$baseUrl/api/sync/pull?since=0'),
      headers: authHeaders,
    );
    final pullData = jsonDecode(pullRes.body) as Map<String, dynamic>;
    expect((pullData['readingTimeCleared'] as List), isNotEmpty);
  });

  test(
      'M4: FTS5 CJK+EN search, secret masking, AI SSE proxy, translate cache & TTS proxy',
      () async {
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'M4 Test Device',
        'platform': 'linux',
      }),
    );
    expect(loginRes.statusCode, 200);
    final token = (jsonDecode(loginRes.body) as Map)['token'] as String;
    final authHeaders = {...binding(), 'authorization': 'Bearer $token'};

    // Start local mock upstream for OpenAI SSE chat, custom translate, and OpenAI TTS
    final protocolCalls = <String>[];
    const contextText = '上文摘要\nearlier\n\n当前问题\nthird';
    var chatCalls = 0;
    var translateUpstreamCalls = 0;
    Map<String, dynamic>? lastTranslatePayload;
    final mockUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockUpstream.close(force: true));
    mockUpstream.listen((HttpRequest req) async {
      final rawBody = await utf8.decoder.bind(req).join();
      final body = rawBody.isNotEmpty
          ? jsonDecode(rawBody) as Map<String, dynamic>
          : const <String, dynamic>{};

      final gemini = req.uri.path == '/v1/models/fixture:streamGenerateContent';
      if (gemini || req.uri.path == '/v1/messages') {
        final first =
            (body[gemini ? 'contents' : 'messages'] as List).first as Map;
        expect(first['role'], 'user');
        expect(
            gemini ? first['parts'][0]['text'] : first['content'], contextText);
        protocolCalls.add(gemini ? 'gemini' : 'anthropic');
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        final data = gemini
            ? {
                'candidates': [
                  {
                    'content': {
                      'parts': [
                        {'text': 'context accepted'}
                      ]
                    }
                  }
                ]
              }
            : {
                'type': 'content_block_delta',
                'delta': {'text': 'context accepted'}
              };
        req.response.write('data: ${jsonEncode(data)}\n\n');
        req.response.write(gemini
            ? 'data: {"candidates":[{"finishReason":"STOP"}]}\n\n'
            : 'data: {"type":"message_stop"}\n\n');
        await req.response.close();
        return;
      }

      if (req.uri.path == '/v1/chat/completions') {
        chatCalls++;
        if (chatCalls == 1) {
          expect(jsonEncode(body['tools']), contains('search_book'));
          expect(jsonEncode(body['messages']), isNot(contains('OEBPS/ch2.xhtml')));
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'choices': [
              {
                'message': {
                  'role': 'assistant',
                  'tool_calls': [
                    {'id':'retrieve','type':'function','function':{'name':'search_book','arguments':'{"query":"渡口"}'}}
                  ]
                }
              }
            ]
          }));
          await req.response.close();
          return;
        }
        expect(jsonEncode(body['messages']),contains('OEBPS/ch2.xhtml'));
        expect(req.headers.value('authorization'),
            'Bearer sk-super-secret-ai-key-9999');
        req.response.statusCode = 200;
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': '根据引文 [1]，'}
                  }
                ]
              })}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': '渡口回音象征旧日重逢。'}
                  }
                ]
              })}\n\n',
        );
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
        return;
      }

      if (req.uri.path == '/translate') {
        expect(req.headers.value('authorization'), 'Bearer tr-secret-7777');
        translateUpstreamCalls++;
        lastTranslatePayload = body;
        final texts = (body['texts'] as List).map((e) => e.toString()).toList();
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'translations': texts.map((t) => '[译]$t').toList(),
        }));
        await req.response.close();
        return;
      }

      if (req.uri.path == '/v1/audio/speech') {
        expect(req.headers.value('authorization'), 'Bearer tts-secret-8888');
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('audio', 'mpeg');
        req.response
            .add(Uint8List.fromList([0x49, 0x44, 0x33, 0x03, 0x00, 0x00]));
        await req.response.close();
        return;
      }

      req.response.statusCode = 404;
      await req.response.close();
    });
    final mockBase = 'http://127.0.0.1:${mockUpstream.port}';

    // 1. Save service credentials and verify strict masking across ALL endpoints
    final putCfg = await http.put(
      Uri.parse('$baseUrl/api/services/config'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'ai': {
          'activeProviderId': 'mock-openai',
          'providers': [
            {
              'id': 'mock-openai',
              'name': 'Local Mock LLM',
              'protocol': 'openai',
              'baseUrl': '$mockBase/v1',
              'apiKey': 'sk-super-secret-ai-key-9999',
              'model': 'mock-gpt-4o',
            },
            for (final protocol in ['anthropic', 'gemini'])
              {
                'id': protocol,
                'name': protocol,
                'protocol': protocol,
                'baseUrl': '$mockBase/v1',
                'model': 'fixture'
              },
          ],
        },
        'translate': {
          'provider': 'custom',
          'targetLang': 'zh-CN',
          'baseUrl': '$mockBase/translate',
          'apiKey': 'tr-secret-7777',
        },
        'tts': {
          'engine': 'openai',
          'baseUrl': '$mockBase/v1',
          'apiKey': 'tts-secret-8888',
          'voice': 'nova',
        },
      }),
    );
    expect(putCfg.statusCode, 200);
    expect(putCfg.body.contains('sk-super-secret-ai-key-9999'), isFalse);
    expect(putCfg.body.contains('tr-secret-7777'), isFalse);
    expect(putCfg.body.contains('tts-secret-8888'), isFalse);

    final getCfg = await http.get(
      Uri.parse('$baseUrl/api/services/config'),
      headers: authHeaders,
    );
    expect(getCfg.statusCode, 200);
    expect(getCfg.body.contains('sk-super-secret'), isFalse);
    final cfgJson = jsonDecode(getCfg.body) as Map<String, dynamic>;
    final aiProv = ((cfgJson['ai'] as Map)['providers'] as List).first as Map;
    expect(aiProv['hasApiKey'], isTrue);
    expect(aiProv['apiKeyPreview'], '••••••');
    final sealed =
        app.db.getPreferenceGroup('_cloud_services')!['payload'] as Map;
    expect(sealed.keys, unorderedEquals(['version', 'sealed']));
    expect(jsonEncode(sealed), isNot(contains('sk-super-secret')));
    final keyFile =
        File(p.join(tempDir.path, 'data', 'secrets', 'services.key'));
    expect(keyFile.lengthSync(), 32);
    if (Platform.isLinux) expect(keyFile.statSync().mode & 63, 0);

    // Verify generic preference endpoints NEVER leak _cloud_services secrets
    final prefsRes = await http.get(
      Uri.parse('$baseUrl/api/preferences'),
      headers: authHeaders,
    );
    expect(prefsRes.body.contains('sk-super-secret'), isFalse);
    expect(prefsRes.body.contains('_cloud_services'), isFalse);

    final allPrefsRes = await http.get(
      Uri.parse('$baseUrl/api/preferences/all'),
      headers: authHeaders,
    );
    expect(allPrefsRes.body.contains('sk-super-secret'), isFalse);

    // Partial update without apiKey preserves stored server secret
    final partialCfg = await http.put(
      Uri.parse('$baseUrl/api/services/config'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'translate': {'targetLang': 'en-US'},
      }),
    );
    expect(partialCfg.statusCode, 200);
    expect(
      ((jsonDecode(partialCfg.body) as Map)['config']['translate']
          as Map)['hasApiKey'],
      isTrue,
    );

    // 2. Import multi-chapter EPUB and verify FTS5 CJK & English search
    ArchiveFile makeZipEntry(String name, String content) {
      final b = utf8.encode(content);
      return ArchiveFile(name, b.length, b);
    }

    final epubArchive = Archive()
      ..addFile(makeZipEntry('mimetype', 'application/epub+zip'))
      ..addFile(makeZipEntry(
        'META-INF/container.xml',
        '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>''',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/content.opf',
        '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>山中来信测试</dc:title><dc:creator>林清</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
</package>''',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/ch1.xhtml',
        '<html><body><h1>第一章 初雪与旧信</h1><p>窗外松林冬风作响，Architecture Design 笔记记录在册。</p></body></html>',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/ch2.xhtml',
        '<html><body><h1>第二章 渡口回音</h1><p>渡口的木船停在雾里，钟声从对岸传来。</p></body></html>',
      ));
    final epubBytes = ZipEncoder().encode(epubArchive);
    final impRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        ...authHeaders,
        'x-filename': 'm4_fts_sample.epub',
        'content-type': 'application/epub+zip',
      },
      body: epubBytes,
    );
    expect(impRes.statusCode, 201);
    final bookKey = (jsonDecode(impRes.body) as Map)['bookKey'] as String;

    // Explicit reindex + CJK 2-char search + English prefix search
    final reindexRes = await http.post(
      Uri.parse('$baseUrl/api/search/reindex'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'force': true}),
    );
    expect(reindexRes.statusCode, 200);
    expect((jsonDecode(reindexRes.body) as Map)['totalPassages'],
        greaterThanOrEqualTo(2));

    final cjkSearch = await http.get(
      Uri.parse(
          '$baseUrl/api/search?q=${Uri.encodeQueryComponent('渡口')}&scope=passages'),
      headers: authHeaders,
    );
    expect(cjkSearch.statusCode, 200);
    final cjkHits = (jsonDecode(cjkSearch.body) as Map)['hits'] as List;
    expect(cjkHits, isNotEmpty);
    expect((cjkHits.first as Map)['locator'], 'OEBPS/ch2.xhtml');
    expect(((cjkHits.first as Map)['snippet'] as Map)['match'], '渡口');

    final enSearch = await http.get(
      Uri.parse('$baseUrl/api/search?q=Arch&scope=passages'),
      headers: authHeaders,
    );
    expect((jsonDecode(enSearch.body) as Map)['hits'] as List, isNotEmpty);

    // 3. Reading-data CRUD (glossary + AI role) synced cleanly via CRDT ThoughtVersions
    final putGloss = await http.put(
      Uri.parse(
          '$baseUrl/api/reading-data/glossaries/${Uri.encodeComponent(bookKey)}'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'data': {
          'terms': {'Ferry': '渡口'}
        },
      }),
    );
    expect(putGloss.statusCode, 200);

    final putRole = await http.put(
      Uri.parse('$baseUrl/api/reading-data/roles/role_critic'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'data': {'name': '文学评论家', 'body': '侧重意象与叙事结构分析'},
      }),
    );
    expect(putRole.statusCode, 200);

    final rolesList = await http.get(
      Uri.parse('$baseUrl/api/reading-data/roles'),
      headers: authHeaders,
    );
    expect(((jsonDecode(rolesList.body) as Map)['items'] as List).length, 1);

    // 4. AI SSE Streaming Proxy with FTS5 citations & automatic session persistence
    final chatReq = http.Request(
      'POST',
      Uri.parse('$baseUrl/api/ai/chat/stream'),
    )
      ..headers.addAll({...authHeaders, 'content-type': 'application/json'})
      ..body = jsonEncode({
        'sessionId': 'sess_m4_e2e',
        'bookKey': bookKey,
        'searchBook': true,
        'scope': 'whole_book',
        'messages': [
          {'role': 'user', 'content': '渡口意味着什么？'},
        ],
      });
    final chatStreamRes = await http.Client().send(chatReq);
    expect(chatStreamRes.statusCode, 200);
    final sseBody = await chatStreamRes.stream.bytesToString();
    expect(sseBody, contains('event: citations'));
    expect(sseBody, contains('OEBPS/ch2.xhtml'));
    expect(sseBody, contains('event: delta'));
    expect(sseBody, contains('渡口回音象征旧日重逢'));
    expect(sseBody, contains('event: done'));

    // Session persisted and visible to both Web /api/ai/sessions and Flutter /api/sync/ai-history
    final sessionsRes = await http.get(
      Uri.parse('$baseUrl/api/ai/sessions'),
      headers: authHeaders,
    );
    final sessions = (jsonDecode(sessionsRes.body) as Map)['sessions'] as List;
    expect(sessions.any((s) => (s as Map)['id'] == 'sess_m4_e2e'), isTrue);

    final syncAiRes = await http.get(
      Uri.parse('$baseUrl/api/sync/ai-history'),
      headers: authHeaders,
    );
    expect(
      ((jsonDecode(syncAiRes.body) as Map)['conversations'] as List)
          .any((c) => (c as Map)['id'] == 'sess_m4_e2e'),
      isTrue,
    );

    // A native client has checkpointed a partial answer. Refusing the
    // mutation after streaming would still have incurred an upstream request.
    final bundle = jsonDecode(syncAiRes.body) as Map<String, dynamic>;
    final native = (bundle['conversations'] as List)
        .firstWhere((s) => s['id'] == 'sess_m4_e2e');
    native['completed'] = false;
    native['updatedAt'] = (native['updatedAt'] as int) + 1;
    final seq = await app.db.writeTxn(() => app.db.putAiHistoryBundleInTxn(
        bundle: {...bundle, 'baseRevision': bundle['revision']},
        sourceDevice: 'other'));
    expect(chatCalls, 2);
    final refusal = await http.post(Uri.parse('$baseUrl/api/ai/chat/stream'),
        headers: {...authHeaders, 'content-type': 'application/json'},
        body: jsonEncode({
          'sessionId': 'sess_m4_e2e',
          'revision': seq,
          'messages': [
            {'role': 'user', 'content': 'Next?'}
          ]
        }));
    expect(refusal.statusCode, 409);
    expect(jsonDecode(refusal.body)['error'], 'conversation_changed');
    expect(chatCalls, 2);

    for (final protocol in ['anthropic', 'gemini']) {
      final response = await http.post(Uri.parse('$baseUrl/api/ai/chat/stream'),
          headers: {...authHeaders, 'content-type': 'application/json'},
          body: jsonEncode({
            'providerId': protocol,
            'messages': [
              {'role': 'user', 'content': contextText}
            ]
          }));
      expect(response.statusCode, 200);
      expect(response.body, contains('context accepted'));
    }
    expect(protocolCalls, ['anthropic', 'gemini']);

    // 5. Translation proxy with book glossary & SQLite cache
    final tr1 = await http.post(
      Uri.parse('$baseUrl/api/translate'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'bookKey': bookKey,
        'targetLang': 'zh-CN',
        'texts': ['Ferry in the mist', 'Winter pines'],
      }),
    );
    expect(tr1.statusCode, 200);
    final tr1Json = jsonDecode(tr1.body) as Map<String, dynamic>;
    expect(tr1Json['translatedCount'], 2);
    expect(tr1Json['cachedCount'], 0);
    expect(
        tr1Json['translations'], ['[译]Ferry in the mist', '[译]Winter pines']);
    expect((lastTranslatePayload?['glossary'] as Map?)?['Ferry'], '渡口');
    expect(translateUpstreamCalls, 1);

    // Second identical request hits SQLite translation_cache (0 upstream calls)
    final tr2 = await http.post(
      Uri.parse('$baseUrl/api/translate'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'bookKey': bookKey,
        'targetLang': 'zh-CN',
        'texts': ['Ferry in the mist', 'Winter pines'],
      }),
    );
    expect(tr2.statusCode, 200);
    final tr2Json = jsonDecode(tr2.body) as Map<String, dynamic>;
    expect(tr2Json['translatedCount'], 0);
    expect(tr2Json['cachedCount'], 2);
    expect(translateUpstreamCalls, 1);

    // The configured target was changed to English above. It must not
    // reuse the Chinese glossary or the matching source text's cache.
    final english = await http.post(
      Uri.parse('$baseUrl/api/translate'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'bookKey': bookKey, 'text': 'Ferry in the mist'}),
    );
    expect(english.statusCode, 200);
    expect(lastTranslatePayload?['targetLang'], 'en-US');
    expect(lastTranslatePayload?['glossary'], isNull);
    expect(translateUpstreamCalls, 2);

    // 6. Online TTS synthesis proxy returns audio bytes
    final ttsRes = await http.post(
      Uri.parse('$baseUrl/api/tts/synthesize'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'text': '渡口的木船停在雾里'}),
    );
    expect(ttsRes.statusCode, 200);
    expect(ttsRes.headers['content-type'], contains('audio/mpeg'));
    expect(ttsRes.bodyBytes.take(3).toList(), [0x49, 0x44, 0x33]);
  });
}
