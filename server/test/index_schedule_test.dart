import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/search/index_schedule.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late Handler handler;
  late Map<String, String> headers;
  late DateTime now;
  late IndexSchedule daily;

  Future<void> start() async {
    app = AnxCloudApp(dataDir: dir.path);
    handler = app.buildHandler();
    final device =
        await app.auth.issueDeviceToken(deviceName: 'fixture', platform: 'web');
    headers = {
      'authorization': 'Bearer ${device.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('index_daily_');
    await start();
    now = DateTime.utc(2026, 12, 30, 18, 57);
    daily = IndexSchedule(app.fts, clock: () => now);
  });
  tearDown(() async {
    daily.stop();
    await daily.idle;
    await app.close();
    await dir.delete(recursive: true);
  });
  Map<String, dynamic> plan(
          {int revision = 0, bool enabled = true, String mode = 'keywords'}) =>
      {
        'revision': revision,
        'time': '03:00',
        'utcOffsetMinutes': 480,
        'enabled': enabled,
        'mode': mode
      };
  Future<Map> send(String path,
      {Object? body, int code = 200, Map<String, String>? auth}) async {
    final res = await handler(Request(body == null ? 'GET' : 'POST',
        Uri.parse('http://localhost/api/search$path'),
        headers: auth ?? headers,
        body: body == null ? null : jsonEncode(body)));
    final data = await res.readAsString();
    expect(res.statusCode, code, reason: data);
    return jsonDecode(data);
  }

  Future<String> add(String key, String text) async {
    final blob = await app.blobStore
        .putBytes(utf8.encode(text), kind: 'book', originalFileName: 'a.txt');
    app.db.registerBlob(blob);
    app.db.db.execute('''
      INSERT OR REPLACE INTO books(book_key,title,file_md5,file_sha256,format,create_time_iso,meta_hlc,progress_update_time_iso,progress_hlc,delete_hlc,server_seq)
      VALUES (?,?,?,?,'txt','','','','','',1)
    ''', [key, '江边来信$key', blob.md5, blob.sha256]);
    return blob.sha256;
  }

  test('a long catch-up scan does not swallow the next daily slot', () async {
    await add('first', '第一轮');
    daily.configure(plan());
    now = DateTime.utc(2026, 12, 31, 18, 59, 59);
    final prior = daily.check();
    now = DateTime.utc(2026, 12, 31, 19, 0, 2);
    await prior;
    expect(daily.status['nextRunMs'],
        DateTime.utc(2026, 12, 31, 19).millisecondsSinceEpoch);
    await daily.check();
    expect(daily.status['nextRunMs'],
        DateTime.utc(2027, 1, 1, 19).millisecondsSinceEpoch);
  });

  test('schedule is off by default, cloud-bound, revision checked and durable',
      () async {
    await send('/schedule', auth: {}, code: 401);
    await send('/schedule',
        body: plan(), auth: {...headers, 'x-anx-generation': 'old'}, code: 409);
    expect((await send('/schedule'))['enabled'], false);
    for (final invalid in [
      {'time': '00:80'},
      {'time': '24:00'},
      {'mode': 'download'},
      {'enabled': 'yes'},
      {'utcOffsetMinutes': 900},
      {'revision': null},
    ]) {
      await send('/schedule', body: {...plan(), ...invalid}, code: 400);
    }
    await send('/reindex', body: {'force': 1}, code: 400);
    final saved = await send('/schedule', body: plan());
    expect(saved['revision'], 1);
    expect(
        saved['nextRunMs'], greaterThan(DateTime.now().millisecondsSinceEpoch));
    expect(
        (DateTime.fromMillisecondsSinceEpoch(saved['nextRunMs'], isUtc: true)
                .add(const Duration(hours: 8)))
            .hour,
        3);
    await send('/schedule', body: plan(enabled: false), code: 409);
    await app.close();
    await start();
    expect(await send('/schedule'), saved);
    final stop =
        await send('/schedule', body: plan(revision: 1, enabled: false));
    expect(stop['enabled'], false);
    expect(stop.containsKey('nextRunMs'), false);
    expect((await send('/schedule'))['revision'], 2);
  });

  test(
      'nothing is indexed by the first search, direct metadata stays fresh and private',
      () async {
    for (var i = 1; i <= 5; i++) {
      await add('k$i', '海棠落雪$i');
    }
    app.db.db.execute("""
      INSERT INTO notes(note_key,book_key,cfi,type,content,chapter,style_hlc,reader_note,reader_note_hlc,reference_hlc,update_time_iso,delete_hlc,server_seq)
       VALUES ('n','k1','here','highlight','笔记正文','一','','微光','','','','',1);
      INSERT INTO ai_sessions(session_id,book_key,title,payload_json,hlc,server_seq)
       VALUES ('s','k1','会话1','{"updatedAt":1,"messages":[{"type":"ai","content":"<think>秘密想法</think>浮云"},{"type":"tool","content":"内部消息"}]}','',1);
    """);
    final before = app.db.db.select('SELECT total_changes() n').single['n'];
    final seen = <String>{};
    for (final offset in [0, 2, 4]) {
      final result = await send('?q=江边&limit=2&offset=$offset');
      expect(result['hasMore'], offset != 4);
      for (final hit in result['hits']) {
        seen.add(hit['bookKey']);
      }
    }
    expect(seen, hasLength(5));
    expect((await send('?q=海棠落雪'))['hits'], isEmpty);
    expect((await send('?q=微光&scope=notes'))['hits'].single['entityKey'], 'n');
    expect((await send('?q=浮云&scope=ai'))['hits'].single['entityKey'], 's');
    expect((await send('?q=内部消息'))['hits'], isEmpty);
    expect((await send('?q=秘密想法'))['hits'], isEmpty);
    expect((await send('?q=微光&bookKey=k2'))['hits'], isEmpty);
    expect(app.db.db.select('SELECT total_changes() n').single['n'], before);
    expect(app.db.db.select('SELECT * FROM fts_passages'), isEmpty);
    expect((await send('/status'))['pendingBooks'], 5);
    expect(app.fts.semantics.running, false);
  });

  test(
      'a single manual book checks its edition and a full incremental scan skips current rows',
      () async {
    final sha = await add('first', '山川湖海');
    await add('second', '日出东方');
    final args = {'background': true, 'bookKey': 'first', 'fileSha256': sha};
    await send('/reindex', body: {...args, 'fileSha256': 'another'}, code: 409);
    expect((await send('/pending'))['books'], hasLength(2));
    await send('/reindex', body: args, code: 202);
    while (app.fts.building) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect((await send('/pending'))['books'].single['bookKey'], 'second');
    expect((await send('?scope=passages&q=山川'))['hits'], hasLength(1));
    expect((await send('?q=日出'))['hits'], isEmpty);
    final resp = await send('/reindex', body: {});
    expect(resp['booksProcessed'], 1);
    expect((await send('/reindex', body: {}))['booksProcessed'], 0);
    expect(
        (await send('/reindex', body: {'force': true}))['booksProcessed'], 2);
    expect((await send('/pending'))['books'], isEmpty);
  });

  test(
      'only due daily runs build changes, at most once per slot, never while off',
      () async {
    await add('unchanged', '首版文本');
    await add('another', '可替换书');
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 2);
    daily.configure(plan());
    expect(daily.status['nextRunMs'],
        DateTime.utc(2026, 12, 30, 19).millisecondsSinceEpoch);
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 2);
    now = DateTime.utc(2026, 12, 30, 19);
    await Future.wait([daily.check(), daily.check()]);
    expect(daily.status['last'], containsPair('keywords', 2));
    expect(daily.status['last']['state'], 'complete');
    expect(app.fts.getStatus()['pendingBooks'], 0);
    final stamp = app.db.db
        .select(
            "SELECT indexed_at_ms n FROM fts_current WHERE book_key='unchanged'")
        .single['n'];
    await add('another', '新版本文字');
    await daily.check();
    expect(app.fts.getStatus()['staleBooks'], 1);
    expect((await send('?q=可替换'))['hits'], isEmpty);
    expect((await send('?q=新版本'))['hits'], isEmpty);
    expect((await send('/pending'))['books'].single['state'], 'stale');
    daily.stop();
    daily = IndexSchedule(app.fts, clock: () => now);
    expect(daily.status['last']['keywords'], 2);
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.status['last']['keywords'], 1);
    expect((await send('?q=新版本'))['hits'], hasLength(1));
    expect(
        app.db.db
            .select(
                "SELECT indexed_at_ms n FROM fts_current WHERE book_key='unchanged'")
            .single['n'],
        stamp);
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.status['last']['keywords'], 0);
    daily.configure(plan(revision: 1, enabled: false));
    await add('third', '手动更新');
    now = now.add(const Duration(days: 2));
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 1);
  });

  test('an empty original is not a successful book or a daily retry', () async {
    await add('empty', '  \n ');
    await add('words', '江南好风景');
    daily.configure(plan());
    now = now.add(const Duration(minutes: 4));
    await daily.check();
    expect(daily.status['last']['keywords'], 1);
    expect(daily.status['last']['state'], 'partial');
    expect(app.fts.getStatus()['emptyBooks'], 1);
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.status['last']['keywords'], 0);
    expect(daily.status['last']['state'], 'complete');
  });

  test(
      'missing semantic model is reported without a download or a keyword substitute',
      () async {
    await add('keep', '尚未建好');
    app.db.setMeta('search_semantic_model', 'off');
    daily.configure(plan(mode: 'semantic'));
    now = now.add(const Duration(minutes: 4));
    await daily.check();
    expect(daily.status['last']['state'], 'modelUnavailable');
    expect(app.fts.getStatus()['pendingBooks'], 1);
    expect(app.fts.semantics.files.downloading, isNull);
    daily.configure(plan(revision: 1, mode: 'both'));
    now = now.add(const Duration(days: 1));
    await daily.check();
    expect(daily.status['last']['state'], 'modelUnavailable');
    expect(daily.status['last']['keywords'], 1);
    expect(app.fts.getStatus()['pendingBooks'], 0);
  });

  test(
      'an overlapping manual build wins, a missed slot resumes incrementally at startup',
      () async {
    await add('lengthy', '山川河流\n' * 5000);
    daily.configure(plan());
    now = now.add(const Duration(minutes: 5));
    final build = app.fts.reindexLibrary();
    await daily.check();
    expect(daily.status['last']['state'], 'busy');
    expect((await build)['booksProcessed'], 1);
    await add('new', '另一册');
    daily.stop();
    now = now.add(const Duration(days: 2));
    daily = IndexSchedule(app.fts, clock: () => now);
    await daily.check();
    expect(daily.status['nextRunMs'], greaterThan(now.millisecondsSinceEpoch));
    expect(app.fts.getStatus()['pendingBooks'], 0);
    expect(daily.status['last']['keywords'], 1);
    expect(daily.status['last']['state'], 'complete');
    await daily.check();
    expect(daily.status['last']['keywords'], 1);
  });

  test('disabling an active job stops at a book boundary and cancels recovery',
      () async {
    for (var n = 0; n < 8; n++) await add('word$n', '山川 $n');
    daily.configure(plan());
    now = now.add(const Duration(minutes: 4));
    final work = daily.check();
    daily.configure(plan(enabled: false, revision: 1));
    await work;
    expect(daily.status['last']['state'], 'interrupted');
    expect(daily.status.containsKey('nextRunMs'), false);
    expect(daily.status.containsKey('dueAtMs'), false);
    final remaining = app.fts.getStatus()['pendingBooks'];
    expect(remaining, greaterThan(0));
    now = now.add(const Duration(days: 2));
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], remaining);
  });

  test('CLI opens stay manual and failed reservations retry only when due',
      () async {
    await add('work', '正文');
    daily.configure(plan());
    now = now.add(const Duration(minutes: 4));
    app.db.db.execute('''
      CREATE TEMP TRIGGER reject_schedule BEFORE INSERT ON server_meta
      WHEN NEW.key = 'search_daily_schedule'
      BEGIN SELECT RAISE(ABORT,'disk full'); END;
    ''');
    await daily.check();
    expect(daily.status['last']['state'], 'failed');
    expect(daily.status['nextRunMs'], now.millisecondsSinceEpoch + 60000);
    app.db.db.execute('DROP TRIGGER reject_schedule');
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 1);
    daily.stop();
    daily = IndexSchedule(app.fts, clock: () => now, serving: false);
    now = now.add(const Duration(days: 3));
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 1);
    daily.start();
    await daily.check();
    expect(app.fts.getStatus()['pendingBooks'], 0);
    expect(daily.status['last']['state'], 'complete');
  });

  test('after a write failure the next pass only retries missing books',
      () async {
    await add('bad', '新的一册');
    await add('good', '旧的一册');
    daily.configure(plan());
    now = now.add(const Duration(minutes: 4));
    app.db.db.execute('''
      CREATE TEMP TRIGGER reject_fts BEFORE INSERT ON fts_book_status
      WHEN NEW.book_key = 'bad'
      BEGIN SELECT RAISE(ABORT,'disk full'); END;
    ''');
    await daily.check();
    expect(daily.status['last']['state'], 'failed');
    expect(daily.status['nextRunMs'], now.millisecondsSinceEpoch + 60000);
    final rows = app.db.db.select('SELECT * FROM fts_current');
    expect(rows.single['book_key'], 'good');
    app.db.db.execute('DROP TRIGGER reject_fts');
    now = now.add(const Duration(minutes: 1));
    await daily.check();
    expect(daily.status['last']['state'], 'complete');
    expect(daily.status['last']['keywords'], 1);
    expect(app.fts.getStatus()['pendingBooks'], 0);
    expect(
        app.db.db
            .select(
                "SELECT indexed_at_ms FROM fts_current WHERE book_key='good'")
            .single['indexed_at_ms'],
        rows.single['indexed_at_ms']);
  });

  test('the timer runs by itself with no HTTP client, then closes cleanly',
      () async {
    await add('timed', '云端准时执行');
    daily.stop();
    final timerStart = DateTime.utc(2026, 12, 30, 18, 59, 59, 960);
    final elapsed = Stopwatch()..start();
    daily =
        IndexSchedule(app.fts, clock: () => timerStart.add(elapsed.elapsed));
    daily.configure(plan());
    for (int i = 0; i < 200 && daily.status['last'] == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await daily.idle;
    expect(daily.status['last']['state'], 'complete');
    expect(app.fts.getStatus()['indexedBooks'], 1);
    daily.stop();
  });
}
