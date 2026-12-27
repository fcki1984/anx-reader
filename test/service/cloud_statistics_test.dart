import 'dart:convert';
import 'dart:io';
import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/dao/reading_time_edit.dart';
import 'package:anx_reader/enums/chart_mode.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../support/cloud_test_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
      'two native libraries and the Web share dated totals, conflicts, trash and clears',
      () async {
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    final root = await Directory.systemTemp.createTemp('anx-statistics-');
    addTearDown(() => root.delete(recursive: true));
    final (server, url) = await startCloudTestServer(root, 'hub');
    addTearDown(() => stopCloudTestServer(server));
    final base = Uri.parse('$url/api/');
    Future<
        ({
          Database db,
          Future<void> Function() sync,
          Map<String, String> headers
        })> open(String platform) async {
      final path = '${root.path}/$platform';
      await Directory('$path/file').create(recursive: true);
      await Directory('$path/cover').create();
      final db = await databaseFactoryFfi.openDatabase('$path/local.db',
          options: OpenDatabaseOptions(
              version: currentDbVersion,
              onCreate: (db, v) async {
                await DBHelper().onUpgradeDatabase(db, 0, v);
                await DBHelper.ensureNoteReferenceColumn(db);
                await DBHelper.ensureFolderOrderColumn(db);
                await DBHelper.ensureBookDeletionColumn(db);
              }));
      addTearDown(db.close);
      final meta = SyncMetaStore(dbPathOverride: '$path/meta.db');
      addTearDown(meta.close);
      final auth = await CloudSyncClient.loginDevice(
          url: url,
          password: cloudTestPassword,
          deviceId: await meta.getOrCreateDeviceId(),
          deviceName: platform,
          platform: platform,
          useCertificateTrust: false);
      final client = CloudSyncClient(
          baseUrl: url,
          token: auth.token,
          deviceId: auth.deviceId,
          libraryId: auth.libraryId,
          generation: auth.generation,
          useCertificateTrust: false);
      addTearDown(client.close);
      Future<void> sync() async {
        final engine = CloudSyncEngine(
            metaStore: meta, resolveBasePath: (name) async => '$path/$name');
        final result = await engine.runSync(
            client: client,
            localDb: db,
            options: CloudSyncOptions(
                syncBookBlobs: false, syncCovers: false, baseDirPath: path));
        expect(result.success, true, reason: result.errorMessage);
      }

      return (
        db: db,
        sync: sync,
        headers: {
          'Authorization': 'Bearer ${auth.token}',
          'X-Anx-Library': auth.libraryId,
          'X-Anx-Generation': auth.generation,
          'Content-Type': 'application/json'
        }
      );
    }

    final phone = await open('android'), pc = await open('windows');
    final headers = phone.headers;
    Future<Map> get(String path) async {
      final response = await http.get(base.resolve(path), headers: headers);
      expect(response.statusCode, 200);
      return jsonDecode(utf8.decode(response.bodyBytes));
    }

    final upload = await http.post(base.resolve('books/import'),
        headers: {...headers, 'x-filename': 'shared.txt'},
        body: utf8.encode('Chapter 1\n${'The opening line. ' * 1800}'));
    expect(upload.statusCode, 201, reason: upload.body);
    final key = jsonDecode(upload.body)['bookKey'];
    final path = 'books/${Uri.encodeComponent(key)}';
    const day = '2026-12-31', next = '2027-01-01';
    for (final type in [
      'highlight',
      'bookmark',
      'thought:v1:user:first',
      'thought:v1:ai:second:first'
    ]) {
      final response = await http.post(base.resolve('$path/notes'),
          headers: headers,
          body: jsonEncode({
            'type': type,
            'color': type == 'bookmark' ? '0.25' : '66CCFF',
            'chapter': 'Chapter 1',
            'cfi': 'epubcfi(/6/2!/4/2/1:0)',
            'content': 'The opening line.',
            if (type.startsWith('thought')) 'readerNote': 'Initial post',
          }));
      expect(response.statusCode, 201, reason: response.body);
    }
    Future<int> bookId(Database db) async =>
        (await db.query('tb_books')).single['id'] as int;
    Future<void> add(Database db, String date, int seconds) async {
      await db.insert('tb_reading_time',
          {'book_id': await bookId(db), 'date': date, 'reading_time': seconds});
    }

    Future<Map<String, int>> totals(Database db) async => {
          for (final r in await db.rawQuery(
              'SELECT date, SUM(reading_time) AS seconds FROM tb_reading_time GROUP BY date'))
            r['date'] as String: r['seconds'] as int
        };
    for (final d in [phone, pc]) {
      await d.sync();
      await add(d.db, day, d == phone ? 120 : 180);
      await d.db.update(
          'tb_notes',
          {
            'reader_note': d == phone ? 'phone' : 'pc',
            'update_time': DateTime.now().toUtc().toIso8601String()
          },
          where: "type='thought:v1:user:first'");
    }
    await add(pc.db, next, 15);
    Future<void> compare(Map expected, {bool deleted = false}) async {
      await phone.sync();
      await pc.sync();
      await phone.sync();
      final stats = await get('statistics?today=$next');
      expect(stats['byDate'], expected);
      expect(stats['activeDays'], expected.length);
      expect(stats['currentStreakDays'], expected.length);
      expect(stats['todaySeconds'], expected[next]);
      expect(stats['totalNotes'], 4);
      expect(stats['annotations'], 2);
      expect(stats['thoughts'], 2);
      expect((stats['byBook'] as Map).length, 1);
      expect((await get(path))['conflictNoteCount'], 1);
      for (final d in [phone, pc]) {
        expect(await totals(d.db), expected);
        expect((await d.db.query('tb_notes')).length, 4);
        expect((await d.db.query(ThoughtConflicts.table)).length, 1);
        expect((await d.db.query('tb_books')).single['is_deleted'],
            deleted ? 1 : 0);
      }
      stdout.writeln(
          'PASS phone, pc and hub $expected, deleted=$deleted, bookmark + mark + two posts, one conflict');
    }

    await compare({day: 300, next: 15});
    final trashed = await http.delete(base.resolve(path), headers: headers);
    expect(trashed.statusCode, 200);
    await compare({day: 300, next: 15}, deleted: true);
    expect((await get('statistics/highlight'))['note'], isNull);
    final restore =
        await http.post(base.resolve('$path/restore'), headers: headers);
    expect(restore.statusCode, 200);
    await compare({day: 300, next: 15});

    var first = 300, second = 15;
    if (Platform.environment['ANX_CLOCK_BROWSER'] == '1') {
      final result = await Process.run('node', [
        'scripts/cloud_browser_statistics.mjs'
      ], environment: {
        'ANX_TEMP_HUB': url,
        'ANX_TEMP_PASSWORD': cloudTestPassword,
        'ANX_TEMP_DIR': root.path
      });
      stdout.writeln(result.stdout);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final updated = (await get('statistics?today=$next'))['byDate'] as Map;
      first = updated[day] as int;
      second = updated[next] as int;
      expect(first, 302);
      expect(second, greaterThanOrEqualTo(24));
      await compare({day: first, next: second});
    }
    // Phone clears what it saw. The PC adds time offline before learning
    // of the deletion. Only those seven new seconds must survive.
    final operation = await ReadingTimeEdit.delete(phone.db,
        bookId: await bookId(phone.db),
        period:
            ReadingPeriod(DateTime(2026, 12, 31), ChartMode.week, day: true),
        expectedSeconds: first);
    await add(pc.db, day, 7);
    await phone.sync();
    expect((await get('statistics?today=$next'))['byDate'], {next: second});
    await compare({day: 7, next: second});
    await operation.undo(phone.db);
    await compare({day: first + 7, next: second});
    final receipt = await http.post(base.resolve('reading-time/period'),
        headers: headers,
        body: jsonEncode({
          'bookKey': key,
          'from': day,
          'to': day,
          'expectedSeconds': first + 7,
          'observedSeq': (await get('statistics'))['latestSeq'],
        }));
    expect(receipt.statusCode, 200, reason: receipt.body);
    await compare({next: second});
    await compare({next: second});
    stdout.writeln('PASS replay, offline addition, native undo and Web clear');
  }, timeout: const Timeout(Duration(minutes: 4)));
}
