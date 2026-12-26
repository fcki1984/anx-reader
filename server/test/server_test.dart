import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/import/anx_dir_importer.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List _buildMinimalEpub({
  required String title,
  required String author,
  String bodyText = 'Hello from Anx Cloud EPUB.',
}) {
  final archive = Archive();
  void addStr(String name, String text) {
    final bytes = utf8.encode(text);
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  }

  addStr('mimetype', 'application/epub+zip');
  addStr(
    'META-INF/container.xml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles>
    <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
  </rootfiles>
</container>''',
  );
  addStr(
    'OEBPS/content.opf',
    '''<?xml version="1.0" encoding="UTF-8"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="uid">urn:uuid:anx-test-epub</dc:identifier>
    <dc:title>$title</dc:title>
    <dc:creator>$author</dc:creator>
    <dc:language>zh</dc:language>
    <dc:description>Test EPUB description</dc:description>
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
  </manifest>
  <spine>
    <itemref idref="ch1"/>
  </spine>
</package>''',
  );
  addStr(
    'OEBPS/nav.xhtml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
  <head><title>TOC</title></head>
  <body><nav epub:type="toc"><ol><li><a href="ch1.xhtml">第一章</a></li></ol></nav></body>
</html>''',
  );
  addStr(
    'OEBPS/ch1.xhtml',
    '''<?xml version="1.0" encoding="UTF-8"?>
<html xmlns="http://www.w3.org/1999/xhtml">
  <head><title>第一章</title></head>
  <body><h1>第一章</h1><p>$bodyText</p></body>
</html>''',
  );
  // Minimal 1x1 PNG bytes
  final png = Uint8List.fromList([
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
    0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
    0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
    0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
    0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
    0x44, 0xAE, 0x42, 0x60, 0x82,
  ]);
  archive.addFile(ArchiveFile('OEBPS/cover.png', png.length, png));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

void main() {
  late Directory tempDir;
  late AnxCloudApp app;
  late HttpServer server;
  late String baseUrl;

  setUp(() async {
    tempDir = Directory.systemTemp.createTempSync('anx_cloud_srv_test_');
    app = AnxCloudApp(dataDir: p.join(tempDir.path, 'data'));
    await app.auth.setMasterPassword('SuperSecretPass123!');
    server = await shelf_io.serve(app.buildHandler(), '127.0.0.1', 0);
    baseUrl = 'http://127.0.0.1:${server.port}';
  });

  tearDown(() async {
    await server.close(force: true);
    await app.close();
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('auth: cookie CSRF guard, device token issuance, revocation, and rate limit',
      () async {
    // Unauthenticated API rejected
    final unauth = await http.get(Uri.parse('$baseUrl/api/books'));
    expect(unauth.statusCode, 401);

    // Web Cookie login
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'password': 'SuperSecretPass123!', 'mode': 'web'}),
    );
    expect(loginRes.statusCode, 200);
    final rawCookie = loginRes.headers['set-cookie']!;
    expect(rawCookie, contains('anx_session='));
    expect(rawCookie, contains('HttpOnly'));
    final cookiePair = rawCookie.split(';').first;

    // Cookie GET works
    final meRes = await http.get(
      Uri.parse('$baseUrl/api/auth/me'),
      headers: {'cookie': cookiePair},
    );
    expect(meRes.statusCode, 200);

    // Cookie POST without X-Anx-Client rejected (CSRF defense)
    final csrfBlocked = await http.post(
      Uri.parse('$baseUrl/api/tags'),
      headers: {'cookie': cookiePair, 'content-type': 'application/json'},
      body: jsonEncode({'name': 'CSRF'}),
    );
    expect(csrfBlocked.statusCode, 403);

    // Cookie POST with X-Anx-Client: web succeeds
    final csrfAllowed = await http.post(
      Uri.parse('$baseUrl/api/tags'),
      headers: {
        'cookie': cookiePair,
        'x-anx-client': 'web',
        'content-type': 'application/json',
      },
      body: jsonEncode({'name': '科幻'}),
    );
    expect(csrfAllowed.statusCode, 201);

    // Issue device Bearer token & revoke immediately
    final devLogin = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'Pixel 9',
        'platform': 'android',
      }),
    );
    expect(devLogin.statusCode, 200);
    final devBody = jsonDecode(devLogin.body) as Map<String, dynamic>;
    final devId = devBody['deviceId'] as String;
    final token = devBody['token'] as String;
    expect(token, startsWith('anx_dev_'));

    final devOk = await http.get(
      Uri.parse('$baseUrl/api/sync/status'),
      headers: {'authorization': 'Bearer $token'},
    );
    expect(devOk.statusCode, 200);

    // Revoke device from Web session -> Bearer token immediately returns 401
    final revokeRes = await http.delete(
      Uri.parse('$baseUrl/api/devices/$devId'),
      headers: {'cookie': cookiePair, 'x-anx-client': 'web'},
    );
    expect(revokeRes.statusCode, 200);

    final devRevoked = await http.get(
      Uri.parse('$baseUrl/api/sync/status'),
      headers: {'authorization': 'Bearer $token'},
    );
    expect(devRevoked.statusCode, 401);

    // Rate limit after 5 bad passwords
    for (var i = 0; i < 5; i++) {
      final bad = await http.post(
        Uri.parse('$baseUrl/api/auth/login'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'password': 'wrong-$i'}),
      );
      expect(bad.statusCode, 401);
    }
    final limited = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'password': 'wrong-again'}),
    );
    expect(limited.statusCode, 429);
  });

  test('books, Range stream, reading time idempotency, conflict thoughts, delta sync, SSE & backup',
      () async {
    Future<Map<String, dynamic>> loginDevice(String name, String platform) async {
      final res = await http.post(
        Uri.parse('$baseUrl/api/auth/login'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({
          'password': 'SuperSecretPass123!',
          'mode': 'device',
          'deviceName': name,
          'platform': platform,
        }),
      );
      return jsonDecode(res.body) as Map<String, dynamic>;
    }

    final webDev = await loginDevice('Web Chrome', 'web');
    final phoneDev = await loginDevice('Pixel Phone', 'android');
    final webHeaders = {
      'authorization': 'Bearer ${webDev['token']}',
      'content-type': 'application/json',
    };
    final phoneHeaders = {
      'authorization': 'Bearer ${phoneDev['token']}',
      'content-type': 'application/json',
    };

    // 1. Upload EPUB -> extracts title, author, cover
    final epubBytes = _buildMinimalEpub(title: '山中来信', author: '林清');
    final importRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        'authorization': 'Bearer ${webDev['token']}',
        'x-filename': Uri.encodeComponent('山中来信.epub'),
        'content-type': 'application/epub+zip',
      },
      body: epubBytes,
    );
    expect(importRes.statusCode, 201);
    final book = jsonDecode(importRes.body) as Map<String, dynamic>;
    final bookKey = book['bookKey'] as String;
    expect(book['title'], '山中来信');
    expect(book['author'], '林清');
    expect(book['hasFile'], isTrue);
    expect(book['hasCover'], isTrue);

    // 2. Serve book via filename-preserving URL with Range + 304 ETag
    final encodedKey = Uri.encodeComponent(bookKey);
    final rangeRes = await http.get(
      Uri.parse('$baseUrl/api/books/$encodedKey/file/book.epub'),
      headers: {
        'authorization': 'Bearer ${webDev['token']}',
        'range': 'bytes=0-15',
      },
    );
    expect(rangeRes.statusCode, 206);
    expect(rangeRes.bodyBytes.length, 16);
    expect(rangeRes.headers['content-range'], startsWith('bytes 0-15/'));
    final etag = rangeRes.headers['etag']!;

    final notMod = await http.get(
      Uri.parse('$baseUrl/api/books/$encodedKey/file/book.epub'),
      headers: {
        'authorization': 'Bearer ${webDev['token']}',
        'if-none-match': etag,
      },
    );
    expect(notMod.statusCode, 304);

    // 3. Subscribe to SSE before phone pushes progress
    final sseClient = http.Client();
    final sseReq = http.Request('GET', Uri.parse('$baseUrl/api/events'))
      ..headers['authorization'] = 'Bearer ${webDev['token']}';
    final sseStream = await sseClient.send(sseReq);
    final sseCompleter = Completer<String>();
    final sseBuf = StringBuffer();
    final sseSub = sseStream.stream.transform(utf8.decoder).listen((chunk) {
      sseBuf.write(chunk);
      if (sseBuf.toString().contains('event: sync') &&
          sseBuf.toString().contains('epubcfi(/6/8)')) {
        if (!sseCompleter.isCompleted) sseCompleter.complete(sseBuf.toString());
      }
    });

    final seqBeforeProgress = app.db.latestSeq;

    // 4. Phone pushes tiny delta progress + reading time via /api/sync/push
    final phoneClock = HlcClock(nodeId: phoneDev['deviceId'] as String);
    final progressHlc = phoneClock.tick();
    final pushPayload = jsonEncode({
      'idempotencyKey': 'push-progress-1',
      'books': [
        {
          ...book,
          'lastReadPosition': 'epubcfi(/6/8)',
          'readingPercentage': 0.42,
          'progressUpdateTimeIso': DateTime.now().toUtc().toIso8601String(),
          'progressHlc': progressHlc.encode(),
        }
      ],
      'readingTimeCounters': [
        {
          'deviceId': phoneDev['deviceId'],
          'bookKey': bookKey,
          'date': '2026-12-25',
          'seconds': 180,
        }
      ],
    });
    final pushRes = await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: pushPayload,
    );
    expect(pushRes.statusCode, 200);
    // Retrying same idempotencyKey returns cached result without inflating seq
    final seqAfterPush = app.db.latestSeq;
    final pushRetry = await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: pushPayload,
    );
    expect(pushRetry.statusCode, 200);
    expect(app.db.latestSeq, seqAfterPush);

    // SSE receives live progress update
    final sseText = await sseCompleter.future.timeout(const Duration(seconds: 3));
    expect(sseText, contains('Pixel Phone'));
    expect(sseText, contains('0.42'));
    await sseSub.cancel();
    sseClient.close();

    // 5. Delta pull since before progress is tiny (< 2 KB)
    final pullRes = await http.get(
      Uri.parse('$baseUrl/api/sync/pull?since=$seqBeforeProgress'),
      headers: webHeaders,
    );
    expect(pullRes.statusCode, 200);
    expect(pullRes.bodyBytes.length, lessThan(2048));
    final pullJson = jsonDecode(pullRes.body) as Map<String, dynamic>;
    expect((pullJson['books'] as List).length, 1);
    expect((pullJson['books'] as List).first['readingPercentage'], 0.42);

    // 6. Web adds reading time delta with idempotency retry -> total = 180 + 45 = 225
    for (var attempt = 0; attempt < 2; attempt++) {
      final rtRes = await http.post(
        Uri.parse('$baseUrl/api/books/$encodedKey/reading-time'),
        headers: webHeaders,
        body: jsonEncode({
          'deltaSeconds': 45,
          'date': '2026-12-25',
          'idempotencyKey': 'web-rt-1',
        }),
      );
      expect(rtRes.statusCode, 200);
    }
    final refreshedBook = jsonDecode(
      (await http.get(Uri.parse('$baseUrl/api/books/$encodedKey'), headers: webHeaders)).body,
    ) as Map<String, dynamic>;
    expect(refreshedBook['totalReadingSeconds'], 225);

    // 7. Create a thought on Web, then simulate concurrent offline edit from Phone -> conflict retained & resolved
    final noteRes = await http.post(
      Uri.parse('$baseUrl/api/books/$encodedKey/notes'),
      headers: webHeaders,
      body: jsonEncode({
        'type': 'thought',
        'cfi': 'epubcfi(/6/8!/4/2)',
        'content': '他把信折好，又放回抽屉',
        'chapter': '第一章',
        'color': '66CCFF',
        'readerNote': '网页端初稿',
      }),
    );
    expect(noteRes.statusCode, 201);
    final createdNote = jsonDecode(noteRes.body) as Map<String, dynamic>;
    final noteKey = createdNote['noteKey'] as String;

    // Phone offline edit using an independent HLC that hasn't seen Web's later edit
    final baseHlc = HlcTimestamp.parse(createdNote['readerNoteHlc'] as String);
    final baseVersions = ThoughtVersions.initial(baseHlc, '网页端初稿');

    // Web edits to v2
    await http.put(
      Uri.parse('$baseUrl/api/notes/$noteKey'),
      headers: webHeaders,
      body: jsonEncode({'readerNote': '网页端修改版'}),
    );

    // Phone pushes concurrent offline edit branched from baseVersions
    final phoneOfflineHlc = HlcTimestamp(
      wallTimeMs: baseHlc.wallTimeMs + 5000,
      counter: 0,
      nodeId: phoneDev['deviceId'] as String,
    );
    final phoneBranch = baseVersions.write(phoneOfflineHlc, '手机离线修改版');
    final phoneNotePayload = SyncNoteRecord(
      noteKey: noteKey,
      bookKey: bookKey,
      cfi: createdNote['cfi'] as String,
      type: createdNote['type'] as String,
      content: createdNote['content'] as String,
      chapter: '第一章',
      color: '66CCFF',
      styleHlc: baseHlc,
      readerNote: phoneBranch.visible,
      readerNoteHlc: phoneOfflineHlc,
      updateTimeIso: DateTime.now().toUtc().toIso8601String(),
      isDeleted: false,
      deleteHlc: baseHlc,
      versions: phoneBranch,
    );
    await http.post(
      Uri.parse('$baseUrl/api/sync/push'),
      headers: phoneHeaders,
      body: jsonEncode({'notes': [phoneNotePayload.toJson()]}),
    );

    final bookNotes = jsonDecode(
      (await http.get(Uri.parse('$baseUrl/api/books/$encodedKey/notes'), headers: webHeaders)).body,
    ) as Map<String, dynamic>;
    final mergedNote = (bookNotes['notes'] as List).first as Map<String, dynamic>;
    expect(mergedNote['hasConflict'], isTrue);
    expect((mergedNote['conflictHeads'] as List).length, 2);

    // Resolve conflict on Web
    final resolveRes = await http.post(
      Uri.parse('$baseUrl/api/notes/$noteKey/resolve-conflict'),
      headers: webHeaders,
      body: jsonEncode({'readerNote': '最终合并想法'}),
    );
    expect(resolveRes.statusCode, 200);
    final resolvedNote = jsonDecode(resolveRes.body) as Map<String, dynamic>;
    expect(resolvedNote['hasConflict'], isFalse);
    expect(resolvedNote['readerNote'], '最终合并想法');

    // 8. Hot backup via VACUUM INTO
    final backupRes = await http.post(
      Uri.parse('$baseUrl/api/admin/backup'),
      headers: webHeaders,
    );
    expect(backupRes.statusCode, 200);
    final backupJson = jsonDecode(backupRes.body) as Map<String, dynamic>;
    final backupFile = File(
      p.join(tempDir.path, 'data', 'backups', backupJson['fileName'] as String),
    );
    expect(backupFile.existsSync(), isTrue);
    final verifyDb = sqlite3.open(backupFile.path, mode: OpenMode.readOnly);
    try {
      final cnt = verifyDb.select('SELECT COUNT(*) AS c FROM books').first['c'];
      expect(cnt, 1);
    } finally {
      verifyDb.dispose();
    }
  });

  test('VPS anx-calibre-manager directory importer (dry-run + hardlink, sync_v2 + retired + database7.db)',
      () async {
    final legacyRoot = Directory(p.join(tempDir.path, 'webdav', 'reader', 'anx'))
      ..createSync(recursive: true);
    Directory(p.join(legacyRoot.path, 'sync_v2', 'devices', 'phone_a'))
        .createSync(recursive: true);
    Directory(p.join(legacyRoot.path, 'sync_v2', 'retired'))
        .createSync(recursive: true);
    Directory(p.join(legacyRoot.path, 'data', 'file'))
        .createSync(recursive: true);
    Directory(p.join(legacyRoot.path, 'data', 'cover'))
        .createSync(recursive: true);
    Directory(p.join(legacyRoot.path, 'data', 'font'))
        .createSync(recursive: true);

    final epub1 = _buildMinimalEpub(title: '云端来信', author: '作者甲');
    final epub2 = _buildMinimalEpub(title: '旧库新推书', author: 'Calibre');
    final md5_1 = md5.convert(epub1).toString();
    final md5_2 = md5.convert(epub2).toString();
    File(p.join(legacyRoot.path, 'data', 'file', 'book1.epub'))
        .writeAsBytesSync(epub1);
    File(p.join(legacyRoot.path, 'data', 'file', 'book2.epub'))
        .writeAsBytesSync(epub2);
    File(p.join(legacyRoot.path, 'data', 'cover', 'cover1.png'))
        .writeAsBytesSync([1, 2, 3, 4]);
    File(p.join(legacyRoot.path, 'data', 'font', 'MySerif.ttf'))
        .writeAsBytesSync([9, 8, 7, 6]);

    final bookKey1 = SyncKeyBuilder.bookKey(fileMd5: md5_1, filePath: 'file/book1.epub');
    const t1 = HlcTimestamp(wallTimeMs: 1700000000000, counter: 0, nodeId: 'phone_a');
    const tRetired =
        HlcTimestamp(wallTimeMs: 1690000000000, counter: 0, nodeId: 'old_pc');

    final phoneSnap = DeviceStateSnapshot(
      deviceId: 'phone_a',
      deviceName: 'My Phone',
      generatedAtIso: '2026-12-20T00:00:00Z',
      latestHlc: t1,
      books: {
        bookKey1: SyncBookRecord(
          bookKey: bookKey1,
          fileMd5: md5_1,
          title: '云端来信',
          author: '作者甲',
          coverPath: 'cover/cover1.png',
          filePath: 'file/book1.epub',
          rating: 5.0,
          groupKey: 'group:root',
          createTimeIso: '2026-01-01T00:00:00Z',
          metaHlc: t1,
          lastReadPosition: 'epubcfi(/6/6)',
          readingPercentage: 0.55,
          progressUpdateTimeIso: '2026-12-20T00:00:00Z',
          progressHlc: t1,
          isDeleted: false,
          deleteHlc: t1,
        ),
      },
      notes: {},
      groups: {},
      tags: {},
      bookTags: {},
      themes: {},
      ownReadingTime: {'$bookKey1|2026-12-20': 600},
    );
    File(p.join(legacyRoot.path, 'sync_v2', 'devices', 'phone_a', 'state.json'))
        .writeAsStringSync(jsonEncode(phoneSnap.toJson()));
    File(p.join(legacyRoot.path, 'sync_v2', 'devices', 'phone_a', 'ai_history.json'))
        .writeAsStringSync(jsonEncode({
      'entries': [
        {'id': 'chat_1', 'bookKey': bookKey1, 'title': '讨论信件'}
      ]
    }));

    // Retired device with additional reading seconds on the same book
    final retiredSnap = DeviceStateSnapshot(
      deviceId: 'old_pc',
      deviceName: 'Old Windows',
      generatedAtIso: '2026-11-01T00:00:00Z',
      latestHlc: tRetired,
      books: {},
      notes: {},
      groups: {},
      tags: {},
      bookTags: {},
      themes: {},
      ownReadingTime: {'$bookKey1|2026-12-20': 300},
    );
    final retiredHash = retiredSnap.computeSemanticHash();
    File(p.join(legacyRoot.path, 'sync_v2', 'retired', 'old_pc-$retiredHash.json'))
        .writeAsStringSync(jsonEncode(retiredSnap.toJson()));
    File(p.join(legacyRoot.path, 'sync_v2', 'devices', 'retired.json'))
        .writeAsStringSync(jsonEncode({
      'entries': {
        'old_pc': DeviceManifest(
          schemaVersion: 2,
          deviceId: 'old_pc',
          deviceName: 'Old Windows',
          platform: 'windows',
          updatedAtIso: '2026-11-01T00:00:00Z',
          latestHlc: tRetired,
          stateHash: retiredHash,
        ).toJson(),
      }
    }));

    // Legacy database7.db (like anx-calibre-manager) holding an extra book + tag
    final legacyDb = sqlite3.open(p.join(legacyRoot.path, 'database7.db'));
    legacyDb.execute('''
      CREATE TABLE tb_books (
        id INTEGER PRIMARY KEY, title TEXT, cover_path TEXT, file_path TEXT,
        last_read_position TEXT, reading_percentage REAL, author TEXT,
        is_deleted INTEGER, description TEXT, create_time TEXT, update_time TEXT,
        rating REAL, group_id INTEGER, file_md5 TEXT
      );
      CREATE TABLE tb_groups (
        id INTEGER PRIMARY KEY, name TEXT, parent_id INTEGER, is_deleted INTEGER,
        create_time TEXT, update_time TEXT
      );
      CREATE TABLE tb_styles (
        id INTEGER PRIMARY KEY, font_size REAL, font_family TEXT, line_height REAL,
        letter_spacing REAL
      );
      INSERT INTO tb_groups VALUES (0, 'Root', NULL, 0, '2026-01-01', '2026-01-01');
      INSERT INTO tb_books VALUES
        (1, '旧库新推书', '', 'file/book2.epub', '', 0.0, 'Calibre', 0, NULL,
         '2026-12-21T00:00:00Z', '2026-12-21T00:00:00Z', 0.0, 0, '$md5_2');
      INSERT INTO tb_styles VALUES (10, 1.0, '精选', 16711680.0, NULL);
      INSERT INTO tb_styles VALUES (11, 2.0, NULL, 1.0, 10.0);
    ''');
    legacyDb.dispose();

    final importer = AnxDirImporter(db: app.db, blobStore: app.blobStore);

    // Dry run writes nothing
    final dry = await importer.importDirectory(
      p.join(tempDir.path, 'webdav', 'reader'),
      dryRun: true,
      hardlink: true,
    );
    expect(dry.syncV2DevicesFound, 1);
    expect(dry.retiredDevicesFound, 1);
    expect(dry.legacyDbFound, isTrue);
    expect(dry.legacyExtraBooks, 1);
    expect(dry.activeBooks, 2);
    expect(dry.totalReadingSeconds, 900); // 600 + 300 from retired device!
    expect(app.db.listBooks(), isEmpty);

    // Real hardlink import
    final real = await importer.importDirectory(
      legacyRoot.path,
      dryRun: false,
      hardlink: true,
    );
    expect(real.activeBooks, 2);
    expect(real.bookBlobsIngested, 2);
    expect(real.coverBlobsIngested, 1);
    expect(real.fontBlobsIngested, 1);
    expect(real.aiSessionsImported, 1);

    final importedBooks = app.db.listBooks();
    expect(importedBooks.length, 2);
    final b1 = app.db.getBook(bookKey1)!;
    expect(b1.totalReadingSeconds, 900);
    expect(b1.record.readingPercentage, 0.55);
    expect(b1.fileSha256, sha256.convert(epub1).toString());

    final b2Key = SyncKeyBuilder.bookKey(fileMd5: md5_2, filePath: 'file/book2.epub');
    final b2 = app.db.getBook(b2Key)!;
    expect(b2.record.title, '旧库新推书');
    expect(b2.tagKeys.length, 1);
  });

  test('M3: CBZ natural-order per-page streaming, auto cover, & CRDT reading-time editing', () async {
    // Login as Web device & phone device
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'M3-Web',
        'platform': 'web',
      }),
    );
    expect(loginRes.statusCode, 200);
    final token = (jsonDecode(loginRes.body) as Map)['token'] as String;
    final authHeaders = {'authorization': 'Bearer $token'};

    // Build a minimal valid PNG (1x1 pixel) and a CBZ archive with out-of-order names + junk entries
    final png1 = Uint8List.fromList([
      0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a,
      0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1f, 0x15, 0xc4, 0x89,
      0x00, 0x00, 0x00, 0x0a, 0x49, 0x44, 0x41, 0x54,
      0x78, 0x9c, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01,
      0x0d, 0x0a, 0x2d, 0xb4, 0x00, 0x00, 0x00, 0x00,
      0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82,
    ]);
    final png2 = Uint8List.fromList([...png1, 0x00]); // distinct payload for page 2
    final png10 = Uint8List.fromList([...png1, 0x00, 0x00]); // distinct payload for page 10

    final cbz = Archive()
      ..addFile(ArchiveFile('__MACOSX/._page1.png', png1.length, png1))
      ..addFile(ArchiveFile('.hidden.png', png1.length, png1))
      ..addFile(ArchiveFile('ch1/page10.png', png10.length, png10))
      ..addFile(ArchiveFile('ch1/page2.png', png2.length, png2))
      ..addFile(ArchiveFile('ch1/page1.png', png1.length, png1))
      ..addFile(ArchiveFile('notes.txt', 5, utf8.encode('hello')));
    final cbzBytes = Uint8List.fromList(ZipEncoder().encode(cbz));

    final importRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        ...authHeaders,
        'x-filename': Uri.encodeComponent('Test Manga Vol.1.cbz'),
        'content-type': 'application/octet-stream',
      },
      body: cbzBytes,
    );
    expect(importRes.statusCode, 201);
    final imported = jsonDecode(importRes.body) as Map<String, dynamic>;
    final bookKey = imported['bookKey'] as String;
    expect(imported['format'], 'cbz');
    expect(imported['hasCover'], isTrue); // auto-extracted from page 1!

    // Cover endpoint returns auto-extracted first page PNG
    final coverRes = await http.get(
      Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/cover'),
      headers: authHeaders,
    );
    expect(coverRes.statusCode, 200);
    expect(coverRes.bodyBytes, png1);

    // Manifest lists ONLY 3 valid image pages in natural order: page1, page2, page10
    final manifestRes = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/manifest'),
      headers: authHeaders,
    );
    expect(manifestRes.statusCode, 200);
    final manifest = jsonDecode(manifestRes.body) as Map<String, dynamic>;
    expect(manifest['pageCount'], 3);
    final pages = (manifest['pages'] as List).cast<Map<String, dynamic>>();
    expect(pages.map((e) => e['name']).toList(), [
      'ch1/page1.png',
      'ch1/page2.png',
      'ch1/page10.png',
    ]);

    // Single-page streaming returns exact bytes + immutable ETag + 304 on re-fetch
    final p1Res = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/1'),
      headers: authHeaders,
    );
    expect(p1Res.statusCode, 200);
    expect(p1Res.headers['content-type'], 'image/png');
    expect(p1Res.bodyBytes, png2);
    final p1Etag = p1Res.headers['etag']!;
    final p1Cached = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/1'),
      headers: {...authHeaders, 'if-none-match': p1Etag},
    );
    expect(p1Cached.statusCode, 304);

    // Out-of-range page returns 404
    final p99Res = await http.get(
      Uri.parse('$baseUrl/api/comics/${Uri.encodeComponent(bookKey)}/page/99'),
      headers: authHeaders,
    );
    expect(p99Res.statusCode, 404);

    // Reading time statistics + CRDT-safe PATCH (increase -> decrease -> increase) & DELETE
    final addRes = await http.post(
      Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'deltaSeconds': 600, 'date': '2026-12-24'}),
    );
    expect(addRes.statusCode, 200);

    // Decrease 600 -> 240 via PATCH /api/reading-time
    final decRes = await http.patch(
      Uri.parse('$baseUrl/api/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'bookKey': bookKey, 'date': '2026-12-24', 'seconds': 240}),
    );
    expect(decRes.statusCode, 200);
    expect((jsonDecode(decRes.body) as Map)['seconds'], 240);

    // Increase 240 -> 420 via PATCH /api/reading-time
    final incRes = await http.patch(
      Uri.parse('$baseUrl/api/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'bookKey': bookKey, 'date': '2026-12-24', 'seconds': 420}),
    );
    expect(incRes.statusCode, 200);
    expect((jsonDecode(incRes.body) as Map)['seconds'], 420);

    // Add a second day to test streak & entries breakdown
    await http.post(
      Uri.parse('$baseUrl/api/books/${Uri.encodeComponent(bookKey)}/reading-time'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'deltaSeconds': 300, 'date': '2026-12-25'}),
    );

    final statsRes = await http.get(
      Uri.parse('$baseUrl/api/statistics?today=2026-12-25'),
      headers: authHeaders,
    );
    expect(statsRes.statusCode, 200);
    final stats = jsonDecode(statsRes.body) as Map<String, dynamic>;
    expect(stats['totalSeconds'], 720);
    expect(stats['todaySeconds'], 300);
    expect(stats['activeDays'], 2);
    expect(stats['currentStreakDays'], 2);
    expect(stats['longestStreakDays'], 2);
    expect((stats['entries'] as List).length, 2);

    // DELETE 2026-12-24 cleanly zeroes it via reading_time_cleared (syncs to native clients)
    final delRes = await http.delete(
      Uri.parse('$baseUrl/api/reading-time?bookKey=${Uri.encodeComponent(bookKey)}&date=2026-12-24'),
      headers: authHeaders,
    );
    expect(delRes.statusCode, 200);

    final statsAfter = jsonDecode(
      (await http.get(
        Uri.parse('$baseUrl/api/statistics?today=2026-12-25'),
        headers: authHeaders,
      ))
          .body,
    ) as Map<String, dynamic>;
    expect(statsAfter['totalSeconds'], 300);
    expect(statsAfter['currentStreakDays'], 1);
    expect((statsAfter['entries'] as List).length, 1);

    // Pull delta exposes readingTimeCleared so Android/Windows converge to 0
    final pullRes = await http.get(
      Uri.parse('$baseUrl/api/sync/pull?since=0'),
      headers: authHeaders,
    );
    final pullData = jsonDecode(pullRes.body) as Map<String, dynamic>;
    expect((pullData['readingTimeCleared'] as List), isNotEmpty);
  });

  test('M4: FTS5 CJK+EN search, secret masking, AI SSE proxy, translate cache & TTS proxy', () async {
    final loginRes = await http.post(
      Uri.parse('$baseUrl/api/auth/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'password': 'SuperSecretPass123!',
        'mode': 'device',
        'deviceName': 'M4 Test Device',
        'platform': 'linux',
      }),
    );
    expect(loginRes.statusCode, 200);
    final token = (jsonDecode(loginRes.body) as Map)['token'] as String;
    final authHeaders = {'authorization': 'Bearer $token'};

    // Start local mock upstream for OpenAI SSE chat, custom translate, and OpenAI TTS
    var translateUpstreamCalls = 0;
    Map<String, dynamic>? lastTranslatePayload;
    final mockUpstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => mockUpstream.close(force: true));
    mockUpstream.listen((HttpRequest req) async {
      final rawBody = await utf8.decoder.bind(req).join();
      final body = rawBody.isNotEmpty
          ? jsonDecode(rawBody) as Map<String, dynamic>
          : const <String, dynamic>{};

      if (req.uri.path == '/v1/chat/completions') {
        expect(req.headers.value('authorization'), 'Bearer sk-super-secret-ai-key-9999');
        req.response.statusCode = 200;
        req.response.headers.contentType =
            ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.write(
          'data: ${jsonEncode({'choices': [{'delta': {'content': '根据引文 [1]，'}}]})}\n\n',
        );
        req.response.write(
          'data: ${jsonEncode({'choices': [{'delta': {'content': '渡口回音象征旧日重逢。'}}]})}\n\n',
        );
        req.response.write('data: [DONE]\n\n');
        await req.response.close();
        return;
      }

      if (req.uri.path == '/translate') {
        expect(req.headers.value('authorization'), 'Bearer tr-secret-7777');
        translateUpstreamCalls++;
        lastTranslatePayload = body;
        final texts = (body['texts'] as List).map((e) => e.toString()).toList();
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({
          'translations': texts.map((t) => '[译]$t').toList(),
        }));
        await req.response.close();
        return;
      }

      if (req.uri.path == '/v1/audio/speech') {
        expect(req.headers.value('authorization'), 'Bearer tts-secret-8888');
        req.response.statusCode = 200;
        req.response.headers.contentType = ContentType('audio', 'mpeg');
        req.response.add(Uint8List.fromList([0x49, 0x44, 0x33, 0x03, 0x00, 0x00]));
        await req.response.close();
        return;
      }

      req.response.statusCode = 404;
      await req.response.close();
    });
    final mockBase = 'http://127.0.0.1:${mockUpstream.port}';

    // 1. Save service credentials and verify strict masking across ALL endpoints
    final putCfg = await http.put(
      Uri.parse('$baseUrl/api/services/config'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'ai': {
          'activeProviderId': 'mock-openai',
          'providers': [
            {
              'id': 'mock-openai',
              'name': 'Local Mock LLM',
              'protocol': 'openai',
              'baseUrl': '$mockBase/v1',
              'apiKey': 'sk-super-secret-ai-key-9999',
              'model': 'mock-gpt-4o',
            },
          ],
        },
        'translate': {
          'provider': 'custom',
          'targetLang': 'zh-CN',
          'baseUrl': '$mockBase/translate',
          'apiKey': 'tr-secret-7777',
        },
        'tts': {
          'engine': 'openai',
          'baseUrl': '$mockBase/v1',
          'apiKey': 'tts-secret-8888',
          'voice': 'nova',
        },
      }),
    );
    expect(putCfg.statusCode, 200);
    expect(putCfg.body.contains('sk-super-secret-ai-key-9999'), isFalse);
    expect(putCfg.body.contains('tr-secret-7777'), isFalse);
    expect(putCfg.body.contains('tts-secret-8888'), isFalse);

    final getCfg = await http.get(
      Uri.parse('$baseUrl/api/services/config'),
      headers: authHeaders,
    );
    expect(getCfg.statusCode, 200);
    expect(getCfg.body.contains('sk-super-secret'), isFalse);
    final cfgJson = jsonDecode(getCfg.body) as Map<String, dynamic>;
    final aiProv = ((cfgJson['ai'] as Map)['providers'] as List).first as Map;
    expect(aiProv['hasApiKey'], isTrue);
    expect(aiProv['apiKeyPreview'], 'sk-••••9999');

    // Verify generic preference endpoints NEVER leak _cloud_services secrets
    final prefsRes = await http.get(
      Uri.parse('$baseUrl/api/preferences'),
      headers: authHeaders,
    );
    expect(prefsRes.body.contains('sk-super-secret'), isFalse);
    expect(prefsRes.body.contains('_cloud_services'), isFalse);

    final allPrefsRes = await http.get(
      Uri.parse('$baseUrl/api/preferences/all'),
      headers: authHeaders,
    );
    expect(allPrefsRes.body.contains('sk-super-secret'), isFalse);

    // Partial update without apiKey preserves stored server secret
    final partialCfg = await http.put(
      Uri.parse('$baseUrl/api/services/config'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'translate': {'targetLang': 'en-US'},
      }),
    );
    expect(partialCfg.statusCode, 200);
    expect(
      ((jsonDecode(partialCfg.body) as Map)['config']['translate'] as Map)['hasApiKey'],
      isTrue,
    );

    // 2. Import multi-chapter EPUB and verify FTS5 CJK & English search
    ArchiveFile makeZipEntry(String name, String content) {
      final b = utf8.encode(content);
      return ArchiveFile(name, b.length, b);
    }

    final epubArchive = Archive()
      ..addFile(makeZipEntry('mimetype', 'application/epub+zip'))
      ..addFile(makeZipEntry(
        'META-INF/container.xml',
        '''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>''',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/content.opf',
        '''<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:title>山中来信测试</dc:title><dc:creator>林清</dc:creator>
  </metadata>
  <manifest>
    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
    <item id="ch2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine><itemref idref="ch1"/><itemref idref="ch2"/></spine>
</package>''',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/ch1.xhtml',
        '<html><body><h1>第一章 初雪与旧信</h1><p>窗外松林冬风作响，Architecture Design 笔记记录在册。</p></body></html>',
      ))
      ..addFile(makeZipEntry(
        'OEBPS/ch2.xhtml',
        '<html><body><h1>第二章 渡口回音</h1><p>渡口的木船停在雾里，钟声从对岸传来。</p></body></html>',
      ));
    final epubBytes = ZipEncoder().encode(epubArchive);
    final impRes = await http.post(
      Uri.parse('$baseUrl/api/books/import'),
      headers: {
        ...authHeaders,
        'x-filename': 'm4_fts_sample.epub',
        'content-type': 'application/epub+zip',
      },
      body: epubBytes,
    );
    expect(impRes.statusCode, 201);
    final bookKey = (jsonDecode(impRes.body) as Map)['bookKey'] as String;

    // Explicit reindex + CJK 2-char search + English prefix search
    final reindexRes = await http.post(
      Uri.parse('$baseUrl/api/search/reindex'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'force': true}),
    );
    expect(reindexRes.statusCode, 200);
    expect((jsonDecode(reindexRes.body) as Map)['totalPassages'], greaterThanOrEqualTo(2));

    final cjkSearch = await http.get(
      Uri.parse('$baseUrl/api/search?q=${Uri.encodeQueryComponent('渡口')}&scope=passages'),
      headers: authHeaders,
    );
    expect(cjkSearch.statusCode, 200);
    final cjkHits = (jsonDecode(cjkSearch.body) as Map)['hits'] as List;
    expect(cjkHits, isNotEmpty);
    expect((cjkHits.first as Map)['locator'], 'OEBPS/ch2.xhtml');
    expect(((cjkHits.first as Map)['snippet'] as Map)['match'], '渡口');

    final enSearch = await http.get(
      Uri.parse('$baseUrl/api/search?q=Arch&scope=passages'),
      headers: authHeaders,
    );
    expect((jsonDecode(enSearch.body) as Map)['hits'] as List, isNotEmpty);

    // 3. Reading-data CRUD (glossary + AI role) synced cleanly via CRDT ThoughtVersions
    final putGloss = await http.put(
      Uri.parse('$baseUrl/api/reading-data/glossaries/${Uri.encodeComponent(bookKey)}'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'data': {'terms': {'Ferry': '渡口'}},
      }),
    );
    expect(putGloss.statusCode, 200);

    final putRole = await http.put(
      Uri.parse('$baseUrl/api/reading-data/roles/role_critic'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'data': {'name': '文学评论家', 'body': '侧重意象与叙事结构分析'},
      }),
    );
    expect(putRole.statusCode, 200);

    final rolesList = await http.get(
      Uri.parse('$baseUrl/api/reading-data/roles'),
      headers: authHeaders,
    );
    expect(((jsonDecode(rolesList.body) as Map)['items'] as List).length, 1);

    // 4. AI SSE Streaming Proxy with FTS5 citations & automatic session persistence
    final chatReq = http.Request(
      'POST',
      Uri.parse('$baseUrl/api/ai/chat/stream'),
    )
      ..headers.addAll({...authHeaders, 'content-type': 'application/json'})
      ..body = jsonEncode({
        'sessionId': 'sess_m4_e2e',
        'bookKey': bookKey,
        'scope': 'whole_book',
        'messages': [
          {'role': 'user', 'content': '渡口意味着什么？'},
        ],
      });
    final chatStreamRes = await http.Client().send(chatReq);
    expect(chatStreamRes.statusCode, 200);
    final sseBody = await chatStreamRes.stream.bytesToString();
    expect(sseBody, contains('event: citations'));
    expect(sseBody, contains('OEBPS/ch2.xhtml'));
    expect(sseBody, contains('event: delta'));
    expect(sseBody, contains('渡口回音象征旧日重逢'));
    expect(sseBody, contains('event: done'));

    // Session persisted and visible to both Web /api/ai/sessions and Flutter /api/sync/ai-history
    final sessionsRes = await http.get(
      Uri.parse('$baseUrl/api/ai/sessions'),
      headers: authHeaders,
    );
    final sessions = (jsonDecode(sessionsRes.body) as Map)['sessions'] as List;
    expect(sessions.any((s) => (s as Map)['id'] == 'sess_m4_e2e'), isTrue);

    final syncAiRes = await http.get(
      Uri.parse('$baseUrl/api/sync/ai-history'),
      headers: authHeaders,
    );
    expect(
      ((jsonDecode(syncAiRes.body) as Map)['conversations'] as List)
          .any((c) => (c as Map)['id'] == 'sess_m4_e2e'),
      isTrue,
    );

    // 5. Translation proxy with book glossary & SQLite cache
    final tr1 = await http.post(
      Uri.parse('$baseUrl/api/translate'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'bookKey': bookKey,
        'texts': ['Ferry in the mist', 'Winter pines'],
      }),
    );
    expect(tr1.statusCode, 200);
    final tr1Json = jsonDecode(tr1.body) as Map<String, dynamic>;
    expect(tr1Json['translatedCount'], 2);
    expect(tr1Json['cachedCount'], 0);
    expect(tr1Json['translations'], ['[译]Ferry in the mist', '[译]Winter pines']);
    expect((lastTranslatePayload?['glossary'] as Map?)?['Ferry'], '渡口');
    expect(translateUpstreamCalls, 1);

    // Second identical request hits SQLite translation_cache (0 upstream calls)
    final tr2 = await http.post(
      Uri.parse('$baseUrl/api/translate'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({
        'bookKey': bookKey,
        'texts': ['Ferry in the mist', 'Winter pines'],
      }),
    );
    expect(tr2.statusCode, 200);
    final tr2Json = jsonDecode(tr2.body) as Map<String, dynamic>;
    expect(tr2Json['translatedCount'], 0);
    expect(tr2Json['cachedCount'], 2);
    expect(translateUpstreamCalls, 1);

    // 6. Online TTS synthesis proxy returns audio bytes
    final ttsRes = await http.post(
      Uri.parse('$baseUrl/api/tts/synthesize'),
      headers: {...authHeaders, 'content-type': 'application/json'},
      body: jsonEncode({'text': '渡口的木船停在雾里'}),
    );
    expect(ttsRes.statusCode, 200);
    expect(ttsRes.headers['content-type'], contains('audio/mpeg'));
    expect(ttsRes.bodyBytes.take(3).toList(), [0x49, 0x44, 0x33]);
  });
}

