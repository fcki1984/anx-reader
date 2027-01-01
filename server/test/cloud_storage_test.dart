import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer cloud, upstream;
  late Uri base;
  late Map<String, String> headers;
  late Map<String, Completer<void>> gates;
  late List<String> sent;

  Future<void> start() async {
    app = AnxCloudApp(dataDir: root.path);
    cloud = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${cloud.port}/api/');
    final session =
        await app.auth.issueDeviceToken(deviceName: 'web', platform: 'web');
    headers = {
      'authorization': 'Bearer ${session.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json'
    };
  }

  Future<void> stop() async {
    await cloud.close(force: true);
    await app.close();
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('usage-');
    await start();
    gates = {};
    sent = [];
    upstream = await HttpServer.bind('127.0.0.1', 0);
    upstream.listen((req) async {
      final body = jsonDecode(await utf8.decoder.bind(req).join());
      final texts = (body['texts'] as List).cast<String>();
      sent.addAll(texts);
      for (final t in texts) {
        await gates[t]?.future;
      }
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({
        'translations': [for (final t in texts) '译$t']
      }));
      await req.response.close();
    });
    await app.servicesConfig.updateConfig(incoming: {
      'translate': {
        'provider': 'custom',
        'baseUrl': 'http://127.0.0.1:${upstream.port}/translate'
      }
    }, sourceDevice: 'test');
  });
  tearDown(() async {
    for (final gate in gates.values) {
      if (!gate.isCompleted) gate.complete();
    }
    await upstream.close(force: true);
    await stop();
    await root.delete(recursive: true);
  });

  Future<Map> report() async {
    final res = await http.get(base.resolve('storage'), headers: headers);
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(res.body);
  }

  Future<Map> translate(String key, String text, {bool cached = false}) async {
    final res = await http.post(base.resolve('translate'),
        headers: headers,
        body: jsonEncode({'bookKey': key, 'text': text, 'cachedOnly': cached}));
    expect(res.statusCode, 200, reason: res.body);
    return jsonDecode(utf8.decode(res.bodyBytes));
  }

  Future<void> limit(int before, Object next, [int expected = 200]) async {
    final res = await http.patch(base.resolve('translate/cache'),
        headers: headers,
        body: jsonEncode({'limit': next, 'previous': before}));
    expect(res.statusCode, expected, reason: res.body);
  }

  Future<void> pending(String name) async {
    for (var i = 0; i < 200; i++) {
      if (sent.contains(name)) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('The upstream did not receive the request.');
  }

  test(
      'registered files are deduplicated and embedded images, database and translations are separate',
      () async {
    final res = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'Story.txt'},
        body: utf8.encode('Sample story.'));
    expect(res.statusCode, 201, reason: res.body);
    final key = jsonDecode(res.body)['bookKey'];
    for (final kind in ['cover', 'font', 'bgimg', 'vector']) {
      final blob = await app.blobStore.putBytes(
          Uint8List.fromList(utf8.encode('sample-$kind')),
          kind: kind,
          originalFileName: 'stored-template.png');
      await app.db.writeTxn(() {
        app.db.registerBlob(blob);
        app.db.registerBlob(blob);
      });
    }
    final payload = jsonEncode({
      'messages': [
        {
          'type': 'human',
          'content': {
            'type': 'multi_modal',
            'parts': [
              {'type': 'text', 'content': 'private prompt'},
              {'type': 'file', 'data': 'not-an-image'},
              {'type': 'image', 'data': 'iVBORw=='},
            ]
          }
        },
        {
          'type': 'human',
          'content': {'type': 'image', 'data': 'Q2F0'}
        },
      ]
    });
    await app.db.writeTxn(() => app.db.db.execute(
        'INSERT INTO ai_sessions(session_id,payload_json,hlc,server_seq) VALUES(?,?,?,?)',
        ['session', payload, '0', 1]));
    await translate(key, 'example');
    await translate('another', 'old');
    final seq = app.db.latestSeq;
    final usage = await report();
    expect(usage['databaseBytes'], greaterThan(0));
    expect(usage['images'], {'count': 2, 'bytes': 12});
    for (final name in ['book', 'cover', 'font', 'bgimg', 'vector']) {
      expect(usage['files'][name]['count'], 1);
    }
    expect(usage['translations']['count'], 2);
    expect(usage['translations']['books'].single, containsPair('bookKey', key));
    expect(usage['translations']['books'].single['bytes'], 17);
    for (final text in [
      'private prompt',
      'iVBORw==',
      'another',
      'example',
      root.path,
      'stored-template'
    ]) {
      expect(jsonEncode(usage), isNot(contains(text)));
    }
    expect(app.db.latestSeq, seq);
    expect((await http.get(base.resolve('storage'))).statusCode, 401);
    expect(
        (await http.get(base.resolve('storage'),
                headers: {...headers, 'x-anx-generation': 'old'}))
            .statusCode,
        409);
  });
  test('custom limits round-trip exactly and stale or unauthorized clears fail',
      () async {
    await translate('a', 'keep');
    await limit(20000, 50001);
    await limit(50001, 9007199254740991);
    await stop();
    await start();
    expect((await report())['translations']['limit'], 9007199254740991);
    await limit(50001, 0, 409);
    final uri = base.resolve('translate/cache');
    final clear = jsonEncode({'previous': 9007199254740991, 'limit': 0});
    expect((await http.patch(uri, body: clear)).statusCode, 401);
    expect(
        (await http.patch(uri,
                headers: {...headers, 'x-anx-generation': 'old'}, body: clear))
            .statusCode,
        409);
    expect((await report())['translations']['count'], 1);
    await limit(9007199254740991, 20000);
  });
  test(
      'limits survive restart, protect recently reused entries and reject stale edits',
      () async {
    for (final invalid in [-1, 9007199254740992, 2.1, '0']) {
      await limit(20000, invalid, 400);
    }
    await limit(20000, 2);
    await limit(20000, 0, 409);
    await translate('a', '1');
    await translate('b', '2');
    await translate('a', '1', cached: true);
    await translate('c', '3');
    expect(sent, ['1', '2', '3']);
    expect((await translate('b', '2', cached: true))['cachedCount'], 0);
    expect((await translate('a', '1', cached: true))['cachedCount'], 1);
    await limit(2, 1);
    expect((await translate('a', '1', cached: true))['cachedCount'], 1);
    await stop();
    await start();
    expect((await report())['translations']['limit'], 1);
    expect((await report())['translations']['count'], 1);
    await limit(1, 0);
    expect((await report())['translations']['count'], 0);
    await translate('a', '1');
    await translate('a', '1');
    expect((await translate('a', '1', cached: true))['cachedCount'], 0);
    expect(sent, ['1', '2', '3', '1', '1']);
  });
  test(
      'clearing book A while A and B translate only invalidates A, even across a disable and re-enable',
      () async {
    await translate('a', 'before');
    await translate('b', 'before');
    gates['first'] = Completer();
    gates['other'] = Completer();
    final a = translate('a', 'first'), b = translate('b', 'other');
    await pending('first');
    await pending('other');
    final bad = await http.delete(base.resolve('translate/cache?book=abc'),
        headers: headers);
    expect(bad.statusCode, 400);
    expect((await report())['translations']['count'], 2);
    final clear = await http.delete(base.resolve('translate/cache?bookKey=a'),
        headers: headers);
    expect(clear.statusCode, 200);
    gates['first']!.complete();
    gates['other']!.complete();
    expect((await a)['translation'], '译first');
    expect((await b)['translation'], '译other');
    for (final text in ['first', 'before']) {
      expect((await translate('a', text, cached: true))['cachedCount'], 0);
    }
    for (final text in ['other', 'before']) {
      expect((await translate('b', text, cached: true))['cachedCount'], 1);
    }
    gates['late'] = Completer();
    final late = translate('b', 'late');
    await pending('late');
    await limit(20000, 0);
    await limit(0, 20000);
    gates['late']!.complete();
    await late;
    expect((await report())['translations']['count'], 0);
  });
  test('existing caches larger than the default are preserved on upgrade',
      () async {
    await app.db.writeTxn(() => app.db.db.execute("""
      WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<20001)
      INSERT INTO translation_cache SELECT 'previous.'||i,'custom','auto','de','text','result',i FROM n
    """));
    final cache = (await report())['translations'];
    expect(cache['limit'], 20001);
    expect(cache['count'], 20001);
    await limit(20001, 1000);
    expect((await report())['translations']['count'], 1000);
  });
}
