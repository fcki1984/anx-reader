import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer server;
  late Uri base;
  late Map<String, String> headers;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('rapid-ocr-settings-');
    app = AnxCloudApp(dataDir: root.path);
    server = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${server.port}/api/');
    final session =
        await app.auth.issueDeviceToken(deviceName: 'test', platform: 'web');
    headers = {
      'authorization': 'Bearer ${session.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
      'content-type': 'application/json',
    };
  });

  tearDown(() async {
    await server.close(force: true);
    await app.close();
    await root.delete(recursive: true);
  });

  test('GET defaults to one; PUT persists a checked cloud preference',
      () async {
    final initial =
        await http.get(base.resolve('services/config'), headers: headers);
    expect(initial.statusCode, 200);
    final config = jsonDecode(initial.body) as Map;
    expect(config['rapidOcr'], {'threads': 1});

    final saved = await http.put(base.resolve('services/config'),
        headers: headers,
        body: jsonEncode({
          'revision': config['revision'],
          'rapidOcr': {'threads': 4}
        }));
    expect(saved.statusCode, 200, reason: saved.body);
    expect(
        (jsonDecode(saved.body) as Map)['config']['rapidOcr'], {'threads': 4});
    expect(app.servicesConfig.rapidOcrThreads, 4);
  });

  test('PUT rejects values outside the three supported choices', () async {
    final initial =
        await http.get(base.resolve('services/config'), headers: headers);
    final revision = (jsonDecode(initial.body) as Map)['revision'];
    for (final threads in [0, 3, 8, 2.0, '2']) {
      final response = await http.put(base.resolve('services/config'),
          headers: headers,
          body: jsonEncode({
            'revision': revision,
            'rapidOcr': {'threads': threads}
          }));
      expect(response.statusCode, 400, reason: response.body);
      expect((jsonDecode(response.body) as Map)['error'], 'invalid_rapid_ocr');
      expect(app.servicesConfig.rapidOcrThreads, 1);
    }
  });

  test('an unavailable unrelated service key falls back to one thread',
      () async {
    await app.servicesConfig.updateConfig(
      incoming: {
        'rapidOcr': {'threads': 4}
      },
      sourceDevice: 'settings',
    );
    await File('${root.path}/secrets/services.key').delete();
    expect(app.servicesConfig.rapidOcrThreads, 1);
  });
}
