import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late AnxCloudApp app;
  late HttpServer listener, provider;
  late String endpoint, device;
  late Map<String, String> headers, cookie;
  late List<(int, int)> sent;
  Completer<void>? gate, arrived;
  const route = '/api/services/mineru/recognize';
  const probe = '/api/pdf/mineru/test';
  final png = img.encodePng(img.Image(width: 63, height: 27, numChannels: 4));
  Future<http.Response> send(String path, Map body,
          {Map<String, String>? auth}) =>
      http.post(Uri.http('127.0.0.1:${listener.port}', path),
          headers: auth ?? headers, body: jsonEncode(body));
  Future<void> configure(String url) async {
    await app.servicesConfig.updateConfig(incoming: {
      'mineru': {'baseUrl': url, 'apiKey': 'upstream-fixture'}
    }, sourceDevice: 'admin');
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('miner-relay-');
    app = AnxCloudApp(dataDir: dir.path);
    listener = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    provider = await HttpServer.bind('127.0.0.1', 0);
    sent = [];
    gate = arrived = null;
    provider.listen((req) async {
      final body = latin1.decode(
          await req.fold<List<int>>([], (all, part) => all..addAll(part)));
      expect(req.uri.path, '/file_parse');
      expect(req.headers.value('authorization'), 'Bearer upstream-fixture');
      expect(req.headers.value('x-anx-services-version'), isNull);
      expect(req.headers.value('cookie'), isNull);
      expect(body, isNot(contains('hidden fixture')));
      final start = body.indexOf('\x89PNG');
      final end = body.indexOf('IEND', start) + 8;
      final image = img.decodePng(latin1.encode(body.substring(start, end)))!;
      sent.add((image.width, image.height));
      if (arrived != null && !arrived!.isCompleted) {
        arrived!.complete();
        await gate!.future;
      }
      try {
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode([
          {
            'text': 'OCR 12345',
            'bbox': [0, 100, 900, 1000]
          }
        ]));
        await req.response.close();
      } on IOException {/* intentionally cancelled by revocation */}
    });
    endpoint = 'http://127.0.0.1:${provider.port}/file_parse';
    await configure(endpoint);
    final native = await app.auth
        .issueDeviceToken(deviceName: 'phone', platform: 'android');
    device = native.deviceId;
    final web = await app.auth
        .createWebSession(deviceName: 'browser', userAgent: 'test');
    final lib = {
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation
    };
    headers = {
      ...lib,
      'authorization': 'Bearer ${native.token}',
      'x-anx-services-version': '${app.servicesConfig.revision}'
    };
    cookie = {
      ...lib,
      'x-anx-client': 'web',
      'cookie': 'anx_session=${web.sessionToken}'
    };
  });
  tearDown(() async {
    if (gate != null && !gate!.isCompleted) gate!.complete();
    await listener.close(force: true);
    await provider.close(force: true);
    await app.close();
    await dir.delete(recursive: true);
  });

  test(
      'only a device may forward one raster, both clients can probe the saved service with a generated sample',
      () async {
    final body = {
      'png': base64Encode([...png, ...utf8.encode('hidden fixture')])
    };
    expect((await send(route, body, auth: cookie)).statusCode, 403);
    final result = await send(route, body);
    expect(result.statusCode, 200, reason: result.body);
    expect(jsonDecode(result.body)['lines'].single, {
      'text': 'OCR 12345',
      'box': [0, .1, .9, 1]
    });
    expect(result.body, isNot(contains('upstream-fixture')));
    for (final auth in [headers, cookie]) {
      final response = await send(probe, {'baseUrl': endpoint}, auth: auth);
      expect(response.statusCode, 200, reason: response.body);
      expect(jsonDecode(response.body), {'ok': true});
    }
    expect(sent, [(63, 27), (420, 128), (420, 128)]);
  });

  test(
      'rejects missing and stale confirmation, bad dimensions, unrelated fields and stale probe address before upload',
      () async {
    for (final auth in [
      {...headers}..remove('x-anx-services-version'),
      {...headers, 'x-anx-services-version': '0'}
    ]) {
      expect(
          (await send(route, {'png': base64Encode(png)}, auth: auth))
              .statusCode,
          409);
      expect((await send(probe, {'baseUrl': endpoint}, auth: auth)).statusCode,
          409);
    }
    expect(
        (await send(probe, {'baseUrl': 'https://elsewhere.invalid'}))
            .statusCode,
        409);
    final wide = Uint8List.fromList(png);
    ByteData.sublistView(wide).setUint32(16, 1921);
    final wrongRows = Uint8List.fromList(png);
    ByteData.sublistView(wrongRows).setUint32(20, 1);
    final interlaced = Uint8List.fromList(png)..[28] = 1;
    for (final body in [
      {'png': 'not a png'},
      {'png': base64Encode(wrongRows)},
      {'png': base64Encode(interlaced)},
      {'png': base64Encode(wide)},
      {'png': base64Encode(utf8.encode('%PDF-1.6'))},
      {'png': base64Encode(png), 'url': 'https://elsewhere.invalid'},
      {'png': base64Encode(png), 'token': 'hidden fixture'},
    ]) {
      expect((await send(route, body)).statusCode, 400);
    }
    expect(sent, isEmpty);
    expect((await send(probe, {'baseUrl': 'x' * 17000})).statusCode, 400);
  });

  for (final revoke in [true, false]) {
    test(
        'stops in-flight requests and rejects stale results after ${revoke ? 'logout' : 'destination change'}',
        () async {
      gate = Completer<void>();
      arrived = Completer<void>();
      final call = send(route, {'png': base64Encode(png)});
      await arrived!.future.timeout(const Duration(seconds: 4));
      expect((await send(probe, {'baseUrl': endpoint})).statusCode, 429);
      if (revoke) {
        await app.auth.revokeDevice(device);
      } else {
        await configure('$endpoint/changed');
      }
      final response = await call.timeout(const Duration(seconds: 4));
      expect(response.statusCode, revoke ? 401 : 409);
      expect(response.body, isNot(contains('OCR 12345')));
      expect(sent, [(63, 27)]);
    });
  }
}
