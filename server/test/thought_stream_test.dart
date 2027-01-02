import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/conversation_codec.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

typedef _Map = Map<String, dynamic>;

class _Reply {
  _Reply(Response response) {
    response
        .read()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (line.startsWith('event: ')) event = line.substring(7);
        if (!line.startsWith('data: ')) return;
        final data = jsonDecode(line.substring(6)) as _Map;
        events.add((event, data));
        if (event == 'started') started.complete(data['requestId']);
        if (event == 'delta' && !first.isCompleted)
          first.complete(data['text']);
      },
      onDone: done.complete,
      onError: done.completeError,
    );
  }
  var event = '';
  final started = Completer<String>();
  final first = Completer<String>();
  final done = Completer<void>();
  final events = <(String, _Map)>[];
  List<_Map> packets(String name) => [
        for (final e in events)
          if (e.$1 == name) e.$2
      ];
  Future<void> finish() => done.future.timeout(const Duration(seconds: 5));
}

String _data(_Map delta, [String? reason]) => 'data: ${jsonEncode({
          'choices': [
            {'index': 0, 'delta': delta, 'finish_reason': reason}
          ]
        })}\n\n';
String _text(String text) => _data({'content': text});
String _search(int i, _Map arguments, {String tool = 'search_notes'}) =>
    _data({
      'tool_calls': [
        {
          'index': 0,
          'id': 'private-call-$i',
          'type': 'function',
          'function': {'name': tool, 'arguments': jsonEncode(arguments)}
        }
      ]
    }, 'tool_calls') +
    _end;
const _end = 'data: [DONE]\n\n';

void main() {
  test('private blocks and attribute fragments stay hidden across every split',
      () {
    const raw = '明<THINK>保密<think>内部</think>仍保密</THINK>白'
        '<tool-step name="a>保密" status="ok"/>了'
        '<think-block text=\'保密\'/>。<followups>不可见</followups>下一句。';
    for (var i = 0; i <= raw.length; i++) {
      final stream = PublicChatDeltas();
      expect(stream.add(raw.substring(0, i)) + stream.add(raw.substring(i)),
          '明白了。下一句。',
          reason: 'cut $i');
    }
    final stream = PublicChatDeltas();
    expect('x < 3 and <b>OK</b> <thi'.split('').map(stream.add).join(),
        'x < 3 and <b>OK</b> ');
    expect(stream.add('nk>保密</thi'), '');
    expect(stream.add('nk>公开<tool-step name="保密'), '公开');
    expect(stream.add('"/>续文<think>未结束'), '续文');
  });

  late Directory dir;
  late AnxCloudApp app;
  late Handler handler;
  late HttpServer upstream;
  late Map<String, String> headers;
  late String book, path, sha;
  late List<_Map> calls;
  late Completer<void> release;
  late FutureOr<void> Function(HttpResponse, int) respond;

  Future<Response> send(String method, String path,
          {Object? body, Map<String, String> extra = const {}}) async =>
      handler(Request(method, Uri.parse('http://localhost/api/$path'),
          headers: {...headers, ...extra},
          body: body == null ? null : jsonEncode(body)));
  Future<_Map> json(String method, String path,
      {Object? body,
      Map<String, String> extra = const {},
      int status = 200}) async {
    final res = await send(method, path, body: body, extra: extra);
    final raw = await res.readAsString();
    expect(res.statusCode, status, reason: raw);
    return jsonDecode(raw) as _Map;
  }

  const op = 'synthetic-thought-0001';
  const question = '@AI 两段如何理解？';
  Future<_Map> post([String id = op]) => json('POST', path,
      body: {
        'fileSha256': sha,
        'type': 'thought',
        'content': '楼内书摘',
        'cfi': 'anchor',
        'readerNote': question,
      },
      extra: {'x-anx-operation': id},
      status: 201);
  _Map prompt({bool tools = false, String operation = op}) => {
        'thought': {'operationId': operation, 'cfi': 'anchor'},
        'scope': 'thought',
        'bookKey': book,
        'fileSha256': sha,
        'searchNotes': tools,
        'messages': [
          {'role': 'user', 'content': question}
        ]
      };
  Future<_Reply> begin(
      {bool tools = false,
      String operation = op,
      _Map extra = const {}}) async {
    final res = await send('POST', 'ai/chat/stream',
        body: {...prompt(tools: tools, operation: operation), ...extra});
    if (res.statusCode != 200) fail(await res.readAsString());
    return _Reply(res);
  }

  Future<List> answers() async => [
        for (final n in (await json('GET', path))['notes'])
          if (n['isAiThought'] == true) n
      ];
  Future<void> hold(HttpResponse res, int i) async {
    res.write(_text('可见部分') + _text('<thi') + _text('nk>未公开'));
    await res.flush();
    await release.future;
    res.write(_text('</think>最后一包') + _end);
  }

  group('local model and cloud', () {
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('reader-thought-stream-');
      app = AnxCloudApp(dataDir: dir.path);
      handler = app.buildHandler();
      upstream = await HttpServer.bind('127.0.0.1', 0);
      release = Completer<void>();
      calls = [];
      respond = hold;
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await upstream.close(force: true);
        await app.close();
        await dir.delete(recursive: true);
      });
      final token = await app.auth
          .issueDeviceToken(deviceName: 'fixture', platform: 'web');
      headers = {
        'authorization': 'Bearer ${token.token}',
        'content-type': 'application/json',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
      };
      upstream.listen((req) async {
        calls.add(jsonDecode(await utf8.decoder.bind(req).join()));
        final res = req.response;
        res.bufferOutput = false;
        res.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        try {
          await respond(res, calls.length);
          await res.close();
        } on SocketException {
          // Explicit stop cancels the caller's upstream socket.
        }
      });
      await json('PUT', 'services/config', body: {
        'ai': {
          'activeProviderId': 'local',
          'providers': [
            {
              'id': 'local',
              'name': 'Fixture',
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${upstream.port}/v1',
              'model': 'synthetic'
            }
          ]
        }
      });
      final uploaded = await handler(Request(
          'POST', Uri.parse('http://localhost/api/books/import'),
          headers: {...headers, 'x-filename': 'sample.txt'},
          body: utf8.encode('第一章 合成文本\n水面上只有一叶船。')));
      expect(uploaded.statusCode, 201);
      book = jsonDecode(await uploaded.readAsString())['bookKey'];
      path = 'books/${Uri.encodeComponent(book)}/notes';
      sha = app.db.getBook(book)!.fileSha256!;
    });

    Future<void> useBrowser() async {
      final session = await app.auth
          .createWebSession(deviceName: 'browser', userAgent: 'test');
      headers = {
        for (final key in ['content-type', 'x-anx-library', 'x-anx-generation'])
          key: headers[key]!,
        'cookie': app.auth
            .buildSetCookieHeader(session.sessionToken, isHttps: false)
            .split(';')
            .first,
        'x-anx-device': session.deviceId,
        'x-anx-client': 'web',
      };
    }

    const firstPost = '12345678901234567890123456789012';
    const floorId = 'c0ffee77123456789012345678901234';
    _Map atomicThought([String id = firstPost]) => {
          'submissionId': id,
          'thoughtWrite': {
            'type': 'thought',
            'fileSha256': sha,
            'cfi': 'anchor',
            'content': '楼内书摘',
            'readerNote': question,
            'clientThoughtId': floorId,
          }
        };
    Future<List> receipts() async => (await json('GET',
            'ai/turns?bookKey=${Uri.encodeQueryComponent(book)}&cfi=anchor'))[
        'turns'];

    test('ordinary messages and a bare mention cannot start the model', () async {
      for (final text in ['普通消息', 'name@ai.com', '@airport', '@AI']) {
        final write = atomicThought();
        write['thoughtWrite']['readerNote'] = text;
        final body = prompt();
        body['messages'].last['content'] = text;
        await json('POST', 'ai/chat/stream',
            body: {...body, ...write}, status: 409);
        expect((await json('GET', path))['notes'], isEmpty);
        expect(await receipts(), isEmpty);
      }
      expect(calls, isEmpty);
    });

    test('an invitation preserves the original sequence of tied legacy messages', () async {
      respond = (res, i) => res.write(_text('后续回答') + _end);
      for (final (key, type) in [
        ('z-question', 'thought:v1:me:q'),
        ('b-answer', 'thought:v1:ai:a:q'),
        ('a-more', 'thought:v1:user:m:a'),
      ]) {
        await json('POST', path, status: 201, body: {
          'noteKey': key, 'type': type, 'cfi': 'anchor',
          'content': '楼内书摘', 'readerNote': key,
        });
      }
      app.db.db.execute(
          "UPDATE notes SET create_time_iso='2025-03-02' WHERE book_key=?", [book]);
      final result = await begin(extra: atomicThought());
      await result.finish();
      final payload = calls.single['messages'].last['content'] as String;
      final history = jsonDecode(payload.split('\n\n').first)['此前消息（按时间顺序）'];
      expect(history.map((m) => m['content']), ['z-question', 'b-answer', 'a-more']);
    });

    test('a fresh invitation includes exactly one passage and every live message in order', () async {
      respond = (res, i) => res.write(_text('平级的新消息') + _end);
      Future<_Map> add(String text, {String? parent, bool ai = false, String cfi = 'anchor'}) =>
          json('POST', path, status: 201, body: {
            'type': 'thought', 'content': '楼内书摘', 'cfi': cfi,
            'readerNote': text, 'isAi': ai, if (parent != null) 'replyTo': parent,
          });
      final first = await add('旧问题');
      await add('独立消息');
      final answer = await add('旧回答', ai: true, parent: first['thoughtId']);
      await add('旧跟帖', parent: answer['thoughtId']);
      await add('别处的问题', cfi: 'other');
      await json('PUT', 'notes/${first['noteKey']}', body: {'readerNote': '手改问题'});
      await json('DELETE', 'notes/${answer['noteKey']}');
      await add('独立消息');
      await add('有效回答', ai: true);
      expect(calls, isEmpty);
      final result = await begin(extra: atomicThought());
      await result.finish();
      final messages = calls.single['messages'] as List;
      final payload = messages.last['content'] as String;
      expect('楼内书摘'.allMatches(payload), hasLength(1));
      expect(question.allMatches(payload), hasLength(1));
      expect(payload, isNot(anyOf(contains('旧回答'), contains('旧问题'), contains('别处的问题'), contains('replyTo'), contains('楼层'))));
      final body = jsonDecode(payload.split('\n\n').first);
      expect(body['此前消息（按时间顺序）'], [
        {'author':'读者', 'content':'手改问题'},
        {'author':'读者', 'content':'独立消息'},
        {'author':'读者', 'content':'旧跟帖'},
        {'author':'读者', 'content':'独立消息'},
        {'author':'AI', 'content':'有效回答'},
      ]);
      expect(body['我的问题'], question);
    });

    test(
        'a rejected @AI reservation leaves neither a phantom floor nor a receipt',
        () async {
      final write = atomicThought();
      write['thoughtWrite']['readerNote'] = '另一个问题';
      await json('POST', 'ai/chat/stream',
          body: {...prompt(), ...write}, status: 409);
      expect((await json('GET', path))['notes'], isEmpty);
      expect(await receipts(), isEmpty);
      expect(
          app.db.db.select(
              'SELECT * FROM web_note_receipts WHERE operation_id=?', [op]),
          isEmpty);
      expect(calls, isEmpty);
    });

    test(
        'a durable @AI attempt survives failure and retries the same floor once',
        () async {
      respond = (res, i) {
        if (i == 1) {
          res.statusCode = 503;
          res.write('private-upstream-body');
        } else {
          res.write(_text('恢复成功') + _end);
        }
      };
      final first = await begin(extra: atomicThought());
      await first.finish();
      expect(
          first.packets('started').single['thoughtNote']['thoughtId'], floorId);
      expect(first.packets('error').single['code'], 'model_5xx');
      final failed = (await receipts()).single;
      expect(failed['status'], 'failed');
      expect(failed['operationId'], op);
      expect(failed['thoughtId'], floorId);
      expect(jsonEncode(failed), isNot(contains('private-upstream-body')));
      final duplicate = await begin(extra: atomicThought());
      await duplicate.finish();
      expect(duplicate.packets('started').single['requestId'],
          failed['requestId']);
      expect(calls, hasLength(1));
      final retry =
          await begin(extra: {'submissionId': 'another-thought-attempt'});
      await retry.finish();
      expect((await receipts()).first['status'], 'done');
      expect((await answers()).single['replyTo'], floorId);
      expect((await json('GET', path))['notes'], hasLength(2));
      await json('POST', 'ai/chat/stream',
          body: {...prompt(), 'submissionId': 'no-duplicate-answer'},
          status: 409);
      expect(calls, hasLength(2));
    });

    test(
        'a stopped @AI reply retains visible text and the next reply preserves that floor',
        () async {
      final original = await begin(extra: atomicThought());
      expect(await original.first.future.timeout(const Duration(seconds: 3)),
          '可见部分');
      final running = (await receipts()).single;
      expect(running['text'], '可见部分');
      expect(running['canStop'], true);
      expect(jsonEncode(running), isNot(contains('未公开')));
      await json('POST', 'ai/chat/stream',
          body: {...prompt(), 'submissionId': 'no-simultaneous-answer'},
          status: 409);
      await json('POST', 'ai/chat/stop',
          body: {'requestId': running['requestId']});
      await original.finish();
      release.complete();
      expect((await receipts()).single['status'], 'stopped');
      expect((await answers()).single['interruption'], 'stopped');
      respond = (res, i) => res.write(_text('完整回答') + _end);
      final again =
          await begin(extra: {'submissionId': 'thought-again-attempt'});
      await again.finish();
      final replies = await answers();
      expect(replies, hasLength(2));
      expect(replies.map((n) => n['readerNote']),
          unorderedEquals(['可见部分', '完整回答']));
      expect(replies.every((n) => n['replyTo'] == floorId), true);
      expect(jsonEncode(calls.last), isNot(contains('可见部分')));
      expect((await receipts()).first['status'], 'done');
      expect(calls, hasLength(2));
    });

    for (final ending in ['done', 'empty', 'error', 'stopped']) {
      test('tool progress is distinct from the @AI answer through $ending',
          () async {
        const firstProgress = '我先看看旁注。';
        const secondProgress = '我再核对一处。';
        final waiting = Completer<void>();
        respond = (res, i) async {
          if (i == 1) {
            res.write(_text('$firstProgress<think>第一步保密</think>') +
                _search(i, {'query': '旁注'}));
          } else if (i == 2) {
            res.write(_text(secondProgress) +
                _text('<think>第二步保密') +
                _search(i, {'kind': 'invalid'}));
          } else if (i == 3) {
            switch (ending) {
              case 'empty':
                res.write(_text('<think>最后保密</think>') + _end);
              case 'error':
                res.statusCode = 503;
                res.write('private-upstream-body');
              case 'stopped':
                waiting.complete();
                await release.future;
                res.write(_text('未送达') + _end);
              case 'done':
                res.write(_text('最终解读') + _end);
            }
          } else {
            res.write(_text('重试成功') + _end);
          }
        };
        final first = await begin(tools: true, extra: atomicThought());
        if (ending == 'stopped') {
          await waiting.future.timeout(const Duration(seconds: 5));
          final live = (await receipts()).single;
          expect(live['status'], 'running');
          expect(live['text'] ?? '', isEmpty);
          expect(live['toolSteps'], hasLength(4));
          await json('POST', 'ai/chat/stop',
              body: {'requestId': await first.started.future});
        }
        await first.finish();
        if (!release.isCompleted) release.complete();
        expect(calls, hasLength(3));
        expect(
            calls.map((m) => m['tools']), everyElement(calls.first['tools']));
        final timeline = first.packets('toolSteps').last['steps'] as List;
        expect(timeline.map((s) => s['name']), [
          'assistant_progress',
          'search_notes',
          'assistant_progress',
          'search_notes'
        ]);
        expect(timeline.first['text'], firstProgress);
        expect(timeline[2]['text'], secondProgress);
        expect(timeline.last['code'], 'tool_input');
        expect(first.events.toString(), isNot(contains('保密')));
        expect(
            first.events.toString(), isNot(contains('private-upstream-body')));
        final record = (await receipts()).single;
        final status = switch (ending) {
          'empty' || 'error' => 'failed',
          _ => ending,
        };
        expect(record['status'], status, reason: first.events.toString());
        if (ending == 'done') {
          final reply = (await answers()).single;
          expect(reply['readerNote'], '最终解读');
          expect(reply['toolSteps'], timeline);
          expect(first.packets('done').single['text'], '最终解读');
          expect(app.db.listNotes(query: firstProgress), isEmpty);
          return;
        }
        expect(first.packets('done'), isEmpty);
        expect(record['toolSteps'], timeline);
        expect(record['text'] ?? '', isEmpty);
        expect(record['messageId'], isNull);
        expect(await answers(), isEmpty);
        if (ending == 'stopped') {
          expect(first.packets('stopped').single['text'], '');
        } else {
          final code = ending == 'empty' ? 'model_empty' : 'model_5xx';
          expect(record['error']['code'], code);
          expect(first.packets('error').single['code'], code);
        }
        final retry = await begin(
            tools: true,
            extra: {'submissionId': 'retry-the-same-thought-$ending'});
        await retry.finish();
        expect(retry.packets('done'), hasLength(1));
        expect(calls, hasLength(4));
        expect((await answers()).single['readerNote'], '重试成功');
        expect((await answers()).single['replyTo'], floorId);
        expect((await json('GET', path))['notes'], hasLength(2));
        expect(jsonEncode(calls.last), isNot(contains(firstProgress)));
        expect((await receipts()).map((r) => r['status']), ['done', status]);
      });
    }

    test(
        'legacy completed @AI text stays intact and needs explicit consent for another answer',
        () async {
      respond = (res, i) => res.write(_text(i == 1 ? '旧回复' : '新的回复') + _end);
      final original = await begin(extra: atomicThought());
      await original.finish();
      final old = (await answers()).single;
      const fallback = '模型没有返回回复正文。工具执行失败，请稍后重试。\n'
          '已完成 0 项，失败 1 项，跳过 0 项。';
      app.db.db.execute(
          'UPDATE notes SET reader_note=?, ai_reply_json=? WHERE note_key=?', [
        fallback,
        jsonEncode({
          'toolSteps': [
            {'name': 'search_notes', 'status': 'failed', 'code': 'tool_failed'}
          ]
        }),
        old['noteKey'],
      ]);
      final previous = (await answers()).single;
      expect(previous['readerNote'], fallback);
      expect(previous['interruption'], isNull);
      _Map again(String prior) => {
            'thought': {
              'operationId': op,
              'cfi': 'anchor',
              'askAgainOf': prior,
            },
          };
      for (final fields in [<String, dynamic>{}, again('another-submission')]) {
        await json('POST', 'ai/chat/stream', status: 409, body: {
          ...prompt(),
          ...fields,
          'submissionId': 'ordinary-or-stale-retry',
        });
      }
      expect(calls, hasLength(1));
      const newId = 'retry-an-older-empty-reply';
      final request = {...again(firstPost), 'submissionId': newId};
      final retry = await begin(extra: request);
      await retry.finish();
      expect(retry.packets('done'), hasLength(1),
          reason: retry.events.toString());
      final replay = await begin(extra: request);
      await replay.finish();
      for (final prior in [firstPost, newId]) {
        await json('POST', 'ai/chat/stream', status: 409, body: {
          ...prompt(),
          ...again(prior),
          'submissionId': 'stale-or-already-answered',
        });
      }
      final updated = await answers();
      expect(updated.singleWhere((n) => n['noteKey'] == previous['noteKey']),
          previous);
      expect(updated.map((n) => n['readerNote']),
          unorderedEquals([fallback, '新的回复']));
      expect(updated.every((n) => n['replyTo'] == floorId), isTrue);
      expect(jsonEncode(calls.last), isNot(contains('模型没有返回回复正文')));
      expect(calls, hasLength(2));
      await json('POST', 'ai/chat/stream',
          body: {...prompt(), 'submissionId': 'already-answered-again'},
          status: 409);
      expect(calls, hasLength(2));
    });

    test('an unsuccessful manual ask can be repeated after fresh consent',
        () async {
      respond = (res, i) {
        if (i == 1) return res.write(_search(i, {'kind': 'invalid'}));
        if (i == 3) {
          res.statusCode = 401;
          return;
        }
        res.write(_text(i == 2 ? '完整的原回复' : '后来成功的回复') + _end);
      };
      final first = await begin(tools: true, extra: atomicThought());
      await first.finish();
      final original = (await answers()).single;
      expect(original['toolSteps'].single['code'], 'tool_input');
      expect(original['interruption'], isNull);
      _Map ask(String id, String previous) => {
            'submissionId': id,
            'thought': {
              'operationId': op,
              'cfi': 'anchor',
              'askAgainOf': previous,
            },
          };
      const failedId = 'failed-ask-again';
      final failed = await begin(extra: ask(failedId, firstPost));
      await failed.finish();
      expect((await receipts()).first['status'], 'failed');
      expect(await answers(), [original]);
      const nextId = 'fresh-ask-again-2';
      await json('POST', 'ai/chat/stream', status: 409, body: {
        ...prompt(),
        ...ask(nextId, firstPost),
      });
      expect(calls, hasLength(3));
      final retry = await begin(extra: ask(nextId, failedId));
      await retry.finish();
      final saved = await answers();
      expect(saved, hasLength(2));
      expect(saved.singleWhere((n) => n['noteKey'] == original['noteKey']),
          original);
      expect(saved.any((n) => n['readerNote'] == '后来成功的回复'), isTrue);
      expect((await receipts()).map((r) => r['status']),
          ['done', 'failed', 'done']);
      expect(calls, hasLength(4));
    });

    test('invalid input does not offer a futile replay', () async {
      respond = (res, i) {
        if (i == 1) return res.write(_search(i, {'kind': 'invalid'}));
        res.write(_text('检查参数') + _end);
      };
      final first = await begin(tools: true, extra: atomicThought());
      await first.finish();
      final receipt = (await receipts()).single;
      expect(receipt['status'], 'done');
      expect(receipt['canRetryReadOnly'], false);
      expect(receipt['toolSteps'].single['code'], 'tool_input');
      await json('POST', 'ai/chat/stream', status: 409, body: {
        ...prompt(tools: true),
        'submissionId': 'no-malformed-retries',
        'retryReadOnlyOf': firstPost,
      });
      expect(calls, hasLength(2));
    });

    test(
        'read-only @AI retry reruns the original worker query, keeps both answers and disables proposals',
        () async {
      const agent = '["worker","lookup"]';
      final endpoint = 'http://127.0.0.1:${upstream.port}/v1';
      await json('PUT', 'services/config', body: {
        'ai': {
          'activeProviderId': 'local',
          'taskDefaults': {
            'bookAgent': {'id': 'worker', 'model': 'lookup'}
          },
          'providers': [
            for (final id in ['local', 'worker'])
              {
                'id': id,
                'name': id,
                'protocol': 'openai',
                'baseUrl': endpoint,
                'model': id == 'local' ? 'synthetic' : 'lookup'
              }
          ]
        }
      });
      await app.fts.reindexLibrary();
      await useBrowser();
      final prefs = {
        'searchBook': true,
        'bookDefault': true,
        'bookAgent': agent,
        'bookTarget': jsonEncode([endpoint, 'openai']),
      };
      respond = (res, i) {
        if (i == 1)
          return res.write(_search(i, {'query': '水面'}, tool: 'search_book'));
        if (i == 2) {
          res.statusCode = 503;
          return res.write('internal detail');
        }
        if (i == 4) return res.write(_text('{"select":[1]}') + _end);
        res.write(_text('第 $i 次') + _end);
      };
      final first =
          await begin(tools: true, extra: {...prefs, ...atomicThought()});
      await first.finish();
      final receipt = (await receipts()).single;
      expect(receipt['status'], 'done', reason: first.events.toString());
      expect(receipt['canRetryReadOnly'], true, reason: receipt.toString());
      expect(receipt['toolSteps'].single['name'], 'search_book');
      expect(receipt['toolSteps'].single['code'], 'agent_5xx');
      await json('POST', 'ai/chat/stream', status: 409, body: {
        ...prompt(),
        'thought': {
          'operationId': op,
          'cfi': 'anchor',
          'askAgainOf': firstPost
        },
        'submissionId': 'do-not-duplicate-recheck',
      });
      final draftKey = 'draft.${jsonEncode([
            'annotation',
            book,
            sha,
            'thought',
            'anchor',
            ''
          ])}';
      final draft = jsonEncode(
          {'text': '@AI 下一条未发出的草稿', 'quote': '下一条未发出的原文', 'chapter': '下一章'});
      const defaults = 'tool-defaults-v1';
      const disabled = '{"thought_search_notes":true,"search_book":false}';
      const enabled = '{"thought_search_notes":true}';
      await json('PATCH', 'web/state', body: {
        'updates': [
          {'key': draftKey, 'previous': null, 'value': draft},
          {'key': defaults, 'previous': null, 'value': disabled}
        ]
      });
      // Replaying the original query must neither consume a new draft nor
      // borrow its permission to search notes. A library ban still wins.
      await json('POST', 'ai/chat/stream', status: 409, body: {
        ...prompt(),
        ...prefs,
        'submissionId': 'must-not-consume-a-thought-draft',
        'retryReadOnlyOf': firstPost,
        'submittedDraft': {'key': draftKey, 'previous': draft}
      });
      final blocked = await begin(extra: {
        ...prefs,
        'submissionId': 'requery-ban-is-still-in-force',
        'retryReadOnlyOf': firstPost
      });
      await blocked.finish();
      expect(blocked.packets('error').single['code'], 'permission_changed');
      await json('PATCH', 'web/state', body: {
        'updates': [
          {'key': defaults, 'previous': disabled, 'value': enabled},
        ]
      });
      final ungranted = await begin(tools: true, extra: {
        'submissionId': 'draft-grants-cannot-authorize-an-old-query',
        'retryReadOnlyOf': firstPost,
      });
      await ungranted.finish();
      expect(ungranted.packets('error').single['code'], 'tool_access_changed');
      expect(calls, hasLength(3));
      final again = await begin(extra: {
        ...prefs,
        'submissionId': 'requery-only-the-failed-book',
        'retryReadOnlyOf': firstPost,
        'useSkills': true,
      });
      await again.finish();
      expect(again.packets('done'), hasLength(1),
          reason: again.events.toString());
      expect(calls.map((m) => m['model']),
          ['synthetic', 'lookup', 'synthetic', 'lookup', 'synthetic']);
      expect(jsonEncode(calls[3]['messages']), contains('水面'));
      expect(calls.last['tools'], isNull);
      expect(jsonEncode(calls.skip(3).toList()),
          isNot(anyOf(contains('下一条未发出'), contains('第 3 次'))));
      final cloud = (await json('GET', 'web/state'))['entries'];
      expect(cloud[draftKey], draft);
      expect(cloud[defaults], enabled);
      expect((await receipts()).first['canRetryReadOnly'], false);
      expect(await answers(), hasLength(2));
    });

    test(
        'changing an @AI question drops its stale receipt and cannot insert an old answer',
        () async {
      final original = await begin(extra: atomicThought());
      await original.first.future.timeout(const Duration(seconds: 3));
      final parent = original.packets('started').single['thoughtNote'];
      await json('PUT', 'notes/${Uri.encodeComponent(parent['noteKey'])}',
          extra: {'x-anx-base-seq': '${parent['serverSeq']}'},
          body: {'readerNote': '已改', 'branch': {}});
      release.complete();
      await original.finish();
      expect(original.packets('error').single['message'], contains('想法已变动'));
      expect(await receipts(), isEmpty);
      expect(await answers(), isEmpty);
    });

    Future<void> enableMemory() async {
      await json('POST', 'reading-data/memories/change', body: {
        'writes': [
          {
            'id': '2',
            'data': {'text': 'thought-memory', 'tags': []}
          }
        ]
      });
      await useBrowser();
      await json('PATCH', 'web/state', body: {
        'updates': [
          {
            'key': 'auto-memory-v1',
            'value': '{"enabled":true,"attachAll":true}',
            'previous': null
          }
        ]
      });
    }

    test(
        'thought memory follows global opt-in and persists only count on reply',
        () async {
      await enableMemory();
      await post();
      respond = (res, i) => res.write(_text('答复') + _end);
      final stream = await begin(extra: {'memoryEnabled': true});
      await stream.finish();
      expect(calls, hasLength(1));
      final input = calls.single['messages'] as List;
      expect(input.first['role'], 'system');
      expect(input.first['content'], isNot(contains('thought-memory')));
      expect(input[1]['role'], 'user');
      expect(input[1]['content'], contains('thought-memory'));
      expect(input.last['content'], contains(question));
      expect(calls.single.containsKey('tools'), false);
      final answer = (await answers()).single;
      expect(stream.packets('done').single['thoughtReply'], answer);
      expect(answer['memoryCount'], 1);
      expect(jsonEncode(answer), isNot(contains('thought-memory')));
      expect(app.db.getNote(answer['noteKey'])!.record.toJson(),
          isNot(contains('memoryCount')));
    });

    test('a stale @AI request cannot bypass the global switch', () async {
      await enableMemory();
      await post();
      await json('PATCH', 'web/state', body: {
        'updates': [
          {
            'key': 'auto-memory-v1',
            'previous': '{"enabled":true,"attachAll":true}',
            'value': '{"enabled":false,"attachAll":true,"scope":"global"}'
          }
        ]
      });
      final result = await json('POST', 'ai/chat/stream',
          body: {...prompt(), 'memoryEnabled': true}, status: 409);
      expect(result['error'], 'memory_changed');
      expect(calls, isEmpty);
      respond = (res, i) => res.write(_text('答复') + _end);
      final stream = await begin();
      await stream.finish();
      expect(jsonEncode(calls.single), isNot(contains('thought-memory')));
      expect(stream.packets('done').single.containsKey('memoryCount'), false);
      expect((await answers()).single.containsKey('memoryCount'), false);
    });

    test('revocation between model calls prevents resending private material',
        () async {
      await enableMemory();
      await post();
      respond = (res, i) async {
        if (i == 1) {
          await json('PATCH', 'web/state', body: {
            'updates': [
              {
                'key': 'personal-memory-v1.2',
                'value': '{"paused":true}',
                'previous': null
              }
            ]
          });
          res.write(_search(i, {'query': '旁注'}));
        } else {
          res.write(_text('should not run') + _end);
        }
      };
      final stream = await begin(tools: true, extra: {'memoryEnabled': true});
      await stream.finish();
      expect(calls, hasLength(1));
      expect(stream.packets('error').single['message'], contains('记忆'));
      expect(await answers(), isEmpty);
    });

    for (final tools in [false, true]) {
      test(
          'delta precedes last upstream packet, no actual tool use, enabled=$tools',
          () async {
        final parent = await post();
        respond = (res, i) async {
          res.write(_text('<thi') + _text('nk>保密</thi') + _text('nk>首包'));
          await res.flush();
          await release.future;
          res.write(_text('尾包') + _end);
        };
        final stream = await begin(tools: tools);
        expect(await stream.first.future.timeout(const Duration(seconds: 5)),
            '首包');
        expect(stream.done.isCompleted, false);
        expect(await answers(), isEmpty);
        expect(calls.single['stream'], true);
        expect(calls.single.containsKey('tools'), tools);
        release.complete();
        await stream.finish();
        expect(stream.packets('toolSteps'), isEmpty);
        final data = stream.packets('done').single;
        final answer = (await answers()).single;
        expect(data['thoughtReply'], answer);
        expect(answer['replyTo'], parent['thoughtId']);
        expect(answer['readerNote'], '首包尾包');
        expect(answer['toolSteps'], isNull);
        expect(answer['interruption'], isNull);
        expect(stream.events.toString(), isNot(contains('保密')));
      });
    }

    test(
        'sequential lookups persist in order outside answer, search, prompt and sync record',
        () async {
      await post();
      await json('POST', path,
          body: {
            'type': 'highlight',
            'cfi': 'other',
            'chapter': '第二章',
            'readerNote': '旁注样本甲',
            'content': '另一处书摘',
          },
          status: 201);
      respond = (res, i) async {
        if (i <= 2) {
          res.write(_search(i, {'query': i == 1 ? '旁注' : '未返回词'}));
        } else if (i == 3) {
          await hold(res, i);
        } else {
          res.write(_text('另一条回答') + _end);
        }
      };
      final stream = await begin(tools: true);
      expect(await stream.first.future.timeout(const Duration(seconds: 5)),
          '可见部分');
      final snapshots = stream.packets('toolSteps');
      expect(snapshots.map((s) => s['steps'].last['status']),
          ['pending', 'success', 'pending', 'success']);
      final steps = snapshots.last['steps'] as List;
      expect(steps, hasLength(2));
      expect(steps.first['details'].single['excerpt'], contains('旁注样本甲'));
      expect(steps.last['returned'], 0);
      expect(calls.every((m) => m['stream'] == true), true);
      expect(calls, hasLength(3));
      await json('POST', 'ai/chat/stop',
          body: {'requestId': await stream.started.future});
      await stream.finish();
      release.complete();
      final data = stream.packets('stopped').single;
      final answer = (await answers()).single;
      expect(answer, data['thoughtReply']);
      expect(answer['readerNote'], '可见部分');
      expect(answer['interruption'], 'stopped');
      expect(answer['toolSteps'], steps);
      expect(
          jsonEncode(answer),
          isNot(anyOf(
              contains('private-call'), contains('未返回词'), contains('未公开'))));
      final row = app.db.getNote(answer['noteKey'])!;
      expect(jsonEncode(row.record.toJson()), isNot(contains('旁注样本甲')));
      expect(app.db.listNotes(query: '旁注样本甲'), hasLength(1));
      await app.close();
      app = AnxCloudApp(dataDir: dir.path);
      handler = app.buildHandler();
      expect((await answers()).single, answer);
      await json('POST', 'ai/chat/stream',
          body: prompt(tools: true), status: 409);
      expect(calls, hasLength(3));
      const next = 'synthetic-thought-0002';
      await post(next);
      final follow = await begin(operation: next);
      await follow.finish();
      expect(follow.packets('done'), hasLength(1));
      expect(jsonEncode(calls.last), contains('可见部分'));
      expect(jsonEncode(calls.last),
          isNot(anyOf(contains('旁注样本甲'), contains('toolSteps'))));
      expect(await answers(), hasLength(2));
    });

    test(
        'an upstream disconnect preserves one public partial reply and duplicate request is refused',
        () async {
      await post();
      respond = (res, i) => res.write(_text('第一句') + _text('<think>秘密'));
      final stream = await begin();
      await stream.finish();
      expect(stream.packets('stopped').single['interruption'], 'interrupted');
      final saved = (await answers()).single;
      expect(saved['interruption'], 'interrupted');
      expect(saved['readerNote'], '第一句');
      expect(stream.events.toString(), isNot(contains('秘密')));
      await json('POST', 'ai/chat/stream', body: prompt(), status: 409);
      expect(calls, hasLength(1));
    });

    test(
        'no public delta means no phantom note, same question can retry with a whole JSON response',
        () async {
      await post();
      respond = (res, i) {
        if (i == 1) {
          res.write(_text('<think>保密'));
        } else {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({
            'choices': [
              {
                'message': {'content': '整段回答'}
              }
            ]
          }));
        }
      };
      final failed = await begin();
      await failed.finish();
      expect(failed.packets('error'), hasLength(1));
      expect(failed.packets('delta'), isEmpty);
      expect(await answers(), isEmpty);
      final retry = await begin();
      await retry.finish();
      expect(retry.packets('delta').single['text'], '整段回答');
      expect((await answers()).single['readerNote'], '整段回答');
      expect(calls, hasLength(2));
    });

    test(
        'unindexed book and failed note lookup have distinct receipts, no invented text',
        () async {
      await post();
      respond = (res, i) {
        if (i == 1) {
          res.write(_search(i, {'query': '水面'}, tool: 'search_book'));
        } else if (i == 2) {
          res.write(_search(i, {'kind': 'invalid'}));
        } else {
          res.write(_text('书内索引和笔记查询均未提供可用证据。') + _end);
        }
      };
      final stream = await begin(tools: true, extra: {'searchBook': true});
      await stream.finish();
      final steps = stream.packets('toolSteps').last['steps'];
      expect(steps.first['indexStatus'], 'missing');
      expect(steps.last['status'], 'failed');
      expect(steps.last['code'], 'tool_input');
      expect(calls, hasLength(3));
      expect(calls.last['messages'].last['content'], contains('tool_input'));
      expect(stream.packets('error'), isEmpty);
      expect(stream.packets('delta').single['text'], contains('未提供可用证据'));
      expect((await answers()).single['readerNote'], contains('未提供可用证据'));
    });

    test(
        'only the initiating device can stop before first public text, no empty note',
        () async {
      await post();
      final hidden = Completer<void>();
      respond = (res, i) async {
        res.write(_text('<think>秘密'));
        await res.flush();
        hidden.complete();
        await release.future;
        res.write(_text('</think>未送达') + _end);
      };
      final run = await begin();
      final id = await run.started.future;
      await hidden.future.timeout(const Duration(seconds: 5));
      final other =
          await app.auth.issueDeviceToken(deviceName: 'peer', platform: 'web');
      await json('POST', 'ai/chat/stop',
          body: {'requestId': id},
          extra: {'authorization': 'Bearer ${other.token}'},
          status: 409);
      expect(run.done.isCompleted, false);
      await json('POST', 'ai/chat/stop', body: {'requestId': id});
      await run.finish();
      expect(run.packets('stopped').single['text'], '');
      expect(run.packets('delta'), isEmpty);
      expect(await answers(), isEmpty);
      expect(calls, hasLength(1));
    });

    test(
        'legacy note rows migrate without revision drift, forged receipts are ignored, edits detach metadata',
        () async {
      final parent = await post();
      final seq = app.db.latestSeq;
      app.db.db.execute('ALTER TABLE notes DROP COLUMN ai_reply_json');
      await app.close();
      app = AnxCloudApp(dataDir: dir.path);
      handler = app.buildHandler();
      expect(app.db.latestSeq, seq);
      expect((await json('GET', path))['notes'].single, parent);
      respond = (res, i) => res.write(_text('可见内容') + _text('<think>秘密'));
      final reply = await begin();
      await reply.finish();
      final answer = (await answers()).single;
      final key = 'notes/${Uri.encodeComponent(answer['noteKey'])}';
      final recolored = await json('PUT', key, body: {'color': '0000FF'});
      expect(recolored['interruption'], 'interrupted');
      final edited = await json('PUT', key, body: {
        'readerNote': '手改内容',
        'branch': {},
        'interruption': 'stopped',
        'toolSteps': [
          {'name': 'calculator', 'status': 'success'}
        ],
      });
      expect(edited['readerNote'], '手改内容');
      expect(edited['interruption'], isNull);
      expect(edited['toolSteps'], isNull);
      expect(app.db.getNote(edited['noteKey'])!.aiReplyJson, isNull);
    });

    test(
        'thought uses the selected default book agent once and keeps details independent of its text',
        () async {
      await enableMemory();
      const agent = '["worker","lookup"]';
      final endpoint = 'http://127.0.0.1:${upstream.port}/v1';
      await json('PUT', 'services/config', body: {
        'ai': {
          'activeProviderId': 'local',
          'taskDefaults': {
            'bookAgent': {'id': 'worker', 'model': 'lookup'}
          },
          'providers': [
            for (final id in ['local', 'worker'])
              {
                'id': id,
                'name': id,
                'protocol': 'openai',
                'baseUrl': endpoint,
                'model': id == 'local' ? 'synthetic' : 'lookup'
              }
          ]
        }
      });
      await app.fts.reindexLibrary();
      await post();
      respond = (res, i) {
        res.write(switch (i) {
          1 => _search(i, {'query': '水面'}, tool: 'search_book'),
          2 => _text('{"select":[1]}') + _end,
          _ => _text('结合这一处正文') + _end,
        });
      };
      final run = await begin(extra: {
        'searchBook': true,
        'bookDefault': true,
        'bookAgent': agent,
        'memoryEnabled': true,
        'bookTarget': jsonEncode([endpoint, 'openai']),
      });
      await run.finish();
      expect(calls.map((m) => m['model']), ['synthetic', 'lookup', 'synthetic'],
          reason: run.events.toString());
      expect(jsonEncode(calls[1]), contains('水面'));
      expect(jsonEncode(calls[1]), isNot(contains('楼内书摘')));
      expect(jsonEncode(calls[1]), isNot(contains('thought-memory')));
      for (final main in [calls.first, calls.last]) {
        expect('thought-memory'.allMatches(jsonEncode(main)), hasLength(1));
      }
      final answer = (await answers()).single;
      expect(answer['readerNote'], '结合这一处正文');
      expect(answer['toolSteps'].single['details'].single['excerpt'],
          contains('水面'));
      expect(run.packets('done').single['thoughtReply'], answer);
    });

    for (final method in ['PUT', 'DELETE']) {
      test('stale $method parent cannot receive a partial or final reply',
          () async {
        final parent = await post();
        final stream = await begin();
        await stream.first.future.timeout(const Duration(seconds: 5));
        await json('POST', 'ai/chat/stream', body: prompt(), status: 409);
        await json(method, 'notes/${Uri.encodeComponent(parent['noteKey'])}',
            extra: {'x-anx-base-seq': '${parent['serverSeq']}'},
            body: {if (method == 'PUT') 'readerNote': '已改', 'branch': {}});
        if (method == 'DELETE') {
          await json('POST', 'ai/chat/stop',
              body: {'requestId': await stream.started.future});
        } else {
          release.complete();
        }
        await stream.finish();
        expect(stream.packets('error').single['message'], contains('想法已变动'));
        expect(await answers(), isEmpty);
        await json('POST', 'ai/chat/stream', body: prompt(), status: 409);
        expect(calls, hasLength(1));
      });
    }
  });
}
