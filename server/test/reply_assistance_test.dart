import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class _Gate {
  final arrived = Completer<void>();
  final released = Completer<void>();
  final sent = Completer<void>();
  void release() {
    if (!released.isCompleted) released.complete();
  }
}

void main() {
  const sid = 'assistance-fixture';
  const first = 'assistance-first-submission';
  const settings = 'turn-assistance-v1';
  const timeout = Duration(seconds: 5);
  const titleModel = '["fixture","naming"]';
  const followModel = '["fixture","suggest"]';
  const caption = '春江夜读';
  const suggestion = '为什么选择这个角度？';
  const answer = '从视角开始理解。';
  const question = '为什么这样读？';
  const passage = '私有选文第一行「引语」\n私有选文末行';
  const mixed = '> 【固定引用】\n> 不要发给辅助模型\n\n「$passage」\n$question';
  const draft = 'draft.["ai","$sid",""]';
  late Directory root;
  late AnxCloudApp app;
  late Handler handle;
  late HttpServer model;
  late Map<String, String> headers;
  late String destination;
  late List<Map> requests;
  late Map<String, String> output;
  final failures = <String, int>{};
  late Map<String, _Gate> holds;
  late List<_Gate> gates;

  Future<Map<String, String>> visit() async {
    final session = await app.auth
        .createWebSession(deviceName: 'browser', userAgent: 'test');
    return {
      'cookie': 'anx_session=${session.sessionToken}',
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  }

  Future<Response> open(String method, String path, [Object? data]) async =>
      handle(Request(method, Uri.parse('http://localhost/api/$path'),
          headers: headers, body: data == null ? null : jsonEncode(data)));
  Future<String> call(String method, String path, [Object? data]) async {
    final response = await open(method, path, data);
    final raw = await response.readAsString();
    expect(response.statusCode, 200, reason: raw);
    return raw;
  }

  Future<Map> json(String method, String path, [Object? data]) async =>
      jsonDecode(await call(method, path, data));
  Future<Map> session() async =>
      (await json('GET', 'ai/sessions'))['sessions'].single;
  Future<Map> receipt([String id = first]) async =>
      (await json('GET', 'ai/turns?submissionId=$id'))['turns'].single;
  Future<Map> state() async => (await json('GET', 'web/state'))['entries'];
  Future<Map> until(
      Future<Map> Function() read, bool Function(Map) ready) async {
    final watch = Stopwatch()..start();
    Map result;
    do {
      result = await read();
      if (ready(result)) return result;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    } while (watch.elapsed < timeout);
    fail('Record did not become ready: $result');
  }

  Future<void> put(String key, Object value) async {
    final previous = (await state())[key];
    await json('PATCH', 'web/state', {
      'updates': [
        {
          'key': key,
          'previous': previous,
          'value': value is String ? value : jsonEncode(value)
        }
      ]
    });
  }

  Future<void> configure({bool title = true, String follow = 'default'}) =>
      put(settings, {
        'title': title ? titleModel : '',
        'titleTarget': title ? destination : '',
        'followUp': follow,
      });
  Map<String, dynamic> options({bool title = true, bool separate = true}) => {
        if (title) ...{
          'expectedTitleModel': titleModel,
          'titleTarget': destination
        },
        if (separate) ...{
          'followUp': followModel,
          'followUpDefault': true,
          'followUpTarget': destination,
          'followUpEffort': 'low',
        },
      };
  Map<String, dynamic> submission({
    String id = first,
    Map? previous,
    String? retry,
    String? book,
    String content = mixed,
    bool inline = false,
    bool title = true,
  }) {
    final q = {'id': 'q-$id', 'role': 'user', 'content': content};
    return {
      'sessionId': sid,
      'submissionId': id,
      'cloudMaintenance': true,
      'sameTurnSuggestions': inline,
      'turnAssistance': options(title: title, separate: !inline),
      if (previous != null) 'revision': previous['revision'],
      if (book != null) ...{
        'bookKey': book,
        'fileSha256': app.db.getBook(book)!.fileSha256,
        'selectedText': passage,
        'selectedCfi': 'epubcfi(/6/2!/4/2:15)',
        'selectedChapter': '合成章节',
      },
      'messages': [q],
      if (retry != null)
        'retryMessageId': retry
      else
        'sessionWrite': {
          ...?previous,
          'id': sid,
          'title': previous?['title'] ?? '原始标题',
          if (book != null) 'bookKey': book,
          'messages': [...?previous?['messages'] as List?, q],
        },
    };
  }

  Future<void> send(Map body, {String event = 'done'}) async {
    final result = await call('POST', 'ai/chat/stream', body).timeout(timeout);
    expect(result, contains('event: $event'), reason: result);
  }

  _Gate hold(String name) {
    final gate = _Gate();
    gates.add(gate);
    return holds[name] = gate;
  }

  int calls(String name) => requests.where((r) => r['model'] == name).length;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reader-assistance-');
    app = AnxCloudApp(dataDir: root.path);
    handle = app.buildHandler();
    model = await HttpServer.bind('127.0.0.1', 0);
    headers = await visit();
    holds = {};
    gates = [];
    requests = [];
    failures.clear();
    output = {
      'reader': answer,
      'naming': jsonEncode({
        'title': caption,
        'tags': ['读法']
      }),
      'suggest': jsonEncode([suggestion]),
    };
    model.listen((req) async {
      final data = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
      requests.add(data);
      final name = data['model'];
      final reply = output[name];
      if (failures[name] case final int status) {
        req.response.statusCode = status;
        if (status == 200) {
          req.response.headers.contentType =
              ContentType('text', 'event-stream');
          req.response.write('event: response.failed\n'
              'data: {"response":{"status":"failed","error":{"message":"synthetic private service diagnostic"}}}\n\n');
        } else {
          req.response.write('synthetic private service diagnostic');
        }
        await req.response.close();
        return;
      }
      final pending = holds.remove(name);
      pending?.arrived.complete();
      if (pending != null) await pending.released.future;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        if (req.uri.path.endsWith('/responses'))
          'output': [
            {
              'type': 'message',
              'role': 'assistant',
              'content': [
                {'type': 'output_text', 'text': reply}
              ]
            }
          ]
        else
          'choices': [
            {
              'message': {'role': 'assistant', 'content': reply}
            }
          ]
      }));
      await req.response.close();
      pending?.sent.complete();
    });
    final url = 'http://127.0.0.1:${model.port}/v1';
    destination = jsonEncode([url, 'openai']);
    await json('PUT', 'services/config', {
      'ai': {
        'activeProviderId': 'fixture',
        'providers': [
          {
            'id': 'fixture',
            'name': 'Mock',
            'apiKey': 'synthetic-only',
            'model': 'reader',
            'models': ['reader', 'naming', 'suggest'],
            'protocol': 'openai',
            'baseUrl': url,
          }
        ],
        'routes': {
          'title': {'id': 'fixture', 'model': 'naming'}
        },
        'taskDefaults': {
          'followUp': {'id': 'fixture', 'model': 'suggest', 'effort': 'low'}
        },
      },
    });
    await configure();
  });
  tearDown(() async {
    for (final gate in gates) {
      gate.release();
    }
    await app.close();
    await model.close(force: true);
    await root.delete(recursive: true);
  });

  for (final mode in [
    'old',
    'new',
    'title',
    'follow',
    'old page',
    'replaced',
    'late'
  ]) {
    test('only an explicit and still-current whole-turn grant expands $mode',
        () async {
      final original = jsonDecode((await state())[settings]) as Map;
      final grant = {
        'titleFullTurn': mode != 'follow',
        'followUpFullTurn': mode != 'title',
      };
      if (mode != 'old' && mode != 'late')
        await put(settings, {...original, ...grant});
      final long = '开头${'问' * 1200}只谈绘画';
      final reply = '说明${'答' * 1700}保留法语术语';
      output['reader'] = '<think>私有推理</think>私有选文甲$reply私有选文乙';
      final main = hold('reader');
      final payload = submission(
          content: '> 【固定引用】\n> 不要发给辅助模型\n\n「私有选文甲」\n「私有选文乙」\n$long');
      if (mode != 'old page') payload['turnAssistance'].addAll(grant);
      final task = send(payload);
      await main.arrived.future.timeout(timeout);
      if (mode == 'replaced') await put(settings, original);
      if (mode == 'late') await put(settings, {...original, ...grant});
      main.release();
      await task;
      await until(receipt, (r) => r['assistance']?['suggestions'] != null);
      await until(session, (s) => s['title'] == caption);
      expect(requests, hasLength(3));
      for (final req in requests.skip(1)) {
        final title = req['model'] == 'naming';
        final full = mode == 'new' || mode == (title ? 'title' : 'follow');
        final data = jsonDecode(req['messages'].last['content']);
        expect(jsonEncode(req), isNot(anyOf(contains('私有'), contains('固定引用'))));
        if (full) {
          expect(data, {'question': long, 'answer': reply});
        } else {
          expect(data['question'].runes.length, title ? 200 : 360);
          expect(data['answer'].runes.length, title ? 240 : 960);
          expect(data['question'], endsWith('只谈绘画'));
          expect(data['answer'], endsWith('保留法语术语'));
        }
      }
    });
  }

  for (final inBook in [false, true]) {
    test(
        '${inBook ? 'book' : 'global'} detached completion is billed once, survives another visit, keeps read state and drafts',
        () async {
      String? book;
      if (inBook) {
        final upload = await handle(Request(
            'POST', Uri.parse('http://localhost/api/books/import'),
            headers: {...headers, 'x-filename': 'sample.txt'},
            body: utf8.encode('第一章 合成文本\n$passage')));
        expect(upload.statusCode, 201);
        book = jsonDecode(await upload.readAsString())['bookKey'];
      }
      final main = hold('reader'),
          title = hold('naming'),
          follow = hold('suggest');
      final body = submission(book: book);
      final detached = await open('POST', 'ai/chat/stream', body);
      expect(
          utf8.decode(await detached.read().first), contains('event: started'));
      await main.arrived.future.timeout(timeout);
      main.release();
      await Future.wait([title.arrived.future, follow.arrived.future])
          .timeout(timeout);
      final saved = await receipt();
      expect(saved['status'], 'done');
      expect(saved['unread'], true);
      expect(saved['session']['messages'].last['content'], answer);
      expect((await json('GET', 'ai/turns'))['turns'].single,
          isNot(contains('assistance')));
      await json('POST', 'ai/turns/read',
          {'submissionId': first, 'seq': saved['seq']});
      await put(draft, '独立的下一问');
      headers = await visit();
      follow.release();
      final ready =
          await until(receipt, (r) => r['assistance']?['suggestions'] != null);
      expect(ready['assistance'], {
        'suggestions': [suggestion]
      });
      expect(ready['messageId'], saved['messageId']);
      expect(ready['seq'], saved['seq']);
      expect(ready['unread'], false);
      expect(ready['revision'], saved['revision']);
      expect(ready['session']['title'], '原始标题');
      title.release();
      final named = await until(session, (s) => s['title'] == caption);
      expect(named['generatedTags'], ['读法']);
      final latest =
          (await json('GET', 'ai/turns?sessionId=$sid'))['turns'].single;
      expect(latest['seq'], saved['seq']);
      expect(latest['unread'], false);
      expect(latest['assistance'], ready['assistance']);
      expect(
          jsonEncode(latest),
          isNot(anyOf(contains('127.0.0.1'), contains('_titleFrom'),
              contains('_titleTo'))));
      expect((await state())[draft], '独立的下一问');
      expect((await json('GET', 'ai/turns'))['turns'], isEmpty);
      final replay = await call('POST', 'ai/chat/stream', body);
      expect(replay, contains('event: started'));
      expect(replay, isNot(contains('event: done')));
      final legacy = await json('POST', 'ai/turn-assistance', {
        'sessionId': sid,
        'revision': named['revision'],
        'messageId': saved['messageId'],
        'title': true,
        ...options()
      });
      expect(legacy['suggestions'], [suggestion]);
      expect(requests.map((r) => r['model']),
          unorderedEquals(['reader', 'naming', 'suggest']));
      for (final req in requests.where((r) => r['model'] != 'reader')) {
        expect(req['tools'], isNull);
        expect(jsonDecode(req['messages'].last['content']),
            {'question': question, 'answer': answer});
        expect(
            jsonEncode(req), isNot(anyOf(contains('私有选文'), contains('固定引用'))));
      }
    });
  }

  test(
      'failed first send can earn a title on retry, later versions keep their own suggestions',
      () async {
    output['reader'] = '';
    await send(submission(), event: 'error');
    final failed = await receipt();
    expect(failed['status'], 'failed');
    expect(failed, isNot(contains('assistance')));
    expect(requests, hasLength(1));
    output['reader'] = answer;
    const second = 'retry-first-question';
    await send(submission(
        id: second, previous: failed['session'], retry: failed['questionId']));
    final good = await until(
        () => receipt(second),
        (r) =>
            r['session']['title'] == caption &&
            r['assistance']?['suggestions'] != null);
    expect(good['assistance']['suggestions'], [suggestion]);
    const third = 'regenerate-history';
    output['reader'] = '另外一个视角。';
    output['suggest'] = '["可以举个例子吗？"]';
    await send(submission(
        id: third, previous: good['session'], retry: good['messageId']));
    final newer = await until(
        () => receipt(third), (r) => r['assistance']?['suggestions'] != null);
    expect(newer['messageId'], isNot(good['messageId']));
    expect(newer['questionId'], good['questionId']);
    expect(newer['session']['messages'].last['parent'], 0);
    expect(newer['assistance']['suggestions'], ['可以举个例子吗？']);
    expect((await receipt(second))['assistance']['suggestions'], [suggestion]);
    expect(calls('naming'), 1);
    expect(calls('suggest'), 2);
    expect(jsonDecode(requests.last['messages'].last['content']),
        {'question': question, 'answer': '另外一个视角。'});
  });

  test(
      'inline questions use only the completed public envelope and no extra model',
      () async {
    await configure(title: false, follow: 'inline');
    output['reader'] =
        '<THINK private=">"><followups>隐藏问题？</followups></THINK>$answer<followups>$suggestion</followups>';
    await send(submission(inline: true, title: false));
    final ready = await receipt();
    expect(ready['session']['messages'].last['content'], answer);
    expect(ready['assistance'], {
      'suggestions': [suggestion]
    });
    expect(jsonEncode(ready), isNot(contains('隐藏问题')));
    expect(requests, hasLength(1));
    output['reader'] = answer;
    const retry = 'inline-none-retry';
    await send(submission(
        id: retry,
        previous: ready['session'],
        inline: true,
        title: false,
        retry: ready['messageId']));
    expect((await receipt(retry))['assistance'], {
      'unavailable': ['followUp'],
      'reasons': {'followUp': 'inline_missing'},
    });
    expect(requests, hasLength(2));
  });

  test(
      'a revoked scene or disabled follow-up cannot launch after the main response',
      () async {
    final main = hold('reader');
    final task = send(submission());
    await main.arrived.future.timeout(timeout);
    await put('ai-scene-off-v1.title', '1');
    await configure(follow: '');
    main.release();
    await task;
    expect((await receipt())['assistance'], isEmpty);
    expect(requests, hasLength(1));
  });

  test(
      'upstream rejection persists once and only an explicit retry can recover',
      () async {
    failures['reader'] = 429;
    final original = submission();
    await send(original, event: 'error');
    final failed = await receipt();
    expect(failed['status'], 'failed');
    expect(failed['error']['code'], 'model_429');
    expect(jsonEncode(failed), isNot(contains('synthetic private')));
    expect(requests, hasLength(1));
    failures.clear();
    headers = await visit();
    expect((await receipt())['status'], 'failed');
    expect(requests, hasLength(1));
    const retry = 'approved-reader-retry';
    await send(submission(
        id: retry, previous: failed['session'], retry: failed['questionId']));
    final good = await until(
        () => receipt(retry),
        (r) =>
            r['session']['title'] == caption &&
            r['assistance']?['suggestions'] != null);
    expect(good['status'], 'done');
    expect(good['questionId'], failed['questionId']);
    expect((await receipt())['status'], 'failed');
    expect(calls('reader'), 2);
    expect(calls('naming'), 1);
    expect(calls('suggest'), 1);
  });

  test('an explicit failed SSE event is not a malformed answer', () async {
    failures['suggest'] = 200;
    await send(submission());
    final failed = await until(
        receipt, (r) => r['assistance']?['unavailable']?.length == 1);
    expect(jsonEncode(failed), isNot(contains('synthetic private')));
    expect(failed['assistance']['reasons'], {'followUp': 'model_failed'});
    expect(calls('suggest'), 1);
  });

  test(
      'distinguishes upstream failure from malformed suggestions after reconnect',
      () async {
    failures['naming'] = 503;
    output['suggest'] = 'not a suggestion list';
    await send(submission());
    final failed = await until(
        receipt, (r) => r['assistance']?['unavailable']?.length == 2);
    expect(failed['status'], 'done');
    expect(failed['session']['messages'].last['content'], answer);
    headers = await visit();
    final restored = await receipt();
    expect(restored['assistance'], failed['assistance']);
    expect(jsonEncode(restored), isNot(contains('synthetic private')));
    expect(requests, hasLength(3));
    expect(restored['assistance']['reasons'],
        {'title': 'model_5xx', 'followUp': 'model_format'});
  });

  test('overlapping passages are removed against the original answer',
      () async {
    output['reader'] = '开始 旧书名及未公开批注内容 结束';
    await send(submission(content: '「旧书名」\n「旧书名及未公开批注」\n「批注内容」\n$question'));
    await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    await until(session, (s) => s['title'] == caption);
    expect(requests, hasLength(3));
    for (final request in requests.skip(1)) {
      final pair = jsonDecode(request['messages'].last['content']);
      expect(pair['question'], question);
      expect(pair['answer'], '开始 结束');
    }
  });

  test(
      'assistant echoes neither a fixed reference nor a multi-line selection to helpers',
      () async {
    final text = '第一行合成选文\n第二行合成选文';
    output['reader'] = '答复 开头。\n> 第一行合成选文\n> 第二行合成选文\n\n不要发给辅助模型\n答复 结尾。';
    await send(
        submission(content: '> 【固定引用】\n> 不要发给辅助模型\n\n「$text」\n$question'));
    await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    await until(session, (s) => s['title'] == caption);
    expect(requests, hasLength(3));
    for (final request in requests.skip(1)) {
      final pair = jsonDecode(request['messages'].last['content']);
      expect(pair['question'], question);
      expect(pair['answer'], contains('答复 开头'));
      expect(pair['answer'], contains('答复 结尾'));
      expect(
          pair['answer'], isNot(anyOf(contains('合成选文'), contains('不要发给辅助模型'))));
    }
  });

  test('a later follow-up cannot quote earlier reader material', () async {
    await send(submission(content: '> 【固定引用】\n> 历史原文\n\n「> 合成段落甲」\n$question'));
    await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    await until(session, (s) => s['title'] == caption);
    output['reader'] = '回答开始。\n> 历史原文\n> 合成段落甲\n回答结束。';
    const id = 'prior-passage-submission';
    await send(submission(id: id, previous: await session(), content: '再讲讲。'));
    await until(
        () => receipt(id), (r) => r['assistance']?['suggestions'] != null);
    final followUps = requests.where((r) => r['model'] == 'suggest');
    expect(followUps, hasLength(2));
    expect(jsonDecode(followUps.last['messages'].last['content']),
        {'question': '再讲讲。', 'answer': '回答开始。 回答结束。'});
  });

  test(
      'optional failures never change the saved response, its sequence, or the next draft',
      () async {
    output['naming'] = 'not a title';
    output['suggest'] = 'not suggestions';
    final title = hold('naming'), follow = hold('suggest');
    await send(submission());
    final original = await receipt();
    await put(draft, '新的问题');
    title.release();
    follow.release();
    final ready = await until(
        receipt, (r) => r['assistance']?['unavailable']?.length == 2);
    expect(ready['assistance']['unavailable'],
        unorderedEquals(['title', 'followUp']));
    expect(ready['status'], 'done');
    expect(ready['unread'], true);
    expect(ready['seq'], original['seq']);
    expect(ready['session'], original['session']);
    expect((await state())[draft], '新的问题');
    expect(requests, hasLength(3));
  });

  test(
      'a hand-written title wins even when both optional completions arrive late',
      () async {
    final title = hold('naming'), follow = hold('suggest');
    await send(submission());
    await title.arrived.future.timeout(timeout);
    final renamed = await json(
        'PUT', 'ai/sessions/$sid', {...await session(), 'customTitle': '手写标题'});
    title.release();
    await title.sent.future.timeout(timeout);
    follow.release();
    final ready =
        await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    expect(ready['session']['customTitle'], '手写标题');
    expect(ready['session']['title'], '原始标题');
    expect(ready['revision'], renamed['seq']);
    expect(ready['assistance']['suggestions'], [suggestion]);
  });

  test('a quick next question can cross only the automatic-title revision',
      () async {
    final title = hold('naming');
    await send(submission());
    final before = await session();
    title.release();
    await until(session, (s) => s['title'] == caption);
    await send(submission(
        id: 'quick-next-question', previous: before, content: '下一问'));
    final latest = await session();
    expect(latest['messages'], hasLength(4));
    expect(latest['title'], caption);
    expect(calls('naming'), 1);
    await json('PUT', 'ai/sessions/$sid', {...latest, 'customTitle': '人工修改'});
    final rejected = await open('POST', 'ai/chat/stream',
        submission(id: 'stale-next-question', previous: latest));
    expect(rejected.statusCode, 409);
    expect((await session())['customTitle'], '人工修改');
    expect(calls('reader'), 2);
  });

  test(
      'a title arriving during the next answer waits and preserves the newer transcript',
      () async {
    final title = hold('naming');
    await send(submission());
    final before = await session();
    final second = hold('reader');
    final task = send(submission(
        id: 'active-next-question', previous: before, content: '下一问'));
    await second.arrived.future.timeout(timeout);
    title.release();
    await title.sent.future.timeout(timeout);
    final active = await session();
    expect(active['title'], '原始标题');
    expect(active['messages'], hasLength(3));
    second.release();
    await task;
    final latest = await until(session, (s) => s['title'] == caption);
    expect(latest['messages'], hasLength(4));
    expect(latest['messages'][2]['content'], '下一问');
    expect(calls('naming'), 1);
  });

  test(
      'a manual title submitted from the pre-title version wins, but no older version can overwrite it',
      () async {
    final title = hold('naming');
    await send(submission());
    final before = await session();
    title.release();
    await until(session, (s) => s['title'] == caption);
    final edited = await json(
        'PUT', 'ai/sessions/$sid', {...before, 'customTitle': '直接保存手写标题'});
    expect(edited['session']['customTitle'], '直接保存手写标题');
    expect(edited['session']['title'], caption);
    expect(edited['session']['generatedTags'], ['读法']);
    final stale = await open(
        'PUT', 'ai/sessions/$sid', {...before, 'customTitle': '过时标题'});
    expect(stale.statusCode, 409);
    expect((await session())['customTitle'], '直接保存手写标题');
  });

  test(
      'turning titles on later does not rename past successful questions when regenerated',
      () async {
    await configure(title: false);
    await send(submission(title: false));
    final prior =
        await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    await configure();
    const id = 'past-question-regeneration';
    await send(submission(
        id: id, previous: prior['session'], retry: prior['messageId']));
    final current = await until(
        () => receipt(id), (r) => r['assistance']?['suggestions'] != null);
    expect(calls('naming'), 0);
    expect(calls('suggest'), 2);
    expect(current['session']['title'], '原始标题');
  });

  test(
      'authorization is independent for title and separate task, including stale destinations',
      () async {
    final paused = hold('reader');
    final task = send(submission());
    await paused.arrived.future.timeout(timeout);
    await put('ai-scene-off-v1.title', '1');
    paused.release();
    await task;
    final ready =
        await until(receipt, (r) => r['assistance']?['suggestions'] != null);
    expect(calls('naming'), 0);
    expect(calls('suggest'), 1);
    const id = 'another-stale-destination';
    final stale = submission(id: id, previous: ready['session']);
    stale['turnAssistance']['followUpTarget'] =
        '["http://old.invalid","openai"]';
    await send(stale);
    final skipped = await until(
        () => receipt(id), (r) => r['assistance']?['unavailable'] != null);
    expect(skipped['assistance']['unavailable'], ['followUp']);
    expect(skipped['assistance']['reasons'], {'followUp': 'settings_changed'});
    expect(calls('suggest'), 1);
    expect(calls('reader'), 2);
  });

  test('a pre-upgrade Web page still owns the explicit opt-in request',
      () async {
    final legacy = submission()..remove('turnAssistance');
    await send(legacy);
    final ready = await receipt();
    expect(ready, isNot(contains('assistance')));
    expect(requests, hasLength(1));
    final result = await json('POST', 'ai/turn-assistance', {
      'sessionId': sid,
      'revision': ready['revision'],
      'messageId': ready['messageId'],
      'title': true,
      ...options()
    });
    expect(result['suggestions'], [suggestion]);
    expect((await session())['title'], caption);
    expect(requests, hasLength(3));
  });

  test(
      'deleting a session during both requests cannot recreate it or leave an orphan receipt',
      () async {
    final title = hold('naming'), follow = hold('suggest');
    await send(submission());
    await Future.wait([title.arrived.future, follow.arrived.future])
        .timeout(timeout);
    final original = await session();
    await json('DELETE', 'ai/sessions/$sid?revision=${original['revision']}');
    title.release();
    follow.release();
    await Future.wait([title.sent.future, follow.sent.future]).timeout(timeout);
    expect((await json('GET', 'ai/sessions'))['sessions'], isEmpty);
    expect(
        (await json('GET', 'ai/turns?submissionId=$first'))['turns'], isEmpty);
    expect((await json('GET', 'ai/turns?sessionId=$sid'))['turns'], isEmpty);
  });

  // The old id can still be in the catalogue after the one model moves.
  // Never reuse an earlier request with an id that was not selected on send.
  const oldPair = '["previous","naming"]';
  Future<void> oldPin(
      {bool duplicate = false,
      bool disabled = false,
      String previous = oldPair}) async {
    final config = await json('GET', 'services/config');
    final providers = config['ai']['providers'] as List;
    providers.add({
      'id': 'previous',
      'name': 'former provider',
      'protocol': 'openai',
      'baseUrl': providers.single['baseUrl'],
      'enabled': !disabled,
      'model': duplicate ? 'naming' : 'reader',
    });
    await json('PUT', 'services/config', config);
    await put(settings,
        {'title': previous, 'titleTarget': destination, 'followUp': 'default'});
  }

  test(
      'the original service id remains but only the current title scene still offers the full destination',
      () async {
    await oldPin();
    final body = submission();
    body['turnAssistance']['originalTitleModel'] = oldPair;
    await send(body);
    final ready = await until(
        receipt,
        (r) =>
            r['session']['title'] == caption &&
            r['assistance']?['suggestions'] != null);
    expect(ready['assistance']['unavailable'], isNull);
    expect(calls('naming'), 1);
    expect(jsonDecode((await state())[settings])['title'], oldPair);
    expect(jsonEncode(ready), isNot(contains('previous')));
  });

  test('the title keeps its model-level Responses protocol after an id change',
      () async {
    await oldPin();
    final config = await json('GET', 'services/config');
    config['ai']['providers'].first['modelProtocols'] = {'naming': 'responses'};
    await json('PUT', 'services/config', config);
    final target = jsonEncode([jsonDecode(destination).first, 'responses']);
    await put(settings,
        {'title': oldPair, 'titleTarget': target, 'followUp': 'default'});
    final body = submission();
    body['turnAssistance']['originalTitleModel'] = oldPair;
    body['turnAssistance']['titleTarget'] = target;
    await send(body);
    await until(session, (r) => r['title'] == caption);
    expect(calls('naming'), 1);
    expect(
        requests.singleWhere((r) => r['model'] == 'naming'), contains('input'));
  });

  for (final scenario in [
    'old-request',
    'duplicate',
    'disabled-duplicate',
    'forged',
    'new-model',
    'new-address',
    'new-protocol',
    'opted-out'
  ]) {
    test(
        'a previous title grant cannot pay for an unverified target ($scenario)',
        () async {
      final original = switch (scenario) {
        'new-model' => '["previous","other"]',
        'opted-out' => '',
        _ => oldPair,
      };
      await oldPin(
          previous: original,
          duplicate: scenario.endsWith('duplicate'),
          disabled: scenario == 'disabled-duplicate');
      final body = submission();
      final chosen = body['turnAssistance'] as Map;
      if (scenario == 'old-request') {
        chosen['expectedTitleModel'] = oldPair;
      } else {
        chosen['originalTitleModel'] =
            scenario == 'forged' ? '["another","naming"]' : original;
      }
      if (scenario == 'new-address' || scenario == 'new-protocol') {
        final target = jsonDecode(destination);
        if (scenario == 'new-address') target[0] += '/changed';
        if (scenario == 'new-protocol') target[1] = 'responses';
        chosen['titleTarget'] = jsonEncode(target);
        await put(settings, {
          'title': original,
          'titleTarget': chosen['titleTarget'],
          'followUp': 'default'
        });
      }
      await send(body);
      final saved =
          await until(receipt, (r) => r['assistance']?['suggestions'] != null);
      expect(saved['session']['title'], '原始标题');
      expect(calls('naming'), 0);
      expect(requests, hasLength(2));
    });
  }

  const managedKey = 'autoCompact-result-v1.$sid';
  const compactAnswer = '前一轮已有摘要';
  Future<void> autoCompact() async {
    final config = await json('GET', 'services/config');
    final provider = config['ai']['providers'].single;
    provider['contextLimit'] = 4096;
    provider['maxTokens'] = 512;
    provider['models'].add('compact');
    config['ai']['taskDefaults']
        ['compression'] = {'id': 'fixture', 'model': 'compact'};
    await json('PUT', 'services/config', config);
    output['compact'] = compactAnswer;
    await put('autoCompact-v1', {
      'stamp': 'first-policy',
      'enabled': true,
      'route': 'default',
      'output': 512,
      'retries': 0,
      'recent': 1,
      'trigger': 25,
      'release': 10,
      'material': 60000,
    });
  }

  Future<Map> report() async => jsonDecode((await state())[managedKey] ?? '{}');
  for (final nameFirst in [true, false]) {
    test(
        'the same first turn keeps a usable checkpoint when ${nameFirst ? "the title" : "compression"} finishes first',
        () async {
      await autoCompact();
      final title = hold('naming'), summary = hold('compact');
      await send(submission(content: '记录这一长段资料 ${'章' * 1460}'));
      await Future.wait([title.arrived.future, summary.arrived.future])
          .timeout(timeout);
      final before = await session();
      final originalAnswer = before['messages'].last['id'];
      if (nameFirst) {
        title.release();
        await until(session, (r) => r['title'] == caption);
        expect(await report(), isEmpty);
        summary.release();
      } else {
        summary.release();
        final pending = await until(report, (r) => r['checkpoint'] != null);
        expect(pending['revision'], before['revision']);
        expect(pending['messageId'], originalAnswer);
        title.release();
      }
      final after = await until(session, (r) => r['title'] == caption);
      final ready =
          await until(report, (r) => r['revision'] == after['revision']);
      expect(after['revision'], greaterThan(before['revision']));
      expect(ready['managed'], true);
      expect(ready['messageId'], originalAnswer);
      expect(ready['policyStamp'], 'first-policy');
      expect(ready['checkpoint'],
          {'throughId': originalAnswer, 'text': compactAnswer});
      final firstReceipt = await receipt();
      expect(firstReceipt['messageId'], originalAnswer);
      expect(firstReceipt['compaction']['decisions'].single,
          ready['decisions'].last);
      expect(firstReceipt['compaction']['decisions'].single['stage'], 'after');
      expect(firstReceipt['assistance'], isNotNull);
      expect(calls('compact'), 1);
      expect(calls('naming'), 1);
      headers = await visit();
      final next = submission(
          id: 'next-after-summary', previous: after, content: '继续读。');
      next['sessionWrite']['contextSummary'] = (await report())['checkpoint'];
      await send(next);
      final latest = await session();
      expect(latest['contextSummary'], ready['checkpoint']);
      final nextPrompt =
          jsonEncode(requests.lastWhere((r) => r['model'] == 'reader'));
      expect(nextPrompt, contains(compactAnswer));
      expect(nextPrompt, isNot(contains('记录这一长段资料')));
      expect((await receipt())['compaction'], firstReceipt['compaction']);
      expect(calls('compact'), 1);
      expect(calls('naming'), 1);
    });
  }

  test(
      'an edit after an automatic title still invalidates the in-flight after-turn summary',
      () async {
    await autoCompact();
    final summary = hold('compact');
    await send(submission(content: '章' * 1460));
    await summary.arrived.future.timeout(timeout);
    final named = await until(session, (r) => r['title'] == caption);
    final edit = await json(
        'PUT', 'ai/sessions/$sid', {...named, 'customTitle': '来自其他页面'});
    summary.release();
    await summary.sent.future.timeout(timeout);
    // A one-character allowance cannot fit even the opening JSON envelope.
    // Probe the same compressor lock without dispatching another request.
    final watch = Stopwatch()..start();
    while (true) {
      final check = await open('POST', 'ai/compress', {
        'sessionId': sid,
        'revision': edit['seq'],
        'tip': 1,
        'settings': {'route': 'default', 'material': 1},
        'job': 'idle-probe',
      });
      final result = jsonDecode(await check.readAsString());
      if (result['error'] != 'compression_busy') {
        expect(result['error'], 'context_limit');
        break;
      }
      if (watch.elapsed > timeout) fail('Compressor did not settle');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await report(), isEmpty);
    expect((await session())['customTitle'], '来自其他页面');
    expect((await receipt())['compaction'], isNull);
    expect(calls('compact'), 1);
  });
}
