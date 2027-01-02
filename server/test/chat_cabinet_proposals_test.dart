import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

void main() {
  const lookup = 'bookshelf_lookup', organize = 'bookshelf_organize';
  const sid = 'shelf-chat', answer = '已拟好整理方案，请确认后应用。';
  const cabinet = '旅行参考', folder = '海岛旅行', emptyFolder = '待选读物';
  const original = '原书柜', originalFolder = '原丛书';
  const directory = {'shelf': 'book', 'cabinetsOnly': true};
  late Handler handle;
  late Map<String, String> headers;
  late String shared, other;
  late _Json query;
  late _Json Function(_Json)? buildPlan;
  late _Json before, proposal;
  late int revision;
  final requests = <_Json>[];
  final events = <String>[];

  Request request(String method, String path,
          {Object? body, String? filename}) =>
      Request(method, Uri.parse('http://127.0.0.1/api/$path'),
          headers: {
            ...headers,
            if (filename != null) 'x-filename': filename,
            if (body is Map) 'content-type': 'application/json',
          },
          body: body is Map ? jsonEncode(body) : body);

  Future<_Json> api(String method, String path,
      {Object? body, int status = 200, String? filename}) async {
    final res =
        await handle(request(method, path, body: body, filename: filename));
    final text = await res.readAsString();
    expect(res.statusCode, status, reason: '$method $path $text');
    return jsonDecode(text);
  }

  Future<String> importBook(String name, [String group = 'group:root']) async =>
      (await api(
          'POST', 'books/import?groupKey=${Uri.encodeQueryComponent(group)}',
          body: utf8.encode('# $name\n\n合成书籍。'),
          status: 201,
          filename: '$name.md'))['bookKey'];

  Future<_Json> snapshot() async => {
        'books': (await api('GET', 'books'))['books'],
        'groups': (await api('GET', 'groups'))['groups'],
        ...await api('GET', 'cabinets'),
      };

  Future<_Json> session() async => (await api('GET', 'ai/sessions'))['sessions']
      .singleWhere((s) => s['id'] == sid);

  Future<_Json> decide(String state, {int status = 200}) =>
      api('POST', 'ai/proposals', status: status, body: {
        'sessionId': sid,
        'revision': revision,
        'proposalId': proposal['id'],
        'state': state,
        if (state == 'applied') 'grant': organize,
      });

  _Json toolCall(String tool, _Json args) => {
        'tool_calls': [
          {
            'index': 0,
            'type': 'function',
            'id': 'call-${requests.length}',
            'function': {'name': tool, 'arguments': jsonEncode(args)}
          }
        ]
      };

  _Json modelReply(_Json payload) {
    requests.add(payload);
    if (requests.length == 1) return toolCall(lookup, query);
    if (requests.length == 2 && buildPlan != null) {
      final result = jsonDecode(payload['messages'].last['content']);
      return toolCall(organize, buildPlan!(result));
    }
    return {'content': buildPlan == null ? '已核对书柜。' : answer};
  }

  setUp(() async {
    requests.clear();
    events.clear();
    final dir = await Directory.systemTemp.createTemp('reader-chat-cabinets-');
    final app = AnxCloudApp(dataDir: dir.path);
    handle = app.buildHandler();
    final mock = await HttpServer.bind('127.0.0.1', 0);
    addTearDown(() async {
      await mock.close(force: true);
      await app.close();
      await dir.delete(recursive: true);
    });
    final browser = await app.auth
        .createWebSession(deviceName: 'shelf browser', userAgent: 'test');
    headers = {
      'cookie': app.auth
          .buildSetCookieHeader(browser.sessionToken, isHttps: false)
          .split(';')
          .first,
      'x-anx-device': browser.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };

    final existing = await api('POST', 'groups',
        body: {'name': '原文件夹', 'shelf': 'book'}, status: 201);
    shared = await importBook('shared', existing['groupKey']);
    other = await importBook('other');
    final old = await api('POST', 'cabinets', body: {
      'revision': 0,
      'action': 'createCabinet',
      'name': original,
      'shelf': 'book',
    });
    final series = await api('POST', 'cabinets', body: {
      'revision': old['revision'],
      'action': 'createSeries',
      'cabinetId': old['created'],
      'name': originalFolder,
      'books': [shared, other],
    });
    await api('POST', 'cabinets', body: {
      'revision': series['revision'],
      'action': 'orderSeries',
      'cabinetId': old['created'],
      'seriesId': series['created'],
      'books': [other, shared],
    });
    before = await snapshot();

    // A second tab shares the browser's cookie and device ID.
    final feed = await handle(request('GET', 'events'));
    expect(feed.statusCode, 200);
    final listener = feed
        .read()
        .map(utf8.decode)
        .where((frame) => frame.startsWith('event: cabinets\n'))
        .listen(events.add);
    addTearDown(listener.cancel);

    mock.listen((req) async {
      final data = jsonDecode(await utf8.decoder.bind(req).join());
      final delta = modelReply(data);
      final chunk = jsonEncode({
        'choices': [
          {
            'index': 0,
            'delta': delta,
            'finish_reason':
                delta.containsKey('tool_calls') ? 'tool_calls' : 'stop'
          }
        ]
      });
      req.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      req.response.write('data: $chunk\n\ndata: [DONE]\n\n');
      await req.response.close();
    });
    await api('PUT', 'services/config', body: {
      'ai': {
        'activeProviderId': 'main',
        'providers': [
          {
            'id': 'main',
            'name': '测试',
            'protocol': 'openai',
            'baseUrl': 'http://127.0.0.1:${mock.port}/v1',
            'model': 'main'
          }
        ]
      }
    });
  });

  // Exercise the Web session and the transport, with no tool invocations or
  // writes to the stored proposal outside the normal chat and review routes.
  Future<_Json> ask(String text, _Json search,
      {_Json Function(_Json)? plan}) async {
    query = search;
    buildPlan = plan;
    requests.clear();
    final id = plan == null ? 'cabinet-directory' : sid;
    final grants = [lookup, if (plan != null) organize];
    final messages = [
      {'role': 'user', 'id': 'q', 'content': text}
    ];
    final response = await handle(request('POST', 'ai/chat/stream', body: {
      'sessionId': id,
      'submissionId': 'organize-books-turn-$id',
      'scope': 'general',
      'messages': messages,
      'sessionWrite': {'id': id, 'messages': messages},
      'grants': grants,
      'initialTools': jsonEncode({for (final grant in grants) grant: true}),
    }));
    final stream = await response.readAsString();
    expect(response.statusCode, 200, reason: stream);
    expect(stream, contains('event: done'), reason: stream);
    expect(requests, hasLength(plan == null ? 2 : 3), reason: stream);
    expect((requests.first['tools'] as List).map((t) => t['function']['name']),
        unorderedEquals(grants));
    return jsonDecode(requests[1]['messages'].last['content']);
  }

  Future<void> propose({bool emptyOnly = false}) async {
    final lookupResult = await ask(
      emptyOnly
          ? '查看书柜，在原书柜里建一个空文件夹“待选读物”。'
          : '查一下书架，新建旅行参考书柜，柜内建海岛旅行文件夹，把两本书都放进去，保留原来的位置。',
      emptyOnly ? directory : {'shelf': 'book'},
      plan: (result) => {
        'atomic': true,
        'changes': [
          if (emptyOnly)
            {
              'action': 'createCabinetFolder',
              'name': result['cabinets'].single['name'],
              'folderName': emptyFolder,
            }
          else ...[
            {'action': 'createCabinet', 'name': cabinet, 'shelf': 'book'},
            {
              'action': 'createCabinetFolder',
              'name': cabinet,
              'folderName': folder,
              'shelf': 'book',
            },
            // Only use the book keys actually returned to the model.
            for (final book in result['results'])
              {
                'action': 'addToCabinet',
                'name': cabinet,
                'folderName': folder,
                'bookKey': book['bookKey'],
              },
          ]
        ]
      },
    );
    final functions = {
      for (final item in requests.first['tools'])
        item['function']['name']: item['function']['parameters']['properties']
    };
    expect(functions[lookup], contains('cabinetsOnly'));
    expect(functions[organize], contains('atomic'));
    final item = functions[organize]['changes']['items']['properties'];
    expect(item, contains('folderName'));
    expect(item['action']['enum'],
        containsAll(['createCabinet', 'createCabinetFolder', 'addToCabinet']));
    if (!emptyOnly) {
      final results = lookupResult['results'];
      expect(results, hasLength(2));
      final book = results.singleWhere((b) => b['bookKey'] == shared);
      expect(book['groupName'], '原文件夹');
      expect(book['cabinets'].single['seriesName'], originalFolder);
    }
    final receipt = jsonDecode(requests.last['messages'].last['content']);
    expect(receipt['requiresConfirmation'], isTrue, reason: receipt.toString());
    expect(receipt['count'], 1);
    final saved = await session();
    revision = saved['revision'];
    final reply = saved['messages'].last;
    expect(reply['role'], 'assistant');
    expect(reply['content'], answer);
    expect(reply['toolSteps'].map((step) => step['name']), [lookup, organize]);
    proposal = reply['proposals'].single;
    expect(proposal['tool'], organize);
    expect(proposal['state'], 'pending');
    expect(proposal['shelfBatch'], true);
    final preview = proposal['after'];
    expect(preview, contains(emptyOnly ? original : cabinet));
    expect(preview, contains(emptyOnly ? emptyFolder : folder));
    if (!emptyOnly) {
      for (final book in before['books']) {
        expect(preview, contains(book['title']));
        expect(preview, isNot(contains(book['bookKey'])));
      }
    }
    for (final private in ['args', 'version', '_grant']) {
      expect(proposal, isNot(contains(private)));
    }
    expect(await snapshot(), before);
    expect(events, isEmpty);
  }

  Future<void> verifyDirectory(_Json after) async {
    final result = await ask('列出所有书柜和柜内文件夹，空文件夹也要列出。', directory);
    final cabinets = result['cabinets'] as List;
    expect(cabinets, hasLength(after['cabinets'].length));
    for (final saved in after['cabinets']) {
      final row = cabinets.singleWhere((c) => c['cabinetId'] == saved['id']);
      expect(row['name'], saved['name']);
      expect(
          row['folders'],
          unorderedEquals([
            for (final series in saved['series'])
              {
                'name': series['name'],
                'seriesId': series['id'],
                'bookCount': (saved['places'] as Map)
                    .values
                    .where((id) => id == series['id'])
                    .length,
              },
          ]));
    }
    expect(await snapshot(), after);
  }

  test('one approval creates the cabinet, its folder and both memberships',
      () async {
    await propose();
    final result = await decide('applied');
    final after = await snapshot();
    expect(after['revision'], before['revision'] + 1);
    expect(after['cabinets'], hasLength(2));
    expect(after['cabinets'].first, before['cabinets'].single);
    expect(after['cabinets'].first['series'].single['order'], [other, shared]);
    final added = after['cabinets'].last;
    expect(added['name'], cabinet);
    expect(added['shelf'], 'book');
    final created = added['series'].single;
    expect(created['name'], folder);
    expect(added['places'], {shared: created['id'], other: created['id']});
    expect(after['groups'], before['groups']);
    expect(after['books'], before['books']);
    expect((await session())['messages'].last['proposals'].single['state'],
        'applied');
    revision = result['seq'];
    await decide('applied', status: 409);
    expect(await snapshot(), after);
    await verifyDirectory(after);
    expect(events, ['event: cabinets\ndata: ${after['revision']}\n\n']);
  });

  test(
      'a folder-only approval creates a searchable empty folder in the existing cabinet',
      () async {
    await propose(emptyOnly: true);
    await decide('applied');
    final after = await snapshot();
    expect(after['revision'], before['revision'] + 1);
    final old = before['cabinets'].single, current = after['cabinets'].single;
    expect(current['id'], old['id']);
    expect(current['places'], old['places']);
    expect(current['series'], hasLength(2));
    expect(current['series'].first, old['series'].single);
    expect(current['series'].last['name'], emptyFolder);
    expect(after['groups'], before['groups']);
    expect(after['books'], before['books']);
    await verifyDirectory(after);
    expect(events, ['event: cabinets\ndata: ${after['revision']}\n\n']);
  });

  test('cancelling the chat proposal leaves every shelf unchanged', () async {
    await propose();
    revision = (await decide('cancelled'))['seq'];
    expect((await session())['messages'].last['proposals'].single['state'],
        'cancelled');
    await decide('applied', status: 409);
    expect(await snapshot(), before);
    expect(events, isEmpty);
  });

  test('revoking the Web tool after the reply blocks the whole proposal',
      () async {
    await propose();
    const key = 'chat-tools-v1.$sid';
    final state = await api('GET', 'web/state');
    await api('PATCH', 'web/state', body: {
      'updates': [
        {
          'key': key,
          'previous': state['entries'][key],
          'value': jsonEncode({lookup: true, organize: false}),
        }
      ]
    });
    final denied = await decide('applied', status: 409);
    expect(denied['error'], 'proposal_permission_changed');
    expect(await snapshot(), before);
    expect(events, isEmpty);
  });

  test('concurrent creation of the target cabinet invalidates the entire batch',
      () async {
    await propose();
    final concurrentCabinet = await api('POST', 'cabinets', body: {
      'revision': before['revision'],
      'action': 'createCabinet',
      'name': cabinet,
      'shelf': 'book',
    });
    final concurrent = await snapshot();
    final conflict = await decide('applied', status: 409);
    expect(conflict['error'], 'proposal_changed');
    expect(await snapshot(), concurrent);
    expect((await session())['messages'].last['proposals'].single['state'],
        'pending');
    expect(events,
        ['event: cabinets\ndata: ${concurrentCabinet['revision']}\n\n']);
  });
}
