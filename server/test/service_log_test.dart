import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/service_log.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late AnxCloudApp app;
  late Handler handle;
  late Map<String, String> browser;
  const secret = 'private-test-marker';
  const empty = {
    'enabled': true,
    'limit': 300,
    'total': 0,
    'sizeBytes': 0,
    'entries': []
  };

  Future<Map<String, String>> visit({String agent = secret}) async {
    final session =
        await app.auth.createWebSession(deviceName: secret, userAgent: agent);
    return {
      'cookie': app.auth
          .buildSetCookieHeader(session.sessionToken, isHttps: true)
          .split(';')
          .first,
      'x-anx-device': session.deviceId,
      'x-anx-client': 'web',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
  }

  void start() {
    app = AnxCloudApp(dataDir: root.path);
    handle = app.buildHandler();
  }

  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-service-log-');
    start();
    browser = await visit();
  });

  tearDown(() async {
    await app.close();
    root.deleteSync(recursive: true);
  });

  Future<Map> send(
      {String path = 'admin/logs',
      String method = 'GET',
      Map<String, String>? headers,
      Object? body,
      int expected = 200}) async {
    final response = await handle(Request(
        method, Uri.parse('https://localhost/api/$path'),
        headers: headers ?? browser,
        body: body == null ? null : jsonEncode(body)));
    final data = jsonDecode(await response.readAsString());
    expect(response.statusCode, expected, reason: '$method $path $data');
    expect(response.headers['cache-control'], contains('no-store'));
    return data;
  }

  Future<Map> toggle(bool enabled) =>
      send(method: 'PATCH', body: {'enabled': enabled});
  Future<Map> clear() => send(method: 'DELETE', body: {'confirm': true});

  test(
      'live count follows append, disable, clear and an older diagnostics writer',
      () async {
    expect((await send())['total'], 0);
    app.logs.record(LogCategory.service, durationMs: 3);
    expect((await send())['total'], 1);
    expect((await toggle(false))['total'], 1);
    app.logs.record(LogCategory.reading, durationMs: 4);
    expect((await send())['total'], 1);
    final old =
        sqlite3.open(p.join(p.dirname(app.db.dbPath), 'service_log.db'));
    try {
      old.execute(
          'INSERT INTO entries(at_ms,category,status,duration_ms,code) VALUES(0,?,?,5,?)',
          [secret, secret, secret]);
      final page = await send();
      expect(page['total'], 2);
      expect(jsonEncode(page), isNot(contains(secret)));
      expect(page['entries'][0]['code'], 'failed');
    } finally {
      old.dispose();
    }
    expect((await clear())['total'], 0);
    expect((await toggle(true))['enabled'], isTrue);
    app.logs.record(LogCategory.backup, durationMs: 5);
    expect((await send())['total'], 1);
  });

  test('only the current authenticated browser may administer logs', () async {
    final device = await app.auth
        .issueDeviceToken(deviceName: secret, platform: 'android');
    final headers = {
      ...browser,
      'x-anx-device': device.deviceId,
      'authorization': 'Bearer ${device.token}'
    }..remove('cookie');
    final cookie = await app.auth.nativeVisit(
        Request('POST', Uri.parse('https://localhost/api/auth/native-visit'),
            headers: headers),
        device.deviceId);
    final native = {...headers, 'cookie': 'anx_session=$cookie'}
      ..remove('authorization');
    for (final method in ['GET', 'PATCH', 'DELETE']) {
      await send(method: method, headers: {}, expected: 401);
      await send(method: method, headers: headers, expected: 403);
      await send(method: method, headers: native, expected: 403);
      await send(
          method: method,
          headers: {...browser}..remove('x-anx-device'),
          expected: 403);
      await send(
          method: method,
          headers: {...browser, 'x-anx-generation': 'old'},
          expected: 409);
      if (method != 'GET')
        await send(
            method: method,
            headers: {...browser}..remove('x-anx-client'),
            expected: 403);
    }
    await send(method: 'PATCH', body: {'enabled': 'false'}, expected: 400);
    await send(
        method: 'PATCH',
        body: {'enabled': true, 'other': secret},
        expected: 400);
    await send(method: 'DELETE', expected: 400);
    await send(method: 'DELETE', body: {'confirm': false}, expected: 400);
    expect(await send(), empty);
  });

  test(
      'a temporary reading visit cannot administer logs or backups even on a device labelled web',
      () async {
    final device =
        await app.auth.issueDeviceToken(deviceName: secret, platform: 'web');
    final headers = {
      ...browser,
      'x-anx-device': device.deviceId,
      'authorization': 'Bearer ${device.token}',
    }..remove('cookie');
    final cookie = await app.auth.nativeVisit(
        Request('POST', Uri.parse('https://localhost/api/auth/native-visit'),
            headers: headers),
        device.deviceId);
    final native = {
      ...headers,
      'cookie': 'anx_session=$cookie',
      'user-agent': 'Browser'
    }..remove('authorization');
    await send(path: 'books', headers: native);
    await send(headers: native, expected: 403);
    await send(
        method: 'PATCH',
        body: {'enabled': false},
        headers: native,
        expected: 403);
    await send(
        method: 'DELETE',
        body: {'confirm': true},
        headers: native,
        expected: 403);
    await send(path: 'admin/backups', headers: native, expected: 403);
    await send(
        path: 'admin/backups/schedule',
        method: 'PUT',
        headers: native,
        expected: 403);
    await send(
        path: 'admin/backups/example.db',
        method: 'DELETE',
        headers: native,
        expected: 403);
    final current = await send(headers: await visit(agent: 'Anx Reader'));
    expect(current['enabled'], isTrue);
    expect(current['entries'].last['category'], 'library');
  });

  test('a revoked browser cannot finish a pending clear', () async {
    await send(path: 'books');
    final reading = Completer<void>();
    final data = StreamController<List<int>>(onListen: reading.complete);
    final request = handle(Request(
        'DELETE', Uri.parse('https://localhost/api/admin/logs'),
        headers: browser, body: data.stream));
    await reading.future;
    await app.auth.revokeDevice(browser['x-anx-device']!);
    data.add(utf8.encode('{"confirm":true}'));
    await data.close();
    expect((await request).statusCode, 401);
    expect((await send(headers: await visit()))['entries'], hasLength(1));
  });

  test(
      'opening a legacy journal removes its rolling delete trigger without losing entries',
      () async {
    app.logs.record(LogCategory.service, durationMs: 800);
    final path = p.join(p.dirname(app.db.dbPath), 'service_log.db');
    await app.close();
    final old = sqlite3.open(path);
    old.execute('''
      CREATE TRIGGER trim_entries AFTER INSERT ON entries
      BEGIN DELETE FROM entries WHERE id<=NEW.id-300; END;
    ''');
    old.dispose();
    start();
    for (var i = 0; i < 5000; i++) {
      app.logs.record(LogCategory.ocr, durationMs: i);
    }
    final first = await send();
    expect(first['total'], 5001);
    var page = first;
    final ids = <int>{};
    while (true) {
      for (final item in page['entries']) {
        expect(ids.add(item['id']), isTrue);
      }
      if (page['nextBefore'] == null) break;
      page = await send(path: "admin/logs?before=${page['nextBefore']}");
    }
    expect(ids.length, 5001);
    expect(page['entries'].last['durationMs'], 800);
    final deleting = app.logs.clear();
    app.logs.record(LogCategory.backup, durationMs: 11);
    await deleting;
    final remaining = await send();
    expect(remaining['entries'].single['category'], 'backup');
    expect(remaining['total'], 1);
  });

  test('journal pages retain every entry, newest first, outside library sync',
      () async {
    final sequence = app.db.latestSeq;
    for (var i = 0; i < 310; i++) {
      app.logs.record(LogCategory.model, durationMs: i);
    }
    final first = await send();
    final entries = first['entries'] as List;
    expect(first['total'], 310);
    expect(first['sizeBytes'], greaterThan(0));
    app.logs.record(LogCategory.model, durationMs: 310);
    final rest = await send(path: "admin/logs?before=${first['nextBefore']}");
    expect(rest['total'], 311);
    expect(rest['nextBefore'], isNull);
    expect((rest['entries'] as List).map((e) => e['durationMs']),
        List.generate(10, (i) => 9 - i));
    expect(entries, hasLength(300));
    expect(entries.first['durationMs'], 309);
    expect(entries.last['durationMs'], 10);
    expect(entries.first['id'], greaterThan(entries.last['id']));
    expect(app.db.latestSeq, sequence);
    expect(app.db.webRevision, 0);
    expect(await clear(), empty);
    await send(path: "admin/logs?before=${first['nextBefore']}", expected: 409);
    await send(path: 'admin/logs?before=oops', expected: 400);
    expect(await send(), empty);
    await app.close();
    start();
    expect(await send(), empty);
  });

  test(
      'toggle and clear apply across browsers and restart, including background jobs',
      () async {
    expect(await send(), empty);
    await send(path: 'books');
    final second = await visit();
    final initial = await send(headers: second);
    final only = (initial['entries'] as List).single;
    expect(only['category'], 'library');
    expect(only['status'], 'ok');
    expect(only['httpStatus'], 200);
    expect(only['durationMs'], greaterThanOrEqualTo(0));
    expect(only['atMs'], greaterThan(0));
    final off = await toggle(false);
    expect(off, {...initial, 'enabled': false});
    await send(path: 'search?q=$secret');
    app.logs.record(LogCategory.chat, durationMs: 20, code: 'model_429');
    expect(await send(headers: second), off);
    await app.close();
    start();
    await send(path: 'books');
    expect(await send(), off);
    expect(await clear(), {...empty, 'enabled': false});
    expect(await toggle(true), empty);
    app.logs.record(LogCategory.chat, durationMs: 12, cancelled: true);
    await app.close();
    start();
    expect((await send())['entries'].single['status'], 'cancelled');
  });

  test(
      'only allowlisted diagnostics survive HTTP, background and exception paths',
      () async {
    await send(path: 'search?q=$secret&scope=$secret', expected: 400);
    await send(path: 'books/$secret', expected: 404);
    await send(
        path: 'services/test-ai',
        method: 'POST',
        body: {
          'draft': {'apiKey': secret}
        },
        expected: 400);
    final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    upstream.listen((request) async {
      await request.drain<void>();
      await Future<void>.delayed(const Duration(milliseconds: 12));
      request.response
        ..statusCode = 404
        ..write(secret);
      await request.response.close();
    });
    try {
      await send(
          path: 'services/test-search',
          method: 'POST',
          body: {
            'revision': app.servicesConfig.revision,
            'draft': {
              'apiKey': secret,
              'baseUrl': 'http://127.0.0.1:${upstream.port}/$secret',
              'clearApiKey': false
            },
          },
          expected: 424);
    } finally {
      await upstream.close(force: true);
    }
    app.logs.record(LogCategory.model, durationMs: 17, code: 'model_timeout');
    app.logs.record(LogCategory.tool, durationMs: 31, code: 'tool_arguments');
    app.logs.record(LogCategory.tool, durationMs: 4, code: secret);
    await expectLater(
        app.logs.observe(
            Request('POST',
                Uri.parse('https://localhost/api/comics/$secret/translate/42')),
            (_) => throw StateError(secret)),
        throwsStateError);
    final result = await send();
    final entries = result['entries'] as List;
    expect(entries.map((e) => e['category']), [
      'translate',
      'tool',
      'tool',
      'model',
      'search',
      'model',
      'library',
      'search'
    ]);
    expect(entries.every((e) => e['status'] == 'error'), isTrue);
    expect(entries[0]['httpStatus'], 500);
    expect(entries[1]['code'], 'failed');
    expect(entries[2]['message'], contains('工具调用格式'));
    expect(entries[3]['code'], 'model_timeout');
    expect(entries[4]['httpStatus'], 404);
    expect(entries[4]['durationMs'], greaterThanOrEqualTo(10));
    expect(entries[4]['code'], 'search_404');
    for (final private in [
      secret,
      browser['x-anx-device']!,
      browser['cookie']!,
      '/api/'
    ]) {
      expect(jsonEncode(result), isNot(contains(private)));
    }
    await app.close();
    for (final file in Directory('${root.path}/db')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.contains('service_log.db'))) {
      expect(latin1.decode(file.readAsBytesSync()), isNot(contains(secret)));
    }
    start();
    expect(await send(), result);
  });

  test('replacement library does not inherit logs or the previous switch',
      () async {
    await send(path: 'books');
    await toggle(false);
    app.db.setMeta('pending_restore', '1');
    await app.close();
    start();
    await send(expected: 409);
    browser = await visit();
    expect(await send(), empty);
  });

  test('unavailable diagnostics cannot break the book list or a background job',
      () async {
    File('${root.path}/db/service_log.db')
        .writeAsStringSync('damaged database');
    await send(path: 'books');
    app.logs.record(LogCategory.tool, durationMs: 10);
    final failure = await send(expected: 503);
    expect(failure['error'], 'log_unavailable');
    expect(jsonEncode(failure), isNot(contains(root.path)));
    await send(path: 'books');
  });
}
