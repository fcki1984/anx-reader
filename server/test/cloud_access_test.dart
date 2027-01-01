import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/events/event_bus.dart';
import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

import 'fixtures/shelf_fixture.dart';

void main() {
  const pw = 'synthetic local testing only';
  late Directory root;
  late AnxCloudApp app;
  late HttpServer listener;
  late Uri base;
  Uri url(String sub) => base.resolve('/api/$sub');
  Map<String, String> binding() => {
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation
      };
  Future<http.Response> auth(String mode,
          {String password = pw,
          String ip = '192.0.2.1',
          Map<String, String> headers = const {}}) =>
      http.post(url('auth/login'),
          headers: {
            'content-type': 'application/json',
            'x-real-ip': ip,
            ...headers
          },
          body: jsonEncode({'mode': mode, 'password': password}));
  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-cloud-check-');
    app = AnxCloudApp(
        dataDir: root.path, secureCookie: true, trustedProxy: '127.0.0.1');
    await app.auth.setMasterPassword(pw);
    listener = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${listener.port}');
  });
  tearDown(() async {
    await listener.close(force: true);
    await app.close();
    root.deleteSync(recursive: true);
  });

  test('public health is independent of library and restore identity',
      () async {
    final status = await http.get(url('health'));
    expect(status.statusCode, 200);
    expect(jsonDecode(status.body), {
      'status': 'ok',
      'version': '2.1.17',
      'configured': true,
    });
    final preview = jsonDecode((await auth('preview')).body);
    expect(preview['libraryId'], app.db.libraryId);
    expect(preview['generation'], app.db.generation);
  });

  test('a slightly oversized login split over HTTP chunks returns an error',
      () async {
    final client = http.Client();
    addTearDown(client.close);
    final request = http.StreamedRequest('POST', url('auth/login'))
      ..headers['content-type'] = 'application/json';
    final response = client.send(request).then(http.Response.fromStream);
    // Keep the last chunk separate so a cancelled body closes the socket
    // before Shelf can send the 400 on both Windows and Linux.
    final sent = Future<void>(() async {
      request.sink.add(utf8.encode('{"password":"${'a' * 17000}'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      request.sink.add(utf8.encode('"}'));
      await request.sink.close();
    });
    final result = await response;
    await sent;
    expect(result.statusCode, 400);
    expect(jsonDecode(result.body)['error'], 'invalid_json');
    expect((await client.get(url('health'))).statusCode, 200);
  });

  test('login checks the exact byte limit including UTF-8 characters',
      () async {
    final body =
        jsonEncode({'mode': 'preview', 'password': pw, 'comment': '文字'});
    final size = utf8.encode(body).length;
    Future<http.Response> send(int n) => http.post(url('auth/login'),
        headers: {'content-type': 'application/json'},
        body: utf8.encode(body.padRight(body.length + n - size)));
    expect((await send(16384)).statusCode, 200);
    expect((await send(16385)).statusCode, 400);
  });

  test('only the configured Nginx peer can supply a client address', () async {
    for (var i = 0; i < 5; i++) {
      expect(
          (await auth('web',
                  password: 'incorrect',
                  headers: {'x-forwarded-for': '192.0.2.${i + 5}'}))
              .statusCode,
          401);
    }
    expect((await auth('web')).statusCode, 429);
    expect((await auth('web', ip: '192.0.2.2')).statusCode, 200);
    expect(
        (await auth('web',
                ip: '192.0.2.3', headers: {'sec-fetch-site': 'cross-site'}))
            .statusCode,
        403);
    expect((await auth('web', password: 'a' * 17000)).statusCode, 400);
  });

  test(
      'changing a password invalidates the app, browser and an active event stream; no open registration',
      () async {
    final web = await auth('web');
    final cookie = web.headers['set-cookie']!;
    for (final flag in ['Secure', 'HttpOnly', 'SameSite=Lax']) {
      expect(cookie, contains(flag));
    }
    final session = {...binding(), 'cookie': cookie.split(';').first};
    final device = {
      ...binding(),
      'authorization':
          'Bearer ${jsonDecode((await auth('device')).body)['token']}'
    };
    for (final headers in [device, session]) {
      expect((await http.get(url('books'), headers: headers)).statusCode, 200);
    }
    final client = http.Client();
    addTearDown(client.close);
    final stream = await client
        .send(http.Request('GET', url('events'))..headers.addAll(session));
    final events = stream.stream.bytesToString();
    const newPassword = 'only for a local test fixture';
    await app.auth.setMasterPassword(newPassword);
    app.eventBus.publish(const CloudSyncEvent(
        seq: 42,
        sourceDevice: 'new',
        sourceName: 'later',
        changes: [
          {'type': 'books'}
        ],
        timestampMs: 1));
    expect(await events.timeout(const Duration(seconds: 3)),
        isNot(contains('later')));
    for (final headers in [device, session]) {
      expect((await http.get(url('books'), headers: headers)).statusCode, 401);
    }
    expect((await auth('web')).statusCode, 401);
    expect((await auth('device', password: newPassword)).statusCode, 200);
    expect((await http.post(url('auth/register'))).statusCode, 401);
    File(app.auth.authFilePath).writeAsStringSync('{}');
    expect((await auth('preview', password: newPassword)).statusCode, 503);
  });

  test(
      'legacy cover detection is by content, with sandboxed no-store raw files on every path',
      () async {
    await seedShelf(app, count: 1);
    final key = comicKey(1);
    final token = await app.auth
        .issueDeviceToken(deviceName: 'test', platform: 'android');
    final headers = {...binding(), 'authorization': 'Bearer ${token.token}'};
    final bytes = Uint8List.fromList(utf8.encode('''<?xml version="1.0"?>
    <!-- Cover art -->
    <svg xmlns="http://www.w3.org/2000/svg" width="60" height="90"><rect width="60" height="90" fill="green"/></svg>'''));
    final blob = await app.blobStore
        .putBytes(bytes, kind: 'cover', originalFileName: 'unknown');
    expect(blob.mimeType, 'image/svg+xml');
    final jpg = await app.blobStore.putBytes(
        Uint8List.fromList([0xff, 0xd8, 0xff, 0xe0, 0x10, 0x01]),
        kind: 'cover',
        originalFileName: 'bad.png');
    expect(jpg.mimeType, 'image/jpeg');
    await app.db.writeTxn(() {
      app.db.registerBlob(blob);
      app.db.db.execute("UPDATE blobs SET mime_type='image/png' WHERE sha256=?",
          [blob.sha256]);
      app.db.db.execute("UPDATE books SET cover_sha256=? WHERE book_key=?",
          [blob.sha256, key]);
    });
    final cover = url('books/$key/cover');
    for (final location in [cover, url('blobs/${blob.sha256}')]) {
      final res = await http.get(location, headers: headers);
      expect(res.statusCode, 200);
      if (location == cover)
        expect(res.headers['content-type'], startsWith('image/svg+xml'));
      expect(res.headers['content-security-policy'], contains('sandbox'));
      expect(res.headers['cache-control'], contains('no-store'));
      expect(res.bodyBytes, bytes);
      final partial =
          await http.get(location, headers: {...headers, 'range': 'bytes=1-9'});
      expect(partial.statusCode, 206);
      expect(partial.bodyBytes, bytes.sublist(1, 10));
      expect(partial.headers['cache-control'], contains('no-store'));
      expect(
          (await http.get(location,
                  headers: {'if-none-match': res.headers['etag']!}))
              .statusCode,
          401);
    }
    await app.auth.revokeDevice(token.deviceId);
    expect((await http.head(cover, headers: headers)).statusCode, 401);
  });
}
