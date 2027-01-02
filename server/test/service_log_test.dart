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
    'level': 'INFO',
    'capacityMb': 10,
    'segments': 0,
    'activeBytes': 0,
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

  test('legacy rows and disabled setting survive a real pre-upgrade schema',
      () async {
    final path = p.join(p.dirname(app.db.dbPath), 'service_log.db');
    final generation = app.db.generation;
    await app.close();
    final old = sqlite3.open(path);
    old.execute('''
      CREATE TABLE settings(generation TEXT PRIMARY KEY,enabled INTEGER NOT NULL);
      CREATE TABLE entries(id INTEGER PRIMARY KEY, at_ms INTEGER NOT NULL, category TEXT NOT NULL,
        status TEXT NOT NULL, duration_ms INTEGER NOT NULL, http_status INTEGER, code TEXT);
      INSERT INTO entries VALUES (6,10,'search','ok',3,200,NULL),
        (7,11,'chat','cancelled',90,NULL,NULL),(8,12,'tool','error',15,429,'search_429');
    ''');
    old.execute('INSERT INTO settings VALUES (?,0)', [generation]);
    old.dispose();
    start();
    await send(path: 'books');
    final history = await send();
    expect(history['level'], 'OFF');
    expect(history['capacityMb'], 10);
    expect(history['total'], 3);
    expect(history['entries'].map((e) => e['level']),
        ['ERROR', 'WARNING', 'INFO']);
    expect(history['entries'].first['id'], 8);
    await app.close();
    start();
    expect(await send(), history);
    expect((await send(method: 'PATCH', body: {'level': 'WARNING'}))['entries'],
        hasLength(2));
  });

  test('upgrade preserves a larger journal and sizes its initial quota to fit',
      () async {
    final path = p.join(p.dirname(app.db.dbPath), 'service_log.db');
    final generation = app.db.generation;
    await app.close();
    final old = sqlite3.open(path);
    old.execute('''
      CREATE TABLE settings(generation TEXT PRIMARY KEY,enabled INTEGER NOT NULL);
      CREATE TABLE entries(id INTEGER PRIMARY KEY, at_ms INTEGER NOT NULL, category TEXT NOT NULL,
        status TEXT NOT NULL, duration_ms INTEGER NOT NULL, http_status INTEGER, code TEXT);
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<160000)
      INSERT INTO entries(at_ms,category,status,duration_ms,code)
        SELECT 1700000000000+i,'search','error',i,'search_timeout' FROM n;
    ''');
    old.execute('INSERT INTO settings VALUES (?,1)', [generation]);
    old.dispose();
    start();
    final history = await send();
    expect(history['total'], 160000);
    expect(history['sizeBytes'], greaterThan(10 * 1024 * 1024));
    expect(history['capacityMb'], history['segments']);
    expect(history['level'], 'INFO');
  });

  test('a late writer cannot reset a replacement library or expose its history',
      () async {
    final stale = ServiceLog(app.db);
    final lazy = ServiceLog(app.db);
    addTearDown(stale.close);
    addTearDown(lazy.close);
    stale.record(LogCategory.service, durationMs: 3);
    app.db.setMeta('pending_restore', '1');
    await app.close();
    start();
    browser = await visit();
    await send(path: 'books');
    final current = await send();
    for (final writer in [stale, lazy]) {
      writer.record(LogCategory.chat, durationMs: 12);
      expect(writer.snapshot, throwsA(isA<LogChanged>()));
      expect(() => writer.configure(level: LogLevel.off),
          throwsA(isA<LogChanged>()));
      await expectLater(writer.clear(), throwsA(isA<LogChanged>()));
      expect(await send(), current);
    }
  });

  test(
      'an interrupted clear hides the old ranges immediately and finishes on reopen',
      () async {
    final other = ServiceLog(app.db);
    addTearDown(other.close);
    await send();
    final path = p.join(p.dirname(app.db.dbPath), 'service_log.db');
    final sql = sqlite3.open(path);
    addTearDown(sql.dispose);
    sql.execute('''
      WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<5000)
      INSERT INTO entries(at_ms,category,status,duration_ms) SELECT i,'chat','ok',i FROM n;
    ''');
    expect(other.snapshot()['total'], 5000);
    final clearing = app.logs.clear();
    expect(other.snapshot()['entries'], isEmpty);
    other.record(LogCategory.search, durationMs: 8);
    app.logs.close();
    await expectLater(clearing, throwsA(isA<LogChanged>()));
    expect(
        sql.select('SELECT count(*) FROM entries').single[0], greaterThan(1));
    await app.close();
    start();
    expect((await send())['entries'].single['category'], 'search');
    expect(sql.select('SELECT count(*) FROM entries').single[0], 1);
  });

  test(
      'one threshold controls appends and reads across connections, OFF shows hidden history',
      () async {
    final second = ServiceLog(app.db);
    addTearDown(second.close);
    Future<Map> level(String value) =>
        send(method: 'PATCH', body: {'level': value});
    void writeLevels() {
      second.record(LogCategory.service, level: LogLevel.debug, durationMs: 1);
      second.record(LogCategory.service, durationMs: 2);
      second.record(LogCategory.chat, durationMs: 3, cancelled: true);
      second.record(LogCategory.model, durationMs: 4, code: 'model_timeout');
    }

    await level('DEBUG');
    writeLevels();
    final first = await send();
    expect(first['entries'].map((e) => e['level']),
        ['ERROR', 'WARNING', 'INFO', 'DEBUG']);
    final since = "admin/logs?since=${first['revision']}.DEBUG.10";
    expect(await send(path: since), {'unchanged': true});
    for (final (label, count) in [
      ('INFO', 3),
      ('WARNING', 2),
      ('ERROR', 1),
      ('OFF', 0)
    ]) {
      final current = await level(label);
      expect(current['entries'],
          hasLength(count == 0 ? current['total'] : count * (4 - count)));
      writeLevels();
      final next = await send(path: since);
      expect(next['total'], current['total'] + count);
      expect(next['entries'], hasLength(current['entries'].length + count));
      expect(second.snapshot()['level'], label);
    }
    expect((await send())['total'], 10);
    expect((await level('ERROR'))['entries'], hasLength(4));
    await clear();
    expect((await level('OFF'))['total'], 0);
    for (final invalid in [
      {},
      {'level': 'WARN'},
      {'level': 'off'},
      {'level': null},
      {'level': true},
      {'enabled': true, 'level': 'DEBUG'},
      {'capacityMb': 0},
      {'capacityMb': -1},
      {'capacityMb': 1.5},
      {'capacityMb': '2'},
      {'capacityMb': null},
      {'level': 'INFO', 'capacityMb': 0}
    ]) {
      await send(method: 'PATCH', body: invalid, expected: 400);
    }
    expect((await send())['level'], 'OFF');
    await send(path: 'admin/logs?trace=$secret', expected: 400);
  });

  test(
      '1 MiB segments rotate only on overflow, shrink by whole segments and reuse pages',
      () async {
    await send(method: 'PATCH', body: {'capacityMb': 2});
    final sql =
        sqlite3.open(p.join(p.dirname(app.db.dbPath), 'service_log.db'));
    addTearDown(sql.dispose);
    void insert(int count) {
      sql.execute('''
        WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<?)
        INSERT INTO entries(at_ms,category,status,duration_ms,code)
        SELECT i,'search','error',i,'search_timeout' FROM n
      ''', [count]);
    }

    int pages() => sql.select('PRAGMA page_count').single[0] as int;
    int earliest() =>
        sql.select('SELECT min(id) FROM entries').single[0] as int;
    insert(20000);
    final first = await send();
    expect(first['total'], 20000);
    expect(first['segments'], 2);
    final segments = sql.select('SELECT * FROM segments ORDER BY first_id');
    expect(segments.first['bytes'], inInclusiveRange(1048400, 1048576));
    expect(earliest(), 1);
    insert(15000);
    final next = await send();
    expect(earliest(), segments.last['first_id']);
    expect(next['segments'], 2);
    expect(next['sizeBytes'], lessThanOrEqualTo(2 * 1024 * 1024));
    expect(next['total'], 35000 - segments.first['count']);
    final active = sql
        .select('SELECT * FROM segments ORDER BY first_id DESC LIMIT 1')
        .single;
    final reduced = await send(method: 'PATCH', body: {'capacityMb': 1});
    expect(reduced['segments'], 1);
    expect(reduced['sizeBytes'], active['bytes']);
    expect(reduced['total'], active['count']);
    expect(earliest(), active['first_id']);
    final highWater = pages();
    insert(100000);
    expect(pages(), lessThanOrEqualTo(highWater + 10));
    expect((await send())['segments'], 1);
    expect((await send())['total'],
        sql.select('SELECT count(*) FROM entries').single[0]);
    await send(path: "admin/logs?before=${first['nextBefore']}", expected: 409);
    await app.close();
    start();
    expect((await send())['capacityMb'], 1);
  });

  test(
      'trace is generated per turn, isolated through concurrent jobs, paged in chronological order',
      () async {
    final resumes = Completer<void>();
    Future<Response> turn(int id) => app.logs.observe(
            Request(
                'POST',
                Uri.parse(
                    'https://localhost/api/ai/chat/stream?sessionId=$secret')),
            (_) async {
          app.logs.record(LogCategory.tool, durationMs: id);
          await resumes.future;
          app.logs.record(LogCategory.chat, durationMs: id);
          return Response.ok('');
        });
    final first = turn(1);
    final second = turn(2);
    resumes.complete();
    await Future.wait([first, second]);
    final rows = (await send())['entries'] as List;
    expect(rows, hasLength(4));
    expect(rows.every((r) => r['related'] == true), isTrue);
    expect(rows.map((r) => r['trace']).toSet(), hasLength(2));
    expect(jsonEncode(rows), isNot(contains(secret)));
    final trace = rows.first['trace'];
    final report = await send(path: 'admin/logs?trace=$trace');
    expect(report['entries'].map((r) => r['category']), ['tool', 'chat']);
    expect(
        report['entries']
            .every((r) => r['durationMs'] == rows.first['durationMs']),
        isTrue);
    await app.logs.observe(
        Request('POST', Uri.parse('https://localhost/api/ai/chat/stream')),
        (_) {
      for (int i = 0; i < 305; i++) {
        app.logs.record(LogCategory.chat, durationMs: i);
      }
      return Response.ok('');
    });
    final longTrace = (await send())['entries'].first['trace'];
    final page = await send(path: 'admin/logs?trace=$longTrace');
    expect(page['entries'].first['durationMs'], 0);
    final more = await send(
        path: "admin/logs?trace=$longTrace&before=${page['nextBefore']}");
    expect(more['entries'].first['durationMs'], 300);
    expect(more['entries'].last['durationMs'], 304);
  });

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
    final sizeBeforeClear = File(path).lengthSync();
    final deleting = app.logs.clear();
    app.logs.record(LogCategory.backup, durationMs: 11);
    await deleting;
    final remaining = await send();
    expect(remaining['entries'].single['category'], 'backup');
    expect(remaining['total'], 1);
    expect(File(path).lengthSync(), lessThan(sizeBeforeClear));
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
    expect(off, {...initial, 'enabled': false, 'level': 'OFF'});
    await send(path: 'search?q=$secret');
    app.logs.record(LogCategory.chat, durationMs: 20, code: 'model_429');
    expect(await send(headers: second), off);
    await app.close();
    start();
    await send(path: 'books');
    expect(await send(), off);
    expect(await clear(), {...empty, 'enabled': false, 'level': 'OFF'});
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
                Uri.parse('https://localhost/api/translate?private=$secret')),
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
    expect(entries[6]['operation'], '读取书籍信息');
    expect(entries[6]['httpStatus'], 404);
    expect(entries[6]['message'], contains('资源'));
    expect(entries[7]['code'], 'invalid_search');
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
