import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/model_transport.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

class _WaitingClient extends http.BaseClient {
  final aborted = Completer<void>();
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await (request as http.AbortableRequest).abortTrigger!;
    aborted.complete();
    throw http.RequestAbortedException(request.url);
  }
}

void main() {
  test(
      'header timeout signals abort to the transport and respects the caller limit',
      () async {
    final client = _WaitingClient();
    await expectLater(
      streamModel(
        client,
        provider: {
          'baseUrl': 'http://127.0.0.1:1',
          'model': 'fake',
          'protocol': 'openai'
        },
        systemPrompt: '',
        messages: [
          {'role': 'user', 'content': 'question'}
        ],
        onDelta: (_) => fail('no response expected'),
        timeout: const Duration(milliseconds: 40),
      ),
      throwsA(isA<TimeoutException>()),
    );
    await client.aborted.future.timeout(const Duration(seconds: 1));
  });

  late Directory root;
  late AnxCloudApp app;
  late HttpServer listener, provider;
  late Map<String, String> headers;
  late Uri base;
  late String device;
  late Completer<void> hold;
  late Completer<void> arrived;
  late Completer<void> finished;

  group('real loopback stream authorization', () {
    setUp(() async {
      root = await Directory.systemTemp.createTemp('anx-timing-');
      app = AnxCloudApp(dataDir: root.path);
      listener = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
      base = Uri.parse('http://127.0.0.1:${listener.port}/api/');
      final login =
          await app.auth.issueDeviceToken(deviceName: 'A', platform: 'android');
      device = login.deviceId;
      headers = {
        'authorization': 'Bearer ${login.token}',
        'x-anx-library': app.db.libraryId,
        'x-anx-generation': app.db.generation,
        'content-type': 'application/json',
      };
      provider = await HttpServer.bind('127.0.0.1', 0);
      hold = Completer<void>();
      arrived = Completer<void>();
      finished = Completer<void>();
      provider.listen((request) async {
        final response = request.response;
        try {
          final body = await utf8.decoder.bind(request).join();
          arrived.complete();
          if (!body.contains('waitheaders')) {
            response.bufferOutput = false;
            response.headers.contentType = ContentType('text', 'event-stream');
            response
                .write('data: {"choices":[{"delta":{"content":"first"}}]}\n\n');
            await response.flush();
          }
          await hold.future;
          response.write(
              'data: {"choices":[{"delta":{"content":"late"}}]}\n\ndata: [DONE]\n\n');
          await response.close();
        } on IOException {
          // A revoked client has already closed the socket.
        } finally {
          finished.complete();
        }
      });
      await app.servicesConfig.updateConfig(incoming: {
        'ai': {
          'activeProviderId': 'fake',
          'providers': [
            {
              'id': 'fake',
              'model': 'model',
              'protocol': 'openai',
              'baseUrl': 'http://127.0.0.1:${provider.port}/v1'
            }
          ]
        }
      }, sourceDevice: 'admin');
    });
    tearDown(() async {
      if (!hold.isCompleted) hold.complete();
      if (arrived.isCompleted)
        await finished.future.timeout(const Duration(seconds: 2));
      await listener.close(force: true);
      await provider.close(force: true);
      await app.close();
      await root.delete(recursive: true);
    });
    test('credential lookups stay indexed', () {
      for (final sql in [
        'SELECT device_id FROM devices WHERE token_hash = ?',
        'SELECT s.device_id,d.revoked_at_ms FROM web_sessions s JOIN devices d ON s.device_id=d.device_id WHERE s.session_hash = ?',
      ]) {
        final rows = app.db.db.select('EXPLAIN QUERY PLAN $sql', ['synthetic']);
        for (final row in rows) {
          expect(row['detail'], startsWith('SEARCH '));
          print(row['detail']);
        }
      }
    });
    test('a valid login yields the HTTP event loop while verifying', () async {
      const fixture = 'isolated local fixture';
      await app.auth.setMasterPassword(fixture);
      final order = <String>[];
      final login = app.auth
          .verifyMasterPassword(fixture, clientIp: '127.0.0.1')
          .then((ok) {
        order.add('login');
        return ok;
      });
      await Future<void>.delayed(Duration.zero);
      order.add('tick');
      expect(await login, isTrue);
      expect(order, ['tick', 'login']);
    });

    test(
        'replacing a device token interrupts the old open chat even when the device ID remains',
        () async {
      final result = http.post(base.resolve('ai/chat/stream'),
          headers: headers,
          body: jsonEncode({
            'messages': [
              {'role': 'user', 'content': 'waitheaders'}
            ]
          }));
      await arrived.future.timeout(const Duration(seconds: 3));
      final replacement = await app.auth.issueDeviceToken(
          requestedDeviceId: device, deviceName: 'A2', platform: 'android');
      expect(replacement.deviceId, device);
      final reply = await result.timeout(const Duration(seconds: 2));
      expect(reply.body, isNot(contains('late')));
      expect(
          (await http.get(base.resolve('ai/sessions'), headers: headers))
              .statusCode,
          401);
      final fresh = {
        ...headers,
        'authorization': 'Bearer ${replacement.token}'
      };
      expect(
          (await http.get(base.resolve('ai/sessions'), headers: fresh))
              .statusCode,
          200);
    });

    for (final native in [true, false]) {
      for (final silent in [true, false]) {
        test(
            'native=$native silent=$silent revocation stops a live request without stale writes',
            () async {
          final messages = [
            {
              'role': 'user',
              'id': 'q',
              'content': silent ? 'waitheaders' : 'question'
            }
          ];
          final saved = await http.put(base.resolve('ai/sessions/one'),
              headers: headers, body: jsonEncode({'messages': messages}));
          expect(saved.statusCode, 200);
          final record = jsonDecode(saved.body);
          final req = http.Request('POST',
              base.resolve(native ? 'services/model/fake' : 'ai/chat/stream'))
            ..headers.addAll({
              ...headers,
              if (native) ...{
                'x-anx-services-version':
                    app.servicesConfig.revision.toString(),
                'x-anx-protocol': 'openai',
                'x-anx-model': base64Url.encode(utf8.encode('model')),
                'x-anx-stream': '1'
              }
            })
            ..body = jsonEncode({
              'messages': messages,
              if (native) ...{
                'model': 'model',
                'stream': true
              } else ...{
                'sessionId': 'one',
                'revision': record['seq']
              }
            });
          final first = Completer<void>();
          var received = '';
          final streamDone = req.send().then((response) async {
            await for (final text in response.stream.transform(utf8.decoder)) {
              received += text;
              if (!first.isCompleted && received.contains('first'))
                first.complete();
            }
            return response.statusCode;
          });
          await arrived.future.timeout(const Duration(seconds: 3));
          if (!silent) await first.future.timeout(const Duration(seconds: 2));
          await app.auth.revokeDevice(device);
          if (!silent) hold.complete(); // A new chunk arrives before the timer.
          final status = await streamDone.timeout(const Duration(seconds: 3));
          expect(status, native && silent ? 401 : 200);
          expect(received, isNot(contains('late')));
          expect(received, isNot(contains('event: done')));
          expect(app.db.latestSeq, record['seq']);
          final after =
              await http.get(base.resolve('ai/sessions'), headers: headers);
          expect(after.statusCode, 401);
        });
      }
    }
  });
}
