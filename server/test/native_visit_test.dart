import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf.dart' as shelf;
import 'package:shelf/shelf_io.dart' as io;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer listener;
  late shelf.Handler handle;
  late Map<String, String> device;
  late String id;
  Uri url(String route) =>
      Uri.parse('http://127.0.0.1:${listener.port}/api/$route');
  const route = 'auth/native-visit';
  Map<String, String> bound(String id) => {
        'x-anx-device': id,
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
      };
  Future<Map<String, String>> login(
      {String? id, String platform = 'android'}) async {
    final row = await app.auth.issueDeviceToken(
        requestedDeviceId: id,
        deviceName: 'Sample $platform',
        platform: platform);
    return {...bound(row.deviceId), 'authorization': 'Bearer ${row.token}'};
  }

  Future<http.Response> visit({Map<String, String>? headers, String? body}) =>
      http.post(url(route), headers: headers ?? device, body: body);
  Map<String, String> browser(http.Response response, String id) => {
        ...bound(id),
        'x-anx-client': 'web',
        'cookie': response.headers['set-cookie']!.split(';').first,
      };
  Future<int> me(Map<String, String> headers) async =>
      (await http.get(url('auth/me'), headers: headers)).statusCode;
  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-native-visit-');
    app = AnxCloudApp(dataDir: root.path, trustedProxy: '127.0.0.1');
    handle = app.buildHandler();
    listener = await io.serve(handle, '127.0.0.1', 0);
    device = await login();
    id = device['x-anx-device']!;
  });
  tearDown(() async {
    await listener.close(force: true);
    await app.close();
    root.deleteSync(recursive: true);
  });

  test('one device, a host-only temporary cookie and shared Web settings',
      () async {
    final response = await visit();
    expect(response.statusCode, 200);
    expect(jsonDecode(response.body), {
      'deviceId': id,
      'libraryId': app.db.libraryId,
      'generation': app.db.generation,
      'expiresIn': 7200,
    });
    final raw = response.headers['set-cookie']!;
    expect(
        raw,
        matches(RegExp(
            r'^anx_session=anx_web_[A-Za-z0-9_-]{43}; Path=/; HttpOnly; SameSite=Strict; Max-Age=7200$')));
    expect(response.headers['cache-control'], contains('no-store'));
    expect(response.headers['access-control-allow-origin'], isNull);
    expect(response.headers['location'], isNull);
    final token = device['authorization']!.split(' ').last;
    expect('${response.headers}${response.body}', isNot(contains(token)));
    final page = browser(response, id);
    final saved = app.db.db.select('SELECT * FROM web_sessions').single;
    expect(saved['device_id'], id);
    expect(saved['expires_at_ms'] - saved['created_at_ms'], 7200000);
    expect(
        saved.values.join(), isNot(contains(page['cookie']!.split('=').last)));
    expect(saved.values.join(), isNot(contains(token)));
    expect(app.auth.listDevices().single['deviceId'], id);
    final identity =
        await http.get(url('auth/me'), headers: {'cookie': page['cookie']!});
    expect(jsonDecode(identity.body)['deviceId'], id);
    expect(jsonDecode(identity.body)['platform'], 'android');
    expect((await http.get(url('web/state'), headers: device)).statusCode, 403);
    expect(
        (await http.get(url('web/state'),
                headers: {...page}..remove('x-anx-device')))
            .statusCode,
        403);
    expect(
        (await http.patch(url('web/state'),
                headers: {...page}..remove('x-anx-client')))
            .statusCode,
        403);
    expect(
        (await http.post(url('services/model/sample'), headers: page))
            .statusCode,
        403);
    const key = 'ai-scene-off-v1.chat';
    final edit = await http.patch(url('web/state'),
        headers: page,
        body: jsonEncode({
          'updates': [
            {'key': key, 'value': '1', 'previous': null}
          ],
        }));
    expect(edit.statusCode, 200);
    final other = await app.auth
        .createWebSession(deviceName: 'Browser', userAgent: 'test');
    final web = {
      ...bound(other.deviceId),
      'cookie': 'anx_session=${other.sessionToken}'
    };
    expect(
        jsonDecode(
            (await http.get(url('web/state'), headers: web)).body)['entries'],
        {key: '1'});
    expect(await me(device), 200);
  });

  test('only an exact, browser-free Bearer POST can issue a visit', () async {
    final page = browser(await visit(), id);
    final other = await login(platform: 'windows');
    final wrongDevice = other['x-anx-device']!;
    final cases = <(Map<String, String>, int)>[
      ({...bound(id)}, 401),
      ({...device, 'authorization': 'Bearer invalid'}, 401),
      (page, 403),
      ({...device, 'cookie': page['cookie']!}, 403),
      ({...device, 'origin': 'https://other.invalid'}, 403),
      ({...device, 'origin': 'null'}, 403),
      ({...device, 'sec-fetch-site': 'cross-site'}, 403),
      ({...device, 'sec-fetch-site': 'same-site'}, 403),
      ({...device, 'x-anx-library': 'other'}, 409),
      ({...device, 'x-anx-generation': 'previous'}, 409),
      ({...device, 'x-anx-device': wrongDevice}, 409),
      for (final name in bound(id).keys) ({...device}..remove(name), 409),
    ];
    for (final (headers, status) in cases) {
      final result = await visit(headers: headers);
      expect(result.statusCode, status);
      expect(result.headers['set-cookie'], isNull);
    }
    for (final body in ['{', '[]', '{"deviceId":"$wrongDevice"}', 'x' * 1025]) {
      expect((await visit(body: body)).statusCode, 400);
    }
    expect(
        (await http.post(url('$route?deviceId=$wrongDevice'), headers: device))
            .statusCode,
        400);
    expect((await http.get(url(route), headers: device)).statusCode, 404);
    expect(app.db.db.select('SELECT * FROM web_sessions'), hasLength(1));
    expect(await me(page), 200);
    expect(await me(other), 200);
  });

  test('requires HTTPS outside direct loopback and honors the TLS proxy',
      () async {
    final https = await handle(shelf.Request(
        'POST', Uri.parse('https://library.invalid/api/$route'),
        headers: device));
    expect(https.statusCode, 200);
    expect(https.headers['set-cookie'], endsWith('; Secure'));
    final proxy =
        await visit(headers: {...device, 'x-forwarded-proto': 'https'});
    expect(proxy.statusCode, 200);
    expect(proxy.headers['set-cookie'], endsWith('; Secure'));
    for (final headers in [
      <String, String>{},
      {'x-forwarded-proto': 'https'},
    ]) {
      final result = await handle(shelf.Request(
          'POST', Uri.parse('http://library.invalid/api/$route'),
          headers: {...device, ...headers}));
      expect(result.statusCode, 403);
      expect(result.headers['set-cookie'], isNull);
    }
    final forwarded =
        await visit(headers: {...device, 'x-real-ip': '192.0.2.1'});
    expect(forwarded.statusCode, 403);
  });

  test(
      'parallel renewal keeps one cookie and the open event stream, expiry replaces it',
      () async {
    final page = browser(await visit(body: '{}'), id);
    final client = http.Client();
    addTearDown(client.close);
    final stream = await client
        .send(http.Request('GET', url('events'))..headers.addAll(page));
    expect(stream.statusCode, 200);
    final received = stream.stream.bytesToString();
    final soon = DateTime.now().millisecondsSinceEpoch + 60000;
    app.db.db.execute('UPDATE web_sessions SET expires_at_ms=?', [soon]);
    for (final response
        in await Future.wait(List.generate(4, (_) => visit()))) {
      expect(response.statusCode, 200);
      expect(browser(response, id)['cookie'], page['cookie']);
    }
    expect(
        app.db.db
            .select('SELECT expires_at_ms FROM web_sessions')
            .single['expires_at_ms'],
        greaterThan(soon));
    app.eventBus.publishWebState(43, 'after-renewal');
    // Simulate expiry on the server without waiting two hours.
    await Future<void>.delayed(Duration.zero);
    app.db.db.execute('UPDATE web_sessions SET expires_at_ms=0');
    expect(await me(page), 401);
    final next = browser(await visit(), id);
    expect(next['cookie'], isNot(page['cookie']));
    expect(await me(page), 401);
    expect(await me(next), 200);
    app.eventBus.publishWebState(44, 'after-expiry');
    final events = await received.timeout(const Duration(seconds: 3));
    expect(events, contains('after-renewal'));
    expect(events, isNot(contains('after-expiry')));
    expect(await me(device), 200);
  });

  test('re-login, account revocation and logout revoke every associated visit',
      () async {
    final peer = await login(platform: 'windows');
    final peerPage = browser(await visit(headers: peer), peer['x-anx-device']!);
    final old = browser(await visit(), id);
    final fresh = await login(id: id);
    expect(await me(old), 401);
    expect((await visit()).statusCode, 401);
    final renewed = browser(await visit(headers: fresh), id);
    expect(await me(renewed), 200);
    expect(app.auth.listDevices(), hasLength(2));
    expect(
        (await http.delete(url('devices/$id'), headers: peerPage)).statusCode,
        200);
    expect(await me(renewed), 401);
    expect((await visit(headers: fresh)).statusCode, 401);
    expect(await me(peerPage), 200);
    expect((await http.post(url('auth/logout'), headers: peerPage)).statusCode,
        200);
    expect(await me(peerPage), 401);
    expect((await visit(headers: peer)).statusCode, 401);
    expect(app.auth.listDevices(), isEmpty);
    expect(app.db.db.select('SELECT * FROM web_sessions'), isEmpty);
  });

  test('a server restart preserves the visit, a password reset withdraws it',
      () async {
    final old = browser(await visit(), id);
    await listener.close(force: true);
    await app.close();
    app = AnxCloudApp(dataDir: root.path, secureCookie: true);
    listener = await io.serve(app.buildHandler(), '127.0.0.1', 0);
    final renewal = await visit(headers: {
      ...device,
      'x-forwarded-proto': 'https',
      'x-real-ip': '192.0.2.1',
    });
    expect(renewal.statusCode, 200);
    expect(renewal.headers['set-cookie'], endsWith('; Secure'));
    expect(browser(renewal, id)['cookie'], old['cookie']);
    expect(await me(old), 200);
    await app.auth.setMasterPassword('synthetic change of password');
    expect(await me(old), 401);
    expect((await visit()).statusCode, 401);
    expect(app.db.db.select('SELECT * FROM web_sessions'), isEmpty);
  });

  test('a pending request cannot register after the device logs in again',
      () async {
    final waiting = Completer<void>();
    final input = StreamController<List<int>>(onListen: waiting.complete);
    final pending = handle(shelf.Request(
        'POST', Uri.parse('https://library.invalid/api/$route'),
        headers: device, body: input.stream));
    await waiting.future.timeout(const Duration(seconds: 3));
    final newer = await login(id: id);
    final newPage = browser(await visit(headers: newer), id);
    input.add(utf8.encode('{}'));
    await input.close();
    final result = await pending;
    expect(result.statusCode, 401);
    expect(result.headers['set-cookie'], isNull);
    expect(await me(newPage), 200);
    expect(app.db.db.select('SELECT * FROM web_sessions'), hasLength(1));
  });
}
