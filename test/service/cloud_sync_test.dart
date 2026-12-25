import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_client.dart';
import 'package:anx_reader/service/sync/cloud/cloud_sync_engine.dart';
import 'package:anx_reader/service/sync/v2/reading_time_checkpoint.dart';
import 'package:anx_reader/service/sync/v2/sync_meta_store.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_merger.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_models.dart';
import 'package:anx_reader/service/sync/v2/sync_v2_report.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/thought_versions.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _TestDevice {
  _TestDevice({
    required this.name,
    required this.rootDir,
    required this.db,
    required this.metaStore,
    required this.client,
  });

  final String name;
  final Directory rootDir;
  final Database db;
  final SyncMetaStore metaStore;
  final CloudSyncClient client;

  Future<CloudSyncResult> sync({
    bool syncBookBlobs = true,
    bool syncCovers = true,
    bool allowComicFiles = false,
  }) {
    final engine = CloudSyncEngine(
      metaStore: metaStore,
      resolveBasePath: (rel) async => p.join(rootDir.path, rel),
    );
    return engine.runSync(
      client: client,
      localDb: db,
      options: CloudSyncOptions(
        syncBookBlobs: syncBookBlobs,
        syncCovers: syncCovers,
        allowComicFiles: allowComicFiles,
        baseDirPath: rootDir.path,
      ),
    );
  }

  Future<void> dispose() async {
    client.close();
    await metaStore.close();
    await db.close();
  }
}

Future<Database> _openLocalLibraryDb(String dbPath) async {
  sqfliteFfiInit();
  return databaseFactoryFfi.openDatabase(
    dbPath,
    options: OpenDatabaseOptions(
      version: currentDbVersion,
      singleInstance: false,
      onCreate: (db, version) async {
        await DBHelper().onUpgradeDatabase(db, 0, version);
        await DBHelper.ensureNoteReferenceColumn(db);
        await DBHelper.ensureFolderOrderColumn(db);
        await DBHelper.ensureBookDeletionColumn(db);
      },
    ),
  );
}

Future<int> _pickFreePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<void> _waitForServerReady(String baseUrl) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (DateTime.now().isBefore(deadline)) {
    try {
      final res = await http
          .get(Uri.parse('$baseUrl/api/health'))
          .timeout(const Duration(seconds: 2));
      if (res.statusCode == 200) return;
    } catch (_) {}
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  throw StateError('Anx Cloud test server did not become ready in time');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late Directory serverTempDir;
  late Process serverProcess;
  late String serverUrl;
  const masterPassword = 'test-master-password-21';

  setUpAll(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    sqfliteFfiInit();
    serverTempDir = await Directory.systemTemp.createTemp('anx_cloud_m2_srv_');
    final dataDir = p.join(serverTempDir.path, 'data');
    final serverDir = p.join(Directory.current.path, 'server');
    final port = await _pickFreePort();
    serverUrl = 'http://127.0.0.1:$port';

    // Initialize master password hash using the real Dart server CLI.
    final initRes = await Process.run(
      'dart',
      [
        'run',
        'bin/server.dart',
        '--data-dir',
        dataDir,
        'init-auth',
        '--password',
        masterPassword,
      ],
      workingDirectory: serverDir,
    );
    expect(
      initRes.exitCode,
      0,
      reason: 'init-auth failed: ${initRes.stdout}\n${initRes.stderr}',
    );

    // Start the real Anx Cloud Dart server on loopback.
    serverProcess = await Process.start(
      'dart',
      [
        'run',
        'bin/server.dart',
        '--data-dir',
        dataDir,
        'serve',
        '--host',
        '127.0.0.1',
        '--port',
        '$port',
      ],
      workingDirectory: serverDir,
    );
    serverProcess.stdout.drain<void>();
    serverProcess.stderr.drain<void>();
    await _waitForServerReady(serverUrl);
  });

  tearDownAll(() async {
    serverProcess.kill(ProcessSignal.sigterm);
    await serverProcess.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        serverProcess.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    if (serverTempDir.existsSync()) {
      await serverTempDir.delete(recursive: true);
    }
  });

  Future<_TestDevice> createDevice(String name, String platform) async {
    final root = await Directory.systemTemp.createTemp('anx_cloud_dev_$name');
    await Directory(p.join(root.path, 'file')).create(recursive: true);
    await Directory(p.join(root.path, 'cover')).create(recursive: true);
    final db = await _openLocalLibraryDb(p.join(root.path, 'app_database.db'));
    final meta = SyncMetaStore(dbPathOverride: p.join(root.path, 'sync_meta.db'));
    await meta.setDeviceName(name);
    final devId = await meta.getOrCreateDeviceId();

    final login = await CloudSyncClient.loginDevice(
      url: serverUrl,
      password: masterPassword,
      deviceId: devId,
      deviceName: name,
      platform: platform,
      useCertificateTrust: false,
    );
    final client = CloudSyncClient(
      baseUrl: login.baseUrl,
      token: login.token,
      deviceId: login.deviceId,
      libraryId: login.libraryId,
      useCertificateTrust: false,
    );
    return _TestDevice(
      name: name,
      rootDir: root,
      db: db,
      metaStore: meta,
      client: client,
    );
  }

  Future<void> destroyDevice(_TestDevice dev) async {
    await dev.dispose();
    if (dev.rootDir.existsSync()) {
      await dev.rootDir.delete(recursive: true);
    }
  }

  test('1. Empty-client first pull, progress round-trip, and ProgressJumpNotice',
      () async {
    final android = await createDevice('Pixel-9', 'android');
    final windows = await createDevice('ThinkPad-X1', 'windows');
    try {
      // Seed 1 book + cover on Android.
      final bookBytes = utf8.encode('FAKE-EPUB-CONTENT-BOOK-1');
      final bookMd5 = md5.convert(bookBytes).toString();
      final coverBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3];
      await File(p.join(android.rootDir.path, 'file', 'dune.epub'))
          .writeAsBytes(bookBytes);
      await File(p.join(android.rootDir.path, 'cover', 'dune.png'))
          .writeAsBytes(coverBytes);

      final now = DateTime.now().toUtc().toIso8601String();
      await android.db.insert('tb_books', {
        'title': 'Dune',
        'cover_path': 'cover/dune.png',
        'file_path': 'file/dune.epub',
        'last_read_position': 'epubcfi(/6/6!/4/2/1:0)',
        'reading_percentage': 0.35,
        'author': 'Frank Herbert',
        'is_deleted': 0,
        'description': 'Arrakis',
        'rating': 5.0,
        'group_id': 0,
        'file_md5': bookMd5,
        'create_time': now,
        'update_time': now,
      });

      final r1 = await android.sync();
      expect(r1.success, isTrue);
      expect(r1.remotePushed, isTrue);
      expect(r1.booksUploaded, 1);
      expect(r1.coversUploaded, 1);

      // Fresh empty Windows client pulls full library + cover automatically,
      // while keeping the book file on-demand (not downloaded yet).
      final r2 = await windows.sync();
      expect(r2.success, isTrue);
      expect(r2.localDbChanged, isTrue);
      expect(r2.coversDownloaded, 1);

      final winBooks = await windows.db.query('tb_books');
      expect(winBooks.length, 1);
      expect(winBooks.first['title'], 'Dune');
      expect(winBooks.first['reading_percentage'], closeTo(0.35, 1e-6));
      expect(
        File(p.join(windows.rootDir.path, 'cover', 'dune.png')).existsSync(),
        isTrue,
      );
      expect(
        File(p.join(windows.rootDir.path, 'file', 'dune.epub')).existsSync(),
        isFalse,
        reason: 'Book file must remain on-demand until explicitly downloaded',
      );

      // Windows advances reading progress to 72% and syncs.
      await windows.db.update(
        'tb_books',
        {
          'last_read_position': 'epubcfi(/6/14!/4/8/1:0)',
          'reading_percentage': 0.72,
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [winBooks.first['id']],
      );
      final r3 = await windows.sync();
      expect(r3.success, isTrue);
      expect(r3.remotePushed, isTrue);

      // Android syncs and receives the updated 72% progress + ProgressJumpNotice.
      final r4 = await android.sync();
      expect(r4.success, isTrue);
      expect(r4.localDbChanged, isTrue);

      final andBooks = await android.db.query('tb_books');
      expect(andBooks.first['reading_percentage'], closeTo(0.72, 1e-6));
      expect(andBooks.first['last_read_position'], 'epubcfi(/6/14!/4/8/1:0)');

      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: bookMd5,
        filePath: 'file/dune.epub',
        title: 'Dune',
      );
      final notice = await android.metaStore.takeProgressNotice(bookKey);
      expect(notice, isNotNull);
      expect(notice!.previousPercentage, closeTo(0.35, 1e-6));
      expect(notice.syncedPercentage, closeTo(0.72, 1e-6));
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
    }
  });

  test('2. Real-time SSE event pushed from Web API triggers instant pull',
      () async {
    final android = await createDevice('Pixel-SSE', 'android');
    final webSim = await createDevice('Chrome-Web', 'web');
    CloudSseSubscription? sub;
    try {
      await android.sync();
      final initialSeq =
          int.tryParse(await android.metaStore.getKv(CloudSyncEngine.kvLastSeq) ?? '') ??
              0;

      final eventCompleter = Completer<CloudSseEvent>();
      sub = android.client.subscribeEvents(
        since: initialSeq,
        onEvent: (event) {
          if (!eventCompleter.isCompleted) eventCompleter.complete(event);
        },
      );
      // Allow SSE handshake to attach.
      await Future<void>.delayed(const Duration(milliseconds: 250));

      // Simulate Web Reader PATCH /api/books/<bookKey>/progress.
      final books = await webSim.client.listBooks();
      expect(books, isNotEmpty);
      final targetKey = books.first.record.bookKey;

      final patchRes = await http.patch(
        Uri.parse(
          '$serverUrl/api/books/${Uri.encodeComponent(targetKey)}/progress',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'lastReadPosition': 'epubcfi(/6/18!/4/2/1:0)',
          'readingPercentage': 0.88,
        }),
      );
      expect(patchRes.statusCode, 200);

      final sseEvent =
          await eventCompleter.future.timeout(const Duration(seconds: 5));
      expect(sseEvent.sourceDevice, webSim.client.deviceId);
      expect(sseEvent.changes.first['bookKey'], targetKey);

      final syncRes = await android.sync(syncBookBlobs: false, syncCovers: false);
      expect(syncRes.success, isTrue);
      final rows = await android.db.query(
        'tb_books',
        where: 'title = ?',
        whereArgs: ['Dune'],
      );
      expect(rows.first['reading_percentage'], closeTo(0.88, 1e-6));
    } finally {
      sub?.close();
      await destroyDevice(android);
      await destroyDevice(webSim);
    }
  });

  test(
      '3. 250-book bandwidth benchmark: single progress sync <= 2 requests & < 2 KB',
      () async {
    final android = await createDevice('Pixel-250', 'android');
    final windows = await createDevice('Win-250', 'windows');
    try {
      final now = DateTime.now().toUtc().toIso8601String();
      await android.db.transaction((txn) async {
        final batch = txn.batch();
        for (var i = 0; i < 250; i++) {
          final fakeMd5 = md5.convert(utf8.encode('bench-book-$i')).toString();
          batch.insert('tb_books', {
            'title': 'Benchmark Book #$i',
            'cover_path': '',
            'file_path': 'file/bench_$i.epub',
            'last_read_position': 'epubcfi(/6/2!/4/2/1:0)',
            'reading_percentage': 0.10,
            'author': 'Author $i',
            'is_deleted': 0,
            'description': 'Book $i',
            'rating': 4.0,
            'group_id': 0,
            'file_md5': fakeMd5,
            'create_time': now,
            'update_time': now,
          });
        }
        await batch.commit(noResult: true);
      });

      // Baseline full sync for both clients (settle initial default themes/groups).
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await windows.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );

      final winBefore = await windows.db.query('tb_books');
      expect(winBefore.length, greaterThanOrEqualTo(250));

      // Now reset traffic counters and update ONLY 1 book's reading progress.
      android.client.resetTrafficMetrics();
      windows.client.resetTrafficMetrics();

      await android.db.update(
        'tb_books',
        {
          'last_read_position': 'epubcfi(/6/42!/4/6/1:12)',
          'reading_percentage': 0.64,
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'title = ?',
        whereArgs: ['Benchmark Book #123'],
      );

      final pushRes =
          await android.sync(syncBookBlobs: false, syncCovers: false);
      expect(pushRes.success, isTrue);
      expect(pushRes.remotePushed, isTrue);
      // ignore: avoid_print
      print(
        '[250-book benchmark] push: ${android.client.requestCount} reqs, '
        'sent=${android.client.bytesSent}B, recv=${android.client.bytesReceived}B, '
        'total=${android.client.totalBytes}B',
      );
      expect(
        android.client.requestCount,
        lessThanOrEqualTo(2),
        reason: 'Expected <= 2 HTTP requests for single-book delta push',
      );
      expect(
        android.client.totalBytes,
        lessThan(2048),
        reason:
            'Expected < 2 KB total wire payload, got ${android.client.totalBytes} B',
      );

      final pullRes =
          await windows.sync(syncBookBlobs: false, syncCovers: false);
      expect(pullRes.success, isTrue);
      expect(pullRes.localDbChanged, isTrue);
      // ignore: avoid_print
      print(
        '[250-book benchmark] pull: ${windows.client.requestCount} reqs, '
        'sent=${windows.client.bytesSent}B, recv=${windows.client.bytesReceived}B, '
        'total=${windows.client.totalBytes}B',
      );
      expect(windows.client.requestCount, 1);
      expect(
        windows.client.totalBytes,
        lessThan(1500),
        reason:
            'Expected < 1.5 KB pull payload, got ${windows.client.totalBytes} B',
      );

      final updated = await windows.db.query(
        'tb_books',
        where: 'title = ?',
        whereArgs: ['Benchmark Book #123'],
      );
      expect(updated.first['reading_percentage'], closeTo(0.64, 1e-6));
      expect(updated.first['last_read_position'], 'epubcfi(/6/42!/4/6/1:12)');
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
    }
  });

  test('4. Offline thought conflict preserved & resolved across 3 ends',
      () async {
    final android = await createDevice('Pixel-Note', 'android');
    final windows = await createDevice('Win-Note', 'windows');
    final webSim = await createDevice('Web-Note', 'web');
    try {
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      final andDune = (await android.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      final now = DateTime.now().toUtc().toIso8601String();
      final noteIdA = await android.db.insert('tb_notes', {
        'book_id': andDune['id'],
        'content': 'Fear is the mind-killer.',
        'cfi': 'epubcfi(/6/8!/4/10/1:0)',
        'chapter': 'Chapter 1',
        'type': 'thought:t1',
        'color': '66CCFF',
        'reader_note': 'Initial thought',
        'create_time': now,
        'update_time': now,
      });

      // Sync initial thought to both clients.
      expect(
        (await android.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      expect(
        (await windows.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );
      final winNotes = await windows.db.query(
        'tb_notes',
        where: 'cfi = ?',
        whereArgs: ['epubcfi(/6/8!/4/10/1:0)'],
      );
      expect(winNotes.length, 1);
      final noteIdB = winNotes.first['id'] as int;

      // Offline concurrent edits on Android and Windows.
      await android.db.update(
        'tb_notes',
        {
          'reader_note': 'Android offline draft',
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [noteIdA],
      );
      await windows.db.update(
        'tb_notes',
        {
          'reader_note': 'Windows offline draft',
          'update_time': DateTime.now().toUtc().toIso8601String(),
        },
        where: 'id = ?',
        whereArgs: [noteIdB],
      );

      // Both sync → server & both clients must preserve BOTH heads as a conflict.
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      await android.sync(syncBookBlobs: false, syncCovers: false);

      final conflictsA = await android.db.query(ThoughtConflicts.table);
      final conflictsB = await windows.db.query(ThoughtConflicts.table);
      expect(conflictsA.length, 1);
      expect(conflictsB.length, 1);
      final tvA = ThoughtVersions.fromJson(
        jsonDecode(conflictsA.first['versions'] as String) as Map,
      );
      expect(tvA.pending, isTrue);
      expect(
        tvA.heads.values.toSet(),
        containsAll({'Android offline draft', 'Windows offline draft'}),
      );

      // Web lists notes, sees conflict, and resolves it via /api/notes/<key>/resolve-conflict.
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: andDune['file_md5'] as String?,
        filePath: andDune['file_path'] as String,
        title: 'Dune',
      );
      final noteKey = SyncKeyBuilder.noteKey(
        bookKey: bookKey,
        type: 'thought:t1',
        cfi: 'epubcfi(/6/8!/4/10/1:0)',
        createTimeIso: now,
        content: 'Fear is the mind-killer.',
      );
      final resolveRes = await http.post(
        Uri.parse(
          '$serverUrl/api/notes/${Uri.encodeComponent(noteKey)}/resolve-conflict',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({'readerNote': 'Merged final thought'}),
      );
      expect(resolveRes.statusCode, 200);

      // Both native clients pull the resolution and clear their conflict table.
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      expect(await android.db.query(ThoughtConflicts.table), isEmpty);
      expect(await windows.db.query(ThoughtConflicts.table), isEmpty);
      final finalA = await android.db
          .query('tb_notes', where: 'id = ?', whereArgs: [noteIdA]);
      final finalB = await windows.db
          .query('tb_notes', where: 'id = ?', whereArgs: [noteIdB]);
      expect(finalA.first['reader_note'], 'Merged final thought');
      expect(finalB.first['reader_note'], 'Merged final thought');
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
      await destroyDevice(webSim);
    }
  });

  test('5. Reading time G-Counter accumulation & checkpoint crash recovery',
      () async {
    final android = await createDevice('Pixel-RT', 'android');
    final windows = await createDevice('Win-RT', 'windows');
    final webSim = await createDevice('Web-RT', 'web');
    try {
      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);

      final duneA = (await android.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      final duneB = (await windows.db
              .query('tb_books', where: 'title = ?', whereArgs: ['Dune']))
          .first;
      const day = '2026-12-25';

      await android.db.insert('tb_reading_time', {
        'book_id': duneA['id'],
        'date': day,
        'reading_time': 120,
      });
      await windows.db.insert('tb_reading_time', {
        'book_id': duneB['id'],
        'date': day,
        'reading_time': 180,
      });

      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: duneA['file_md5'] as String?,
        filePath: duneA['file_path'] as String,
        title: 'Dune',
      );
      final webRt = await http.post(
        Uri.parse(
          '$serverUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time',
        ),
        headers: {
          'Authorization': 'Bearer ${webSim.client.token}',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'date': day,
          'deltaSeconds': 60,
          'idempotencyKey': 'web-rt-test-1',
        }),
      );
      expect(webRt.statusCode, 200);

      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      await android.sync(syncBookBlobs: false, syncCovers: false);

      Future<int> readDayTotal(Database db, int bookId) async {
        final rows = await db.query(
          'tb_reading_time',
          where: 'book_id = ? AND date = ?',
          whereArgs: [bookId, day],
        );
        return rows.fold<int>(
          0,
          (sum, r) => sum + ((r['reading_time'] as num?)?.toInt() ?? 0),
        );
      }

      expect(await readDayTotal(android.db, duneA['id'] as int), 360);
      expect(await readDayTotal(windows.db, duneB['id'] as int), 360);

      // Simulate crash leaving a pending ReadingTimeCheckpoint while sync_meta
      // still lags behind, plus 45s of new reading on Android.
      final counters = await android.metaStore.loadAllReadingTimeCounters();
      final applied = await android.metaStore.loadAppliedReadingTotals();
      final restoreGen = await android.metaStore.restoreGeneration;
      await android.db.transaction((txn) async {
        await ReadingTimeCheckpoint.record(
          txn,
          SyncV2MergeOutcome(
            books: const {},
            notes: const {},
            groups: const {},
            tags: const {},
            bookTags: const {},
            themes: const {},
            readingTimeByDevice: counters,
            mergedReadingTotals: applied,
            progressNotices: const [],
            localDbChanged: true,
            booksUpdatedCount: 0,
            notesUpdatedCount: 0,
            readingTimeCellsUpdated: 1,
          ),
          await android.metaStore.getOrCreateDeviceId(),
          restoreGen,
          const [],
        );
      });
      // Corrupt appliedTotals downward to prove recover() restores them before diffing.
      await android.metaStore.saveReadingTimeState(
        countersByDevice: counters,
        appliedTotals: {SyncKeyBuilder.readingTimeKey(bookKey, day): 120},
      );
      // Now add 45 real seconds locally.
      await android.db.insert('tb_reading_time', {
        'book_id': duneA['id'],
        'date': day,
        'reading_time': 45,
      });

      await android.sync(syncBookBlobs: false, syncCovers: false);
      await windows.sync(syncBookBlobs: false, syncCovers: false);
      expect(await readDayTotal(android.db, duneA['id'] as int), 405);
      expect(await readDayTotal(windows.db, duneB['id'] as int), 405);
    } finally {
      await destroyDevice(android);
      await destroyDevice(windows);
      await destroyDevice(webSim);
    }
  });

  test('6. SHA-256 blob dedup upload (0-byte match) & on-demand verified download',
      () async {
    final uploader = await createDevice('Uploader', 'android');
    final downloader = await createDevice('Downloader', 'windows');
    final deduper = await createDevice('Deduper', 'android');
    try {
      final payload =
          List<int>.generate(4096, (i) => (i * 37 + 13) & 0xFF);
      final expectedSha = sha256.convert(payload).toString();
      final expectedMd5 = md5.convert(payload).toString();

      await File(p.join(uploader.rootDir.path, 'file', 'dedup.epub'))
          .writeAsBytes(payload);
      final now = DateTime.now().toUtc().toIso8601String();
      await uploader.db.insert('tb_books', {
        'title': 'Dedup Novel',
        'cover_path': '',
        'file_path': 'file/dedup.epub',
        'last_read_position': '',
        'reading_percentage': 0.0,
        'author': 'Author',
        'is_deleted': 0,
        'description': '',
        'rating': 0.0,
        'group_id': 0,
        'file_md5': expectedMd5,
        'create_time': now,
        'update_time': now,
      });

      final upRes = await uploader.sync(syncCovers: false);
      expect(upRes.success, isTrue);
      expect(upRes.booksUploaded, 1);

      // Downloader syncs metadata; downloads on-demand by SHA-256 & verifies bytes.
      final dlMetaRes =
          await downloader.sync(syncBookBlobs: false, syncCovers: false);
      expect(dlMetaRes.success, isTrue);
      final blobs = await CloudSyncEngine.loadCachedBookBlobs(downloader.metaStore);
      final bookKey = SyncKeyBuilder.bookKey(
        fileMd5: expectedMd5,
        filePath: 'file/dedup.epub',
        title: 'Dedup Novel',
      );
      expect(blobs[bookKey]?.fileSha256, expectedSha);

      final destPath = p.join(downloader.rootDir.path, 'file', 'dedup.epub');
      expect(File(destPath).existsSync(), isFalse);
      await downloader.client.downloadBlob(
        sha256Hex: expectedSha,
        destPath: destPath,
      );
      expect(await File(destPath).readAsBytes(), payload);

      // Third client imports a different book row with identical bytes -> 0-byte dedup!
      await File(p.join(deduper.rootDir.path, 'file', 'copy_of_dedup.epub'))
          .writeAsBytes(payload);
      await deduper.db.insert('tb_books', {
        'title': 'Dedup Novel Copy',
        'cover_path': '',
        'file_path': 'file/copy_of_dedup.epub',
        'last_read_position': '',
        'reading_percentage': 0.0,
        'author': 'Author',
        'is_deleted': 0,
        'description': '',
        'rating': 0.0,
        'group_id': 0,
        'file_md5': '',
        'create_time': now,
        'update_time': now,
      });
      // First sync pulls existing blobs, then uploads/dedups our new local book.
      final dedupRes = await deduper.sync(syncCovers: false);
      expect(dedupRes.success, isTrue);
      expect(dedupRes.booksDeduplicated, 1);
      expect(dedupRes.booksUploaded, 0);
    } finally {
      await destroyDevice(uploader);
      await destroyDevice(downloader);
      await destroyDevice(deduper);
    }
  });

  test('7. Revoking device token immediately returns 401 and halts sync & SSE',
      () async {
    final admin = await createDevice('Admin-Dev', 'windows');
    final victim = await createDevice('Revoked-Dev', 'android');
    CloudSseSubscription? victimSub;
    try {
      expect(
        (await victim.sync(syncBookBlobs: false, syncCovers: false)).success,
        isTrue,
      );

      // Admin lists devices and revokes victim.
      final devices = await admin.client.listDevices();
      expect(devices.any((d) => d.deviceId == victim.client.deviceId), isTrue);
      await admin.client.revokeDevice(victim.client.deviceId);

      // Victim's next sync immediately fails with SyncFailure.access (401).
      final failRes =
          await victim.sync(syncBookBlobs: false, syncCovers: false);
      expect(failRes.success, isFalse);
      expect(failRes.failure, SyncFailure.access);

      // Victim's SSE subscription triggers onAuthRevoked immediately.
      final revokedCompleter = Completer<void>();
      victimSub = victim.client.subscribeEvents(
        since: 0,
        onEvent: (_) {},
        onAuthRevoked: () {
          if (!revokedCompleter.isCompleted) revokedCompleter.complete();
        },
      );
      await revokedCompleter.future.timeout(const Duration(seconds: 5));
    } finally {
      victimSub?.close();
      await destroyDevice(admin);
      await destroyDevice(victim);
    }
  });
}
