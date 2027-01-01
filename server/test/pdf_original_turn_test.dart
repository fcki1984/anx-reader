import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

import 'pdf_fixture.dart';

void main() {
  test(
      'PDF check sends only the confirmed physical page once to the selected model',
      () async {
    final root = await Directory.systemTemp.createTemp('reader-turns-');
    final app = AnxCloudApp(dataDir: root.path);
    final server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final mock = await HttpServer.bind('127.0.0.1', 0);
    final client = http.Client();
    addTearDown(() async {
      client.close();
      await mock.close(force: true);
      await server.close(force: true);
      await app.close();
      await root.delete(recursive: true);
    });
    final credential =
        await app.auth.issueDeviceToken(deviceName: 'fixture', platform: 'web');
    final headers = {
      'authorization': 'Bearer ${credential.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
    Uri url(String path) =>
        Uri.parse('http://127.0.0.1:${server.port}/api/$path');
    Future<Map> send(String path,
        {Object? data, String method = 'POST', String? op}) async {
      final req = http.Request(method, url(path))..headers.addAll(headers);
      if (op != null) req.headers['x-anx-operation'] = op;
      if (data != null) req.body = jsonEncode(data);
      final result = await http.Response.fromStream(await client.send(req));
      expect(result.statusCode, anyOf(200, 201), reason: result.body);
      final body = utf8.decode(result.bodyBytes);
      if (path == 'ai/chat/stream') {
        expect(body, contains('event: done'), reason: body);
        return jsonDecode(body.split('event: done\ndata: ').last);
      }
      return jsonDecode(body);
    }

    final calls = <Map>[];
    mock.listen((req) async {
      expect(req.uri.path, '/v1/responses');
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      calls.add(body);
      final index = calls.length;
      final response = {
        'type': 'response.completed',
        'response': {
          'usage': {
            'input_tokens': 10000 + index * 100,
            if (index % 5 != 0)
              'input_tokens_details': {'cached_tokens': index == 1 ? 0 : 9000},
            'output_tokens': 10
          }
        }
      };
      req.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      req.response.write(
          'data: {"type":"response.output_text.delta","delta":"reply-$index"}\n\ndata: ${jsonEncode(response)}\n\n');
      await req.response.close();
    });
    await send('services/config', method: 'PUT', data: {
      'ai': {
        'activeProviderId': 'test',
        'providers': [
          {
            'id': 'test',
            'name': 'Local',
            'protocol': 'responses',
            'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
            'model': 'synthetic'
          }
        ]
      }
    });
    final uploaded = await client.post(url('books/import'),
        headers: {...headers, 'x-filename': 'reader.pdf'}, body: pdfFixture());
    expect(uploaded.statusCode, 201, reason: uploaded.body);
    final book = jsonDecode(uploaded.body)['bookKey'] as String;
    final hash = app.db.getBook(book)!.fileSha256;
    final route = jsonEncode(
        ['test', 'synthetic', 'http://127.0.0.1:${mock.port}/v1', 'responses']);
    const chat = 'pdf-original';
    Future<Map> snapshot() async {
      final docs = await send('ai/sessions', method: 'GET');
      return (docs['sessions'] as List).singleWhere((s) => s['id'] == chat);
    }

    Future<Map<String, dynamic>> question(String id, String text,
        {Map? previous}) async {
      final latest = {'role': 'user', 'id': id, 'content': text};
      final saved = await send('ai/sessions/$chat', method: 'PUT', data: {
        if (previous != null) 'revision': previous['revision'],
        'bookKey': book,
        'messages': [
          if (previous != null)
            for (final m in previous['messages'])
              {'id': m['id'], 'role': m['role'], 'content': m['content']},
          latest
        ]
      });
      return {
        'sessionId': chat,
        'bookKey': book,
        'revision': saved['seq'],
        'messages': [latest],
        'chatTarget': route,
        'fileSha256': hash,
        'grants': ['chapter_content_by_href']
      };
    }

    Future<void> reject(Map data) async {
      final before = calls.length;
      final response = await client.post(url('ai/chat/stream'),
          headers: headers, body: jsonEncode(data));
      expect(response.statusCode, anyOf(400, 409),
          reason:
              response.body.substring(0, response.body.length.clamp(0, 200)));
      expect(calls, hasLength(before));
    }

    final turn = await question('p1', '这段话里，作者想表达什么？');
    final check = {...turn, 'pdfImagePage': 2};
    for (final change in [
      {'fileSha256': 'another-edition'},
      {'chatTarget': 'other'},
      {'chatTarget': null},
      {'grants': []},
      {
        'grants': ['current_chapter_content'],
        'currentCfi': 'epubcfi(/6/2)'
      },
      {'pdfImagePage': 0},
      {'pdfImagePage': 2.5}
    ]) {
      await reject({...check, ...change});
    }
    // An atomic submission normally pins the resolved model automatically.
    // That default cannot stand in for the reader's PDF destination choice.
    await reject({
      ...check,
      'submissionId': 'missing-confirmed-pdf-target',
      'sessionId': 'pdf-no-target',
      'revision': 0,
      'sessionWrite': {
        'id': 'pdf-no-target',
        'bookKey': book,
        'messages': turn['messages'],
      },
      'chatTarget': null,
    });
    await send('ai/chat/stream', data: check);
    expect(calls, hasLength(1));
    final encoded = jsonEncode(calls.single);
    expect('data:image/jpeg;base64,'.allMatches(encoded), hasLength(1));
    expect(encoded, contains('中文检索第三节'));
    expect(encoded, isNot(contains('LOCAL READER')));
    final stored = await snapshot();
    expect(jsonEncode(stored), isNot(contains('base64')));
    final assistant = stored['messages'].last;
    expect(assistant['citations'].single['locator'], 'epubcfi(/6/4)');
    expect(assistant['toolSteps'].first['originalPage'], isTrue);
    expect(assistant['toolSteps'].first['page'], 2);
    final next = await question('p2', '帮我看看第 2 页原图。', previous: stored);
    await send('ai/chat/stream', data: next);
    expect(calls, hasLength(2));
    expect(jsonEncode(calls.last), isNot(contains('data:image/')));
    expect(jsonEncode(calls.last), isNot(contains('中文检索第三节')));
    final blank = await question('p3', '帮我对照本页原图。', previous: await snapshot());
    await send('ai/chat/stream', data: {
      ...blank,
      'grants': ['current_chapter_content'],
      'currentCfi': 'epubcfi(/6/2)',
      'pdfImagePage': 1
    });
    expect(calls, hasLength(3));
    expect(jsonEncode(calls.last), contains('data:image/jpeg;base64,'));
    expect(jsonEncode(calls.last), contains('本页暂无可用正文'));
    final outside =
        await question('p4', '核对第 5 页原图', previous: await snapshot());
    await reject({...outside, 'pdfImagePage': 5});
    final oversize = await client.post(url('ai/chat/stream'),
        headers: headers,
        body: jsonEncode({...outside, 'pdfImagePage': 1000001}));
    expect(oversize.statusCode, 409);
    expect(jsonDecode(oversize.body)['error'], 'pdf_page_unavailable');
    expect(calls, hasLength(3));

    // The automatic text beside an explicitly confirmed image must use
    // the same real window as a chapter, without adding the displayed page.
    Future<Map> checkLong(String text, Map turn) async {
      app.db.db.execute(
          "INSERT OR REPLACE INTO pdf_ocr_work (book_key,file_sha256,revision,text_revision) VALUES (?,?, 'done','dense')",
          [book, hash]);
      app.db.db.execute(
          "INSERT OR REPLACE INTO pdf_ocr_pages (book_key,file_sha256,page,revision,partial,data_json) VALUES (?,?,2,'dense',0,?)",
          [
            book,
            hash,
            jsonEncode({
              'lines': [
                for (final line in text.split('\n'))
                  {
                    'text': line,
                    'box': [0.0, 0.0, 1.0, 1.0]
                  }
              ]
            })
          ]);
      await send('ai/chat/stream', data: {
        ...turn,
        'pdfImagePage': 2,
        'chapterText': 'OTHER_PAGE_SHOULD_NOT_APPEAR',
      });
      expect(jsonEncode(calls.last),
          isNot(contains('OTHER_PAGE_SHOULD_NOT_APPEAR')));
      expect(jsonEncode(calls.last), contains('data:image/jpeg;base64,'));
      return (await snapshot())['messages'].last as Map;
    }

    final content = '校正𠀀' * 4800 + 'DENSE_PAGE_END';
    final full = await checkLong(content, outside);
    expect(jsonEncode(calls.last), contains('DENSE_PAGE_END'));
    expect(full['usage']['attachedCharacters'], content.runes.length);
    expect(full['toolSteps'].first['characters'], content.runes.length);
    expect(full['toolSteps'].first['complete'], isTrue);
    final more = await question('p5', '再看看第二页。', previous: await snapshot());
    final large = '校正𠀀' * 170000 + 'NOT_IN_CONTEXT_END';
    final partial = await checkLong(large, more);
    final supplied = partial['usage']['attachedCharacters'] as int;
    expect(supplied, greaterThan(6000));
    expect(supplied, lessThan(large.runes.length));
    expect(partial['usage']['chapterCharacters'], large.runes.length);
    expect(partial['toolSteps'].first['characters'], supplied);
    expect(partial['toolSteps'].first['complete'], isFalse);
    expect(jsonEncode(calls.last), isNot(contains('NOT_IN_CONTEXT_END')));
    expect(jsonEncode(calls.last), contains('未包含全部正文'));
  },
      skip: !Platform.isLinux && !Platform.isMacOS
          ? 'Poppler tools required'
          : false);
}
