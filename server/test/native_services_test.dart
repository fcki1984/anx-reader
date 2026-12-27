import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_cloud_server/server.dart';
import 'package:anx_cloud_server/services/cloud_services_config.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf;
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AnxCloudApp app;
  late HttpServer listener, provider;
  late CloudServicesConfigStore config;
  late Map<String, String> headers;
  late Uri base;
  late List<({String path, String? key, Map body})> calls;
  late int status;
  String getUrl() => 'http://127.0.0.1:${provider.port}/v1';
  Map<String, dynamic> providerData() => {
        'id': 'cloud',
        'model': 'default',
        'protocol': 'openai',
        'baseUrl': getUrl(),
        'apiKey': 'mock-primary',
        'apiKeys': [
          {'id': 'a', 'key': 'mock-secondary', 'label': '工作'},
          {'id': 'off', 'key': 'mock-stopped', 'enabled': false},
        ],
        'models': ['responses', 'anthropic', 'gemini', '自选模型'],
        'contextLimit': 65536,
        'modelProtocols': {
          'responses': 'responses',
          'anthropic': 'anthropic',
          'gemini': 'gemini'
        },
        'modelContextLimits': {'responses': 16384, 'gemini': 4096},
      };
  Future<Map> configure(Map<String, dynamic> providerData,
      {int rpm = 0}) async {
    final result = await config.updateConfig(incoming: {
      'ai': {
        'activeProviderId': 'cloud',
        'providers': [providerData],
        'rpm': rpm,
        'routes': {
          'translate': {'id': 'cloud', 'model': 'responses'}
        }
      },
      'search': {'baseUrl': '${getUrl()}/search', 'apiKey': 'mock-tavily'},
    }, sourceDevice: 'admin');
    return result.$2;
  }

  Future<http.Response> request(String model,
          {String protocol = 'openai',
          bool live = false,
          String? affinity,
          int? version,
          Map? body,
          String? route,
          Map<String, String>? other}) =>
      http.post(base.resolve(route ?? '/api/services/model/cloud'),
          headers: {
            ...headers,
            'x-anx-services-version': (version ?? config.revision).toString(),
            'x-anx-protocol': protocol,
            'x-anx-model': base64Url.encode(utf8.encode(model)),
            'x-anx-stream': live ? '1' : '0',
            if (affinity != null) 'x-anx-affinity': affinity,
            ...?other
          },
          body: jsonEncode(body ??
              (protocol == 'gemini'
                  ? {'contents': []}
                  : {'model': model, 'stream': live, 'messages': []})));
  setUp(() async {
    root = Directory.systemTemp.createTempSync('anx-service-device-');
    app = AnxCloudApp(dataDir: root.path);
    config = app.servicesConfig;
    listener = await shelf.serve(app.buildHandler(), '127.0.0.1', 0);
    base = Uri.parse('http://127.0.0.1:${listener.port}');
    final login = await app.auth
        .issueDeviceToken(deviceName: 'test-phone', platform: 'android');
    headers = {
      'authorization': 'Bearer ${login.token}',
      'x-anx-library': app.db.libraryId,
      'x-anx-generation': app.db.generation,
    };
    status = 200;
    calls = [];
    provider = await HttpServer.bind('127.0.0.1', 0);
    provider.listen((r) async {
      final body = jsonDecode(await utf8.decoder.bind(r).join()) as Map;
      final key = r.headers.value('authorization') ??
          r.headers.value('x-api-key') ??
          r.headers.value('x-goog-api-key');
      expect(r.headers.value('x-anx-library'), isNull);
      expect(r.headers.value('cookie'), isNull);
      calls.add((path: r.uri.toString(), key: key, body: body));
      r.response.statusCode = status;
      if (status >= 300) {
        r.response.headers.set('location', '${getUrl()}/unexpected');
        r.response.write('synthetic confidential detail');
      } else if (r.uri.path.endsWith('/search')) {
        r.response.write(jsonEncode({
          'results': [
            {
              'url': 'https://example.org',
              'title': 'Example',
              'content': 'sample'
            },
            {'url': 'https://example.org/2', 'content': 'mock-tavily'}
          ]
        }));
      } else if (body['stream'] == true || r.uri.query == 'alt=sse') {
        r.response.write('data: ok\n\n');
      } else {
        r.response.write('{"ok":true}');
      }
      await r.response.close();
    });
  });
  tearDown(() async {
    await listener.close(force: true);
    await provider.close(force: true);
    await app.close();
    root.deleteSync(recursive: true);
  });
  test('an enabled primary key stays available when extra keys are off',
      () async {
    final view = await configure({
      ...providerData(),
      'apiKeys': [
        {'id': 'off', 'key': 'mock-stopped', 'enabled': false}
      ]
    });
    final masked = view['ai']['providers'].single;
    expect(masked['available'], isTrue);
    expect(jsonEncode(view), isNot(contains('mock-')));
    final oldVersion = config.revision;
    await configure({...providerData(), 'baseUrl': '${getUrl()}/changed'});
    final result = await http.post(base.resolve('/api/services/test-ai'),
        headers: headers,
        body: jsonEncode({'revision': oldVersion, 'providerId': 'cloud'}));
    expect(result.statusCode, 409);
    expect(calls, isEmpty);
  });

  test(
      'each SDK is limited to configured model, version, path and server credentials',
      () async {
    final view = await configure(providerData());
    expect(view['revision'], config.revision);
    expect(jsonEncode(view), isNot(contains('mock-')));
    expect(view['translate']['effectiveModel'], 'responses');
    expect(view['translate']['effectiveProtocol'], 'responses');
    expect(config.forScene('translate')!['contextLimit'], 16384);
    expect(config.resolveAiProvider()!['contextLimit'], 65536);
    expect(config.modelChoice('["cloud","gemini"]')!['contextLimit'], 4096);
    for (final (protocol, model, end) in [
      ('openai', 'default', '/v1/chat/completions'),
      ('openai', '自选模型', '/v1/chat/completions'),
      ('responses', 'responses', '/v1/responses'),
      ('anthropic', 'anthropic', '/v1/messages'),
      ('gemini', 'gemini', '/v1/models/gemini:generateContent'),
    ]) {
      for (final live in [false, true]) {
        final resp = await request(model,
            protocol: protocol,
            live: live,
            affinity: 'a' * 64,
            other: {'cookie': 'unused=bad', 'x-api-key': 'ignored'});
        expect(resp.statusCode, 200, reason: resp.body);
        expect(resp.body, live ? 'data: ok\n\n' : '{"ok":true}');
        expect(
            calls.last.path,
            live && protocol == 'gemini'
                ? '/v1/models/gemini:streamGenerateContent?alt=sse'
                : end);
        expect(
            calls.last.key,
            {'gemini', 'anthropic'}.contains(protocol)
                ? 'mock-primary'
                : 'Bearer mock-primary');
      }
    }
    await request('default', affinity: 'b' * 64);
    expect(calls.last.key, 'Bearer mock-secondary');
    await request('default', affinity: 'a' * 64);
    expect(calls.last.key, 'Bearer mock-primary');
    final n = calls.length;
    expect((await request('not-configured')).statusCode, 400);
    expect((await request('responses')).statusCode, 400);
    expect((await request('default', body: {'model': 'unselected'})).statusCode,
        400);
    expect((await request('default', version: 0)).statusCode, 409);
    expect((await request('default', affinity: 'raw private title')).statusCode,
        400);
    expect(
        (await request('default', other: {'authorization': 'Bearer obsolete'}))
            .statusCode,
        401);
    expect(
        (await request('default', other: {'x-anx-library': 'other'}))
            .statusCode,
        409);
    expect(
        (await http.post(base.resolve('/api/services/model/cloud'),
                headers: headers))
            .statusCode,
        409);
    expect(calls, hasLength(n));
    final search = await request('default',
        route: '/api/services/search',
        body: {
          'query': 'public',
          'max_results': 3,
          'baseUrl': 'https://ignored.invalid'
        });
    expect(calls.last.path, '/v1/search');
    expect(calls.last.key, 'Bearer mock-tavily');
    expect(calls.last.body, {'query': 'public', 'max_results': 3});
    expect(jsonDecode(search.body)['results'], hasLength(1));
    expect(search.body, isNot(contains('mock-')));
    for (final error in [401, 413, 429, 502, 307]) {
      status = error;
      final result = await request('default');
      expect(result.statusCode, error == 307 ? 502 : error);
      expect(result.body, isNot(contains('synthetic confidential')));
      expect(result.headers['location'], isNull);
    }
    expect(calls, hasLength(n + 6));
  });
  test(
      'updating the catalogue preserves keys by ID, never at another address or protocol',
      () async {
    final first = await configure(providerData());
    final old = first['revision'];
    final visible = first['ai']['providers'].single as Map<String, dynamic>;
    final second = await configure({...visible, 'primaryEnabled': false});
    expect(second['ai']['providers'].single['available'], true);
    expect((await request('default')).statusCode, 200);
    expect(calls.single.key, 'Bearer mock-secondary');
    final conflict = await http.put(base.resolve('/api/services/config'),
        headers: headers,
        body: jsonEncode({
          'revision': old,
          'ai': {'providers': []}
        }));
    expect(conflict.statusCode, 409);
    expect((await request('default', version: old)).statusCode, 409);
    for (final route in ['translate', 'tts/synthesize', 'services/search']) {
      expect(
          (await request('default', version: old, route: '/api/$route'))
              .statusCode,
          409);
    }
    await configure({
      ...visible,
      'primaryEnabled': false,
      'apiKeys': [
        {'id': 'a', 'enabled': false}
      ]
    });
    expect(config.resolveAiProvider(), null);
    expect((await request('default')).statusCode, 400);
    expect(calls, hasLength(1));
    for (final override in [
      {'baseUrl': '${getUrl()}/other'},
      {'protocol': 'responses'}
    ]) {
      await configure(providerData());
      await configure({...visible, ...override});
      final raw = config.loadRawConfig()['ai'];
      expect(jsonEncode(raw), isNot(contains('mock-')));
      expect(config.resolveAiProvider(), null);
    }
    for (final url in [
      'https://secret@invalid.example',
      'https://invalid.example/path?key=s',
      'https://example.org/#fake'
    ]) {
      await expectLater(
          configure({...visible, 'baseUrl': url}), throwsFormatException);
    }
    await expectLater(
        configure({
          ...visible,
          'modelContextLimits': {'responses': 50}
        }),
        throwsFormatException);
    await expectLater(
        configure({
          ...visible,
          'apiKeys': [
            {'id': 'a'},
            {'id': 'a'}
          ]
        }),
        throwsFormatException);
    await expectLater(
        configure({
          ...visible,
          'modelProtocols': {'default': 'unavailable'}
        }),
        throwsFormatException);
  });
  test(
      'queued requests are cancelled after revocation or a changed service, no stale dispatch',
      () async {
    await configure(providerData(), rpm: 1);
    expect((await request('default')).statusCode, 200);
    final queued = request('default');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(calls, hasLength(1));
    await configure({...providerData(), 'enabled': false}, rpm: 1);
    expect((await queued.timeout(const Duration(seconds: 3))).statusCode, 409);
    expect(calls, hasLength(1));
    expect(config.forScene('translate'), isNull);
    await configure({...providerData(), 'enabled': true}, rpm: 1);
    final device = app.db.db
        .select('SELECT device_id FROM devices')
        .first['device_id'] as String;
    final revoked = request('default');
    await Future<void>.delayed(const Duration(milliseconds: 120));
    app.db.db.execute(
        'UPDATE devices SET revoked_at_ms=1 WHERE device_id=?', [device]);
    expect((await revoked.timeout(const Duration(seconds: 3))).statusCode, 401);
    expect(calls, hasLength(1));
  });
}
