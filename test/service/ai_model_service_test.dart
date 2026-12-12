import 'dart:convert';

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/ai_model_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final protocol in [AiProtocol.openai, AiProtocol.responses]) {
    test('${protocol.code} fetches IDs from the normalized gateway URL',
        () async {
      final path =
          protocol == AiProtocol.openai ? 'chat/completions' : 'responses';
      final ids = await http.runWithClient(
        () => fetchAiModels(
          url: 'https://proxy.test/openai/v1/$path/?tenant=x',
          protocol: protocol,
          apiKey: ' fake ',
        ),
        () => MockClient((request) async {
          expect(request.url.toString(),
              'https://proxy.test/openai/v1/models?tenant=x');
          expect(request.headers['Authorization'], 'Bearer fake');
          expect(request.followRedirects, isFalse);
          return http.Response.bytes(
              utf8.encode(jsonEncode({
                'data': [
                  {'id': ' z '},
                  {'id': 'z'},
                  {'id': 'a'},
                  {'id': '中文模型'},
                  {'name': 'no-id'},
                  null,
                  '  ',
                ],
              })),
              200);
        }),
      );
      expect(ids, ['a', 'z', '中文模型']);
    });
  }

  test('Claude uses provider headers and follows after_id', () async {
    final ids = await http.runWithClient(
      () => fetchAiModels(
        url: 'https://api.test/v1/messages',
        protocol: AiProtocol.claude,
        apiKey: 'fake',
      ),
      () => MockClient((request) async {
        expect(request.url.path, '/v1/models');
        expect(request.headers['x-api-key'], 'fake');
        expect(request.headers['anthropic-version'], '2023-06-01');
        final next = request.url.queryParameters['after_id'];
        if (next != null) {
          expect(next, 'b');
          return http.Response('{"data":[{"id":"c"}]}', 200);
        }
        return http.Response(
            '{"data":[{"id":"b"}],"has_more":true,"last_id":"b"}', 200);
      }),
    );
    expect(ids, ['b', 'c']);
  });

  test('Gemini handles an unversioned base, paging and models/ prefix',
      () async {
    final ids = await http.runWithClient(
      () => fetchAiModels(
        url: 'https://api.test',
        protocol: AiProtocol.gemini,
        apiKey: 'fake',
      ),
      () => MockClient((request) async {
        expect(request.url.path, '/v1beta/models');
        expect(request.headers['x-goog-api-key'], 'fake');
        final next = request.url.queryParameters['pageToken'];
        if (next != null) {
          expect(next, 'x');
          return http.Response('{"models":[{"name":"models/b"}]}', 200);
        }
        return http.Response(
            '{"models":[{"name":"models/a"}],"nextPageToken":"x"}', 200);
      }),
    );
    expect(ids, ['a', 'b']);
  });

  test('HTTP errors never echo a provider response or URL', () async {
    final result = http.runWithClient(
      () => fetchAiModels(
          url: 'https://api.test/v1?token=secret', apiKey: 'fake'),
      () => MockClient((_) async => http.Response('secret', 401)),
    );
    await expectLater(
        result,
        throwsA(isA<http.ClientException>()
            .having((error) => error.message, 'message', 'HTTP 401')
            .having((error) => error.uri, 'uri', isNull)));
  });
}
