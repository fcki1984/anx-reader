import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/service_log.dart';
import 'package:anx_cloud_server/storage/hot_backups.dart';
import 'package:anx_cloud_server/storage/library_backup.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

import '../bin/server.dart' as cli;

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late String inbox, backups;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('hot_backups_');
    inbox = p.join(dir.path, 'inbox');
    backups = p.join(dir.path, 'backups');
    app = AnxCloudApp(dataDir: dir.path, importDir: inbox);
  });
  tearDown(() async {
    await app.close();
    await dir.delete(recursive: true);
  });

  if (Platform.environment['ANX_MAINTENANCE_CHECK'] case final String script) {
    test('browser maintenance', () async {
      Directory(inbox).createSync();
      File(p.join(inbox, '云库维护样书.txt'))
        ..writeAsStringSync('第一章 测试\n这是一本用于检查扫描和导入的临时文字样书。\n' * 24)
        ..setLastModifiedSync(
            DateTime.now().subtract(const Duration(minutes: 1)));
      await app.db.createHotBackup(backups);
      app.logs.configure(level: LogLevel.debug);
      app.logs.record(LogCategory.search,
          durationMs: 101,
          operation: LogOperation.scheduleIndex,
          level: LogLevel.warning,
          code: 'index_partial');
      await app.logs.observe(
          Request('POST', Uri.parse('https://localhost/api/ai/chat/stream')),
          (_) {
        app.logs.record(LogCategory.model,
            durationMs: 101,
            level: LogLevel.debug,
            operation: LogOperation.modelHeaders,
            httpStatus: 200);
        app.logs.record(LogCategory.search,
            durationMs: 643,
            operation: LogOperation.lookup,
            code: 'search_429');
        app.logs.record(LogCategory.chat,
            durationMs: 2100, operation: LogOperation.chat, httpStatus: 200);
        return Response.ok('');
      });
      app.logs.configure(level: LogLevel.info);
      final session = await app.auth.createWebSession(
          deviceName: 'Maintenance test', userAgent: 'synthetic browser');
      final server = await io.serve(app.buildHandler(), '127.0.0.1', 0);
      try {
        final result = await Process.run('node', [
          script
        ], environment: {
          'ANX_MAINTENANCE_ORIGIN': 'http://127.0.0.1:${server.port}',
          'ANX_MAINTENANCE_SESSION': session.sessionToken,
        });
        print(result.stdout);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      } finally {
        await server.close(force: true);
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
  late Handler handler;
  late Map<String, String> headers;
  Future<void> start() async {
    handler = app.buildHandler();
    final device =
        await app.auth.createWebSession(deviceName: 'admin', userAgent: 'test');
    headers = {
      'cookie': 'anx_session=${device.sessionToken}',
      'x-anx-device': device.deviceId,
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'x-anx-client': 'web',
    };
  }

  Future<Map> request(String method, String path,
      {int code = 200, Map<String, String>? auth, Object? body}) async {
    final response = await handler(Request(
        method, Uri.parse('http://localhost/api/admin/$path'),
        headers: auth ?? headers,
        body: body == null ? null : jsonEncode(body)));
    final data = await response.readAsString();
    expect(response.statusCode, code, reason: '$path $data');
    expect(data, isNot(contains(dir.path)));
    return jsonDecode(data);
  }

  Map<String, dynamic> plan(
          {int revision = 0, int count = 2, bool enabled = true}) =>
      {
        'revision': revision,
        'enabled': enabled,
        'maxCount': count,
        'time': '03:00',
        'utcOffsetMinutes': 480
      };

  test('catch-up finishing after the next daily time keeps the newly due slot',
      () async {
    var now = DateTime.utc(2027, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    addTearDown(daily.close);
    daily.configure(plan());
    now = DateTime.utc(2027, 1, 2, 18, 59, 59);
    final prior = daily.check();
    now = DateTime.utc(2027, 1, 2, 19, 0, 2);
    await prior;
    expect(daily.schedule['nextRunMs'],
        DateTime.utc(2027, 1, 2, 19).millisecondsSinceEpoch);
    await daily.check();
    expect((await daily.list()).length, 2);
    expect(daily.schedule['nextRunMs'],
        DateTime.utc(2027, 1, 3, 19).millisecondsSinceEpoch);
  });

  test('resuming a restored schedule does not rotate away newer snapshots',
      () async {
    var now = DateTime.utc(2027, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    daily.configure(plan(count: 1));
    now = DateTime.utc(2027, 1, 1, 19);
    await daily.check();
    final first =
        File(p.join(backups, (await daily.list()).single['fileName']));
    daily.configure(plan(revision: 1, count: 2));
    now = DateTime.utc(2027, 1, 2, 19);
    await daily.check();
    final future =
        File(p.join(backups, (await daily.list()).first['fileName']));
    await daily.close();
    expect(first.existsSync(), isTrue);
    expect(future.existsSync(), isTrue);
    final path = app.db.dbPath;
    await app.close();
    await first.copy(path);
    app = AnxCloudApp(dataDir: dir.path);
    now = DateTime.utc(2027, 1, 1, 19, 0, 10);
    final restored = HotBackups(app.db, clock: () => now);
    addTearDown(restored.close);
    await restored.check();
    expect(restored.schedule['last']['state'], 'success');
    expect(future.existsSync(), isTrue);
  });

  test('a damaged pending snapshot cannot satisfy a lost receipt', () async {
    var now = DateTime.utc(2027, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    daily.configure(plan(count: 2));
    now = DateTime.utc(2027, 1, 1, 19);
    await daily.check();
    final good = File(p.join(backups, (await daily.list()).single['fileName']));
    now = now.add(const Duration(days: 1));
    final running = daily.check();
    final receipt = app.db.getMeta('hot_backup_schedule');
    await running;
    final path = p.join(backups, (await daily.list()).first['fileName']);
    await daily.close();
    // Damage an unrelated data page while leaving server_meta readable.
    final copy = sqlite3.open(path);
    late final int at;
    try {
      copy.execute(
          'CREATE TABLE synthetic(n); INSERT INTO synthetic VALUES(1); PRAGMA wal_checkpoint(TRUNCATE);');
      final page = copy
          .select("SELECT rootpage FROM sqlite_schema WHERE name='synthetic'")
          .single[0] as int;
      at = (page - 1) * (copy.select('PRAGMA page_size').single[0] as int);
    } finally {
      copy.dispose();
    }
    final file = File(path).openSync(mode: FileMode.append);
    try {
      file.setPositionSync(at);
      file.writeByteSync(255);
    } finally {
      file.closeSync();
    }
    app.db.setMeta('hot_backup_schedule', receipt);
    now = now.add(const Duration(seconds: 3));
    final resumed = HotBackups(app.db, clock: () => now);
    addTearDown(resumed.close);
    await resumed.check();
    expect(resumed.schedule['last']['state'], 'success');
    final latest = (await resumed.list()).first;
    expect(latest['createdAtMs'], now.millisecondsSinceEpoch);
    expect(good.existsSync(), isTrue);
  });

  test('only a bound owner Web visit can list, configure and delete', () async {
    await start();
    final device = await app.auth
        .issueDeviceToken(deviceName: 'native', platform: 'android');
    final native = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-device': device.deviceId,
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    app.db.setMeta('latest_seq', '29');
    final manual = await request('POST', 'backup', auth: native);
    expect(manual['latestSeq'], 29);
    final name = manual['fileName'];
    for (final (method, path) in [
      ('GET', 'backups'),
      ('PUT', 'backups/schedule'),
      ('DELETE', 'backups/$name')
    ]) {
      await request(method, path, auth: {}, code: 401);
      await request(method, path, auth: native, code: 403);
      await request(method, path,
          auth: {...headers}..remove('x-anx-device'), code: 403);
      await request(method, path,
          auth: {...headers, 'x-anx-device': 'other'}, code: 409);
      await request(method, path,
          auth: {...headers, 'x-anx-generation': 'old'}, code: 409);
      if (method != 'GET')
        await request(method, path,
            auth: {...headers}..remove('x-anx-client'), code: 403);
    }
    expect(File(p.join(backups, name)).existsSync(), true);
    expect((await request('GET', 'backups'))['schedule']['enabled'], false);
  });

  test(
      'validates daily time and retention, detects stale edits, survives restart',
      () async {
    await start();
    final original = await request('GET', 'backups');
    expect(original['backups'], isEmpty);
    expect(original['schedule'], {
      'revision': 0,
      'enabled': false,
      'time': '03:00',
      'utcOffsetMinutes': 0,
      'maxCount': 7
    });
    for (final invalid in [
      {'enabled': 'true'},
      {'time': '3:00'},
      {'time': '24:00'},
      {'time': '01:61'},
      {'utcOffsetMinutes': -721},
      {'utcOffsetMinutes': 841},
      {'maxCount': 0},
      {'maxCount': 3.5},
      {'revision': null},
    ]) {
      final result = await request('PUT', 'backups/schedule',
          body: {...plan(), ...invalid}, code: 400);
      expect(result['error'], 'invalid_schedule');
    }
    final saved = await request('PUT', 'backups/schedule', body: plan());
    expect(saved['revision'], 1);
    expect(
        saved['nextRunMs'], greaterThan(DateTime.now().millisecondsSinceEpoch));
    expect(
        DateTime.fromMillisecondsSinceEpoch(saved['nextRunMs'], isUtc: true)
            .hour,
        19);
    expect(
        (await request('PUT', 'backups/schedule',
            body: plan(enabled: false), code: 409))['error'],
        'schedule_changed');
    await app.close();
    app = AnxCloudApp(dataDir: dir.path);
    await start();
    expect((await request('GET', 'backups'))['schedule'], saved);
    final disabled = await request('PUT', 'backups/schedule',
        body: plan(revision: 1, enabled: false, count: 730));
    expect(disabled, plan(revision: 2, enabled: false, count: 730));
  });

  test('shows legacy and manual snapshots and deletes only one exact file',
      () async {
    await start();
    final legacy = await app.db.createHotBackup(backups);
    final oldName = p.basename(legacy.path);
    final manual = await request('POST', 'backup',
        auth: {...headers}..remove('x-anx-device'));
    final name = manual['fileName'];
    final rows = (await request('GET', 'backups'))['backups'] as List;
    expect(rows.map((e) => e['fileName']), [name, oldName]);
    expect(rows.map((e) => e['type']), ['manual', 'legacy']);
    expect(rows.first['sizeBytes'], manual['sizeBytes']);
    expect(rows.last['sizeBytes'], legacy.lengthSync());
    expect(rows.first['createdAtMs'],
        greaterThanOrEqualTo(rows.last['createdAtMs']));
    expect((await request('DELETE', 'backups/$name'))['ok'], true);
    expect(File(p.join(backups, name)).existsSync(), false);
    expect(legacy.existsSync(), true);
    expect((await request('DELETE', 'backups/$name', code: 404))['error'],
        'backup_missing');
    await request('DELETE', 'backups/$oldName');
    expect(legacy.existsSync(), false);
    expect((await request('GET', 'backups'))['backups'], isEmpty);
  });

  test('never follows links or accepts an unrelated copy, directory or path',
      () async {
    await start();
    final ours = await app.db.createHotBackup(backups);
    final foreign = AnxCloudApp(dataDir: p.join(dir.path, 'foreign'));
    final other = await foreign.db.createHotBackup(backups);
    await foreign.close();
    final alias = Link(p.join(backups, 'anx_cloud_2002-02-02T00-00-00-000Z.db'))
      ..createSync(ours.path);
    final corrupt =
        File(p.join(backups, 'anx_cloud_2003-02-02T00-00-00-000Z.db'))
          ..writeAsStringSync('invalid');
    final nested =
        Directory(p.join(backups, 'anx_cloud_2004-02-02T00-00-00-000Z.db'))
          ..createSync();
    final disguise = await ours.copy(
        p.join(backups, 'anx_cloud_scheduled_2005-02-02T00-00-00-000Z.db'));
    final untouched = [other, alias, corrupt, nested, disguise];
    for (final entry in untouched) {
      await request('DELETE', 'backups/${p.basename(entry.path)}', code: 404);
      expect(entry.existsSync(), true);
    }
    for (final path in [
      '../db/anx_cloud.db',
      r'..\db\anx_cloud.db',
      'anx_cloud.db',
      'anything.db'
    ]) {
      await request('DELETE', 'backups/${Uri.encodeComponent(path)}',
          code: 400);
    }
    expect((await request('GET', 'backups'))['backups'], hasLength(1));
    expect(ours.existsSync(), true);
    final relocated =
        await Directory(backups).rename(p.join(dir.path, 'outside'));
    Link(backups).createSync(relocated.path);
    for (final (method, path) in [
      ('POST', 'backup'),
      ('GET', 'backups'),
      ('DELETE', 'backups/${p.basename(ours.path)}')
    ]) {
      expect(
          (await request(method, path, code: 500))['error'], 'backup_failed');
    }
    expect(
        File(p.join(relocated.path, p.basename(ours.path))).existsSync(), true);
  });
  test('one daily slot, with deletion only after a new scheduled copy is safe',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18, 59);
    final daily = HotBackups(app.db, clock: () => now, logs: app.logs);
    addTearDown(daily.close);
    final legacy = await app.db.createHotBackup(backups);
    final cold = p.join(backups, 'full');
    await LibraryBackup.create(app.db, cold);
    final impostor = legacy.copySync(
        p.join(backups, 'anx_cloud_scheduled_2019-01-01T00-00-00-000Z.db'));
    final manual = await daily.create();
    final live = p.join(backups, manual['fileName']);
    expect(daily.configure(plan())['nextRunMs'],
        DateTime.utc(2021, 1, 1, 19).millisecondsSinceEpoch);
    Future<List<String>> scheduled() async => [
          for (final row in await daily.list())
            if (row['type'] == 'scheduled') row['fileName'] as String,
        ];
    await daily.check();
    expect(await scheduled(), isEmpty);
    now = DateTime.utc(2021, 1, 1, 19);
    await Future.wait([daily.check(), daily.check()]);
    await daily.check();
    expect(daily.schedule['last'],
        {'atMs': now.millisecondsSinceEpoch, 'state': 'success'});
    final first = (await scheduled()).single;
    for (int i = 0; i < 2; i++) {
      now = now.add(const Duration(days: 1));
      await daily.check();
    }
    final before = await scheduled();
    expect(before, hasLength(2));
    expect(before, isNot(contains(first)));
    expect(before.first, contains('2021-01-03T19-00-00'));
    daily.configure(plan(revision: 1, count: 1));
    expect(await scheduled(), before,
        reason: 'Reducing the limit does not delete anything immediately.');
    await daily.create();
    expect(await scheduled(), before,
        reason: 'Manual runs do not rotate files.');
    // Refuse to replace an unexpected existing target. Neither the old valid
    // snapshots nor that file may be lost, even with a lower limit.
    final collision =
        File(p.join(backups, 'anx_cloud_scheduled_2021-01-04T19-00-00-000Z.db'))
          ..writeAsStringSync('reserved');
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.schedule['last']['state'], 'failed');
    expect((app.logs.snapshot()['entries'] as List).first['status'], 'error');
    expect(collision.readAsStringSync(), 'reserved');
    expect(await scheduled(), before);
    expect(
        Directory(backups)
            .listSync()
            .where((e) => p.basename(e.path).startsWith('.snapshot-')),
        isEmpty);
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.schedule['last']['state'], 'success');
    expect(
        (app.logs.snapshot()['entries'] as List).first['category'], 'backup');
    expect((app.logs.snapshot()['entries'] as List).first['status'], 'ok');
    expect((await scheduled()).single, contains('2021-01-05T19-00-00'));
    expect(File(live).existsSync(), true);
    expect(legacy.existsSync(), true);
    expect(impostor.existsSync(), true);
    expect(File(p.join(cold, 'manifest.json')).existsSync(), true);
    expect(File(p.join(cold, 'db', 'anx_cloud.db')).existsSync(), true);
    expect((await daily.list()).map((e) => e['type']),
        unorderedEquals(['legacy', 'scheduled', 'manual', 'manual']));
    daily.configure(plan(revision: 2, enabled: false));
    now = now.add(const Duration(days: 7));
    await daily.check();
    expect((await scheduled()).single, contains('2021-01-05T19-00-00'));
  });

  test(
      'restart catches up once without a browser and never replays reserved work',
      () async {
    final old = HotBackups(app.db, clock: () => DateTime.utc(2019, 1, 1));
    old.configure(plan());
    await old.close();
    await app.close();
    app = AnxCloudApp(dataDir: dir.path);
    expect(Directory(backups).existsSync(), false,
        reason: 'CLI opens do not start a timer');
    app.buildHandler();
    app.buildHandler();
    Map snapshot() => jsonDecode(app.db.getMeta('hot_backup_schedule'));
    for (int i = 0; i < 500 && snapshot()['last']?['state'] != 'success'; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final completed = snapshot();
    expect(completed['last']['state'], 'success');
    expect(completed['nextRunMs'],
        greaterThan(DateTime.now().millisecondsSinceEpoch));
    expect(Directory(backups).listSync(), hasLength(1));
    // Simulate process loss after reserving the next day and publishing a copy.
    completed['last']['state'] = 'running';
    app.db.setMeta('hot_backup_schedule', jsonEncode(completed));
    await app.close();
    app = AnxCloudApp(dataDir: dir.path);
    await start();
    final result = await request('GET', 'backups');
    expect(result['schedule']['last']['state'], 'interrupted');
    expect(result['schedule']['nextRunMs'], completed['nextRunMs']);
    expect(result['backups'], hasLength(1));
    expect(result['backups'][0]['type'], 'scheduled');
    await request('DELETE', 'backups/${result["backups"][0]["fileName"]}');
    expect((await request('GET', 'backups'))['backups'], isEmpty);
  });

  test(
      'a failed reservation never starts a copy and is retried once storage recovers',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    addTearDown(daily.close);
    final saved = daily.configure(plan());
    app.db.db.execute('''
      CREATE TEMP TRIGGER reject_reservation BEFORE INSERT ON server_meta
      WHEN NEW.key = 'hot_backup_schedule'
      BEGIN SELECT RAISE(ABORT,'storage full'); END;
    ''');
    now = DateTime.utc(2021, 1, 1, 19);
    await daily.check();
    expect(daily.schedule['last']['state'], 'failed');
    expect(jsonDecode(app.db.getMeta('hot_backup_schedule')), saved);
    expect(await daily.list(), isEmpty);
    app.db.db.execute('DROP TRIGGER reject_reservation');
    now = now.add(const Duration(minutes: 1));
    await daily.check();
    expect(daily.schedule['last']['state'], 'success');
    expect(await daily.list(), hasLength(1));
  });

  test('CLI creates a manual snapshot without waking an overdue schedule',
      () async {
    final daily = HotBackups(app.db, clock: () => DateTime.utc(2019, 1, 1));
    final saved = daily.configure(plan());
    await daily.close();
    await cli.main(['--data-dir', dir.path, 'backup']);
    expect(jsonDecode(app.db.getMeta('hot_backup_schedule')), saved);
    expect((await daily.list()).single['type'], 'manual');
  });

  test(
      'manual overlap defers one scheduled backup and the manual copy survives',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    addTearDown(daily.close);
    daily.configure(plan());
    now = DateTime.utc(2021, 1, 1, 19);
    final manual = daily.create();
    await daily.check();
    expect(daily.schedule['last']['state'], 'busy');
    await manual;
    await daily.check();
    expect((await daily.list()).single['type'], 'manual');
    now = DateTime.fromMillisecondsSinceEpoch(daily.schedule['nextRunMs'],
        isUtc: true);
    await Future.wait([daily.check(), daily.check()]);
    expect(daily.schedule['last']['state'], 'success');
    expect((await daily.list()).map((b) => b['type']), ['scheduled', 'manual']);
    expect(daily.schedule.containsKey('dueAtMs'), false);
  });

  test(
      'a failed copy survives restart, retries progressively, and can be disabled',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    var daily = HotBackups(app.db, clock: () => now);
    addTearDown(() => daily.close());
    daily.configure(plan());
    final blocker = File(backups)..writeAsStringSync('reserved');
    now = DateTime.utc(2021, 1, 1, 19);
    await daily.check();
    expect(daily.schedule['last']['state'], 'failed');
    final due = daily.schedule['dueAtMs'];
    expect(daily.schedule['nextRunMs'], due + 60000);
    await daily.close();
    daily = HotBackups(app.db, clock: () => now);
    now = now.add(const Duration(minutes: 1));
    await daily.check();
    expect(daily.schedule['nextRunMs'], due + 180000);
    expect(blocker.readAsStringSync(), 'reserved');
    blocker.deleteSync();
    now = now.add(const Duration(minutes: 2));
    await daily.check();
    expect((await daily.list()).single['type'], 'scheduled');
    final manual = daily.create();
    now = now.add(const Duration(days: 1));
    await daily.check();
    await manual;
    expect(daily.schedule['last']['state'], 'busy');
    daily.configure(plan(enabled: false, revision: 1));
    now = now.add(const Duration(days: 2));
    await daily.check();
    expect(await daily.list(), hasLength(2));
    expect(daily.schedule.containsKey('dueAtMs'), false);
  });

  test('a published database survives a lost receipt and is not republished',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    var daily = HotBackups(app.db, clock: () => now);
    addTearDown(() => daily.close());
    daily.configure(plan());
    app.db.db.execute(r'''
      CREATE TEMP TRIGGER reject_saved BEFORE INSERT ON server_meta
      WHEN NEW.key = 'hot_backup_schedule' AND json_extract(NEW.value,'$.last.state')='success'
      BEGIN SELECT RAISE(ABORT,'storage full'); END;
    ''');
    now = DateTime.utc(2021, 1, 1, 19);
    await daily.check();
    final name = (await daily.list()).single['fileName'];
    expect(daily.schedule['last']['state'], 'failed');
    app.db.db.execute('DROP TRIGGER reject_saved');
    await daily.close();
    now = now.add(const Duration(minutes: 1));
    daily = HotBackups(app.db, clock: () => now);
    await daily.check();
    expect((await daily.list()).single['fileName'], name);
    expect(daily.schedule['last']['state'], 'success');
  });

  test('after a longer outage a lost receipt never satisfies a later day',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    var daily = HotBackups(app.db, clock: () => now);
    addTearDown(() => daily.close());
    daily.configure(plan());
    now = DateTime.utc(2021, 1, 1, 19);
    await daily.check();
    final name = (await daily.list()).single['fileName'];
    await daily.close();
    app.db.setMeta(
        'hot_backup_schedule',
        jsonEncode({
          ...daily.schedule,
          'snapshotName': name,
          'last': {'state': 'running', 'atMs': now.millisecondsSinceEpoch},
          'nextRunMs': now.millisecondsSinceEpoch,
          'dueAtMs': now.millisecondsSinceEpoch,
        }));
    now = now.add(const Duration(days: 7));
    daily = HotBackups(app.db, clock: () => now);
    await daily.check();
    expect(
        (await daily.list()).first['createdAtMs'], now.millisecondsSinceEpoch);
    expect(daily.schedule['last']['state'], 'success');
    expect(daily.schedule.containsKey('snapshotName'), false);
  });

  test('turning off a running backup keeps that copy but cancels future slots',
      () async {
    var now = DateTime.utc(2021, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    addTearDown(daily.close);
    daily.configure(plan());
    now = DateTime.utc(2021, 1, 1, 19);
    final pass = daily.check();
    expect(daily.schedule['last']['state'], 'running');
    daily.configure(plan(enabled: false, revision: 1));
    await pass;
    expect(daily.schedule['last']['state'], 'success');
    expect(daily.schedule['enabled'], false);
    expect(daily.schedule.containsKey('nextRunMs'), false);
    expect(daily.schedule.containsKey('dueAtMs'), false);
    now = now.add(const Duration(days: 7));
    await daily.check();
    expect(await daily.list(), hasLength(1));
  });

  test(
      'during a scheduled snapshot requests and WAL writes continue, shutdown waits',
      () async {
    await start();
    var now = DateTime.utc(2021, 1, 1, 18);
    final daily = HotBackups(app.db, clock: () => now);
    addTearDown(daily.close);
    daily.configure(plan());
    app.db.db.execute(
        'CREATE TABLE synthetic (payload BLOB); INSERT INTO synthetic VALUES (zeroblob(16777216))');
    now = DateTime.utc(2021, 1, 1, 19);
    final pending = daily.check();
    expect(daily.schedule['last']['state'], 'running');
    await expectLater(daily.create(), throwsA(BackupError.busy));
    await expectLater(daily.delete('other.db'), throwsA(BackupError.busy));
    expect(() => daily.configure(plan(revision: 1)), throwsA(BackupError.busy));
    int writes = 0, reads = 0;
    while (daily.schedule['last']['state'] == 'running') {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      if (!Directory(backups).existsSync() ||
          !Directory(backups)
              .listSync()
              .whereType<Directory>()
              .any((entry) => p.basename(entry.path).startsWith('.snapshot-')))
        continue;
      await app.db.writeTxn(() => app.db.setMeta('during_copy', '${++writes}'));
      final response = await handler(Request(
          'GET', Uri.parse('http://localhost/api/books'),
          headers: headers));
      expect(response.statusCode, 200);
      await response.readAsString();
      if (daily.schedule['last']['state'] == 'running') reads++;
      if (reads >= 2) break;
    }
    await daily.close();
    expect(daily.schedule['last']['state'], 'success');
    await pending;
    expect(writes, greaterThan(0));
    expect(reads, greaterThan(0));
    expect(app.db.getMeta('during_copy'), '$writes');
    final file = Directory(backups).listSync().single;
    final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
    try {
      expect(
          db.select('SELECT length(payload) AS n FROM synthetic').single['n'],
          16777216);
      expect(db.select('PRAGMA integrity_check').single.values.first, 'ok');
      expect(db.select('SELECT 1 FROM web_sessions'), isEmpty);
      expect(db.select('SELECT 1 FROM devices WHERE revoked_at_ms IS NULL'),
          isEmpty);
    } finally {
      db.dispose();
    }
  });
}
