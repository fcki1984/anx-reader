import 'dart:convert';
import 'dart:io';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  test(
      'Responses keeps chat and thought cache keys scoped across committed turns',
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
        headers: {...headers, 'x-filename': 'reader.txt'},
        body: utf8.encode('第一章 黎明\n河岸边有一片开花的树。'));
    expect(uploaded.statusCode, 201);
    final book = jsonDecode(uploaded.body)['bookKey'];
    const chat = 'synthetic-main';
    Future<Map> snapshot() async {
      final docs = await send('ai/sessions', method: 'GET');
      return (docs['sessions'] as List).singleWhere((s) => s['id'] == chat);
    }

    for (var i = 1; i <= 12; i++) {
      final chapter = switch (i) {
        4 || 5 => 'chapter-alpha',
        6 => 'chapter-beta',
        _ => null
      };
      final latest = {
        'role': 'user',
        'id': 'u-$i',
        'content': chapter == null ? 'question-$i' : '「quote-$i」\nquestion-$i'
      };
      final previous = i > 1 ? await snapshot() : null;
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
      await send('ai/chat/stream', data: {
        'sessionId': chat,
        'bookKey': book,
        'revision': saved['seq'],
        'messages': [latest],
        if (i == 2) 'selectedText': 'only-this-question',
        if (chapter != null) ...{
          'scope': 'current_chapter',
          'chapterTitle': 'label-$chapter',
          'chapterText': 'text-$chapter',
          'selectedText': 'quote-$i',
          'selectedChapter': 'label-$chapter',
        },
      });
      expect(calls, hasLength(i));
      final req = calls.last;
      expect(req['store'], false);
      expect(req['prompt_cache_key'], matches(RegExp(r'^anx-[0-9a-f]{32}$')));
      expect(req['prompt_cache_key'], calls.first['prompt_cache_key']);
      expect(req, isNot(contains('instructions')));
      expect(req['input'].first, calls.first['input'].first);
      expect(req['input'].first['role'], 'developer');
      expect(req['input'].first['content'], contains('Anx Reader'));
      final input = req['input'] as List;
      expect(input[1]['role'], 'user');
      expect(input[1]['content'], contains('【当前书籍】'));
      expect(input[i * 2], {'role': 'user', 'content': latest['content']});
      expect(jsonEncode(req).contains('only-this-question'), i == 2);
      expect(input, hasLength(i * 2 + 1 + (i == 2 ? 1 : 0)));
      if (i == 2) {
        expect(input.last['content'], contains('only-this-question'));
        expect(input[1]['content'], isNot(contains('only-this-question')));
      }
      for (final name in ['chapter-alpha', 'chapter-beta']) {
        expect('text-$name'.allMatches(jsonEncode(req)),
            hasLength(chapter == name ? 1 : 0));
      }
      if (chapter != null) {
        expect(input[1]['content'], contains('text-$chapter'));
        expect(input[1]['content'], contains('标出的选文'));
        expect('quote-$i'.allMatches(jsonEncode(req)), hasLength(1));
      }
      if (i > 1) {
        // Compare the entire request through the previous question, even
        // after changing the chapter or removing a one-time separate quote.
        final last = calls[i - 2]['input'] as List;
        expect(input.skip(2).take(i * 2 - 3), last.skip(2).take(i * 2 - 3));
        if (![3, 4, 6, 7].contains(i)) {
          expect(input.take(last.length), last);
        }
      }
      final committed = await snapshot();
      expect(jsonEncode(committed), isNot(contains('text-chapter-')));
      final usage = (committed['messages'] as List).last['usage'];
      expect(usage['inputTokens'], 10000 + i * 100);
      expect(usage['requestCount'], 1);
      expect(
          usage['cacheReadTokens'],
          i % 5 == 0
              ? null
              : i == 1
                  ? 0
                  : 9000);
      expect(usage['requests'].single['cacheReadTokens'],
          usage['cacheReadTokens']);
      print(
          'fixture round $i · reported ${usage['cacheReadTokens'] ?? 'unknown'}/${usage['inputTokens']}');
    }
    Future<void> thought(int i, String cfi) async {
      final op = 'thought-operation-${i.toString().padLeft(6, '0')}';
      final text = '@ai thought $i';
      await send('books/${Uri.encodeComponent(book)}/notes', op: op, data: {
        'type': 'thought',
        'content': 'shared passage',
        'readerNote': text,
        'cfi': cfi,
      });
      await send('ai/chat/stream', data: {
        'thought': {'operationId': op, 'cfi': cfi},
        'scope': 'thought',
        'bookKey': book,
        'messages': [
          {'role': 'user', 'content': text}
        ]
      });
    }

    for (var i = 1; i <= 12; i++) {
      await thought(i, 'location-a');
      expect(calls, hasLength(12 + i));
      expect(calls.last['prompt_cache_key'], isNotNull);
      expect(calls.last['prompt_cache_key'], calls[12]['prompt_cache_key']);
      expect(calls.last['prompt_cache_key'],
          isNot(calls.first['prompt_cache_key']));
      if (i > 1) expect(jsonEncode(calls.last), contains('reply-${11 + i}'));
    }
    await thought(13, 'location-b');
    expect(
        calls.last['prompt_cache_key'], isNot(calls[12]['prompt_cache_key']));
    expect(jsonEncode(calls.last), isNot(contains('reply-13')));
    await send('ai/chat/stream', data: {
      'sessionId': 'different',
      'messages': [
        {'role': 'user', 'content': 'other'}
      ]
    });
    expect(
        calls.last['prompt_cache_key'], isNot(calls.first['prompt_cache_key']));
    await send('ai/chat/stream', data: {
      'messages': [
        {'role': 'user', 'content': 'ephemeral'}
      ]
    });
    expect(calls.last.containsKey('prompt_cache_key'), false);
    expect(app.fts.getStatus()['pendingBooks'], 1);
    expect(app.fts.building, false);
  });
}
