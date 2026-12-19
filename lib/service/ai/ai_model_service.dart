import 'dart:convert';

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:http/http.dart' as http;

/// Fetch IDs from the same API base used for generation. A gateway can expose
/// both OpenAI protocols through a single model list.
Future<List<String>> fetchAiModels({
  required String url,
  required String apiKey,
  AiProtocol protocol = AiProtocol.openai,
  String serviceId = 'ai-model-catalog',
  Duration timeout = const Duration(seconds: 10),
}) async {
  final base = Uri.parse(aiBaseUrl(url) ?? '');
  if (!{'https', 'http'}.contains(base.scheme) || base.host.isEmpty) {
    throw const FormatException('Invalid provider URL');
  }
  final segments = [...base.pathSegments];
  if (segments.lastOrNull == 'models') segments.removeLast();
  final gemini = protocol == AiProtocol.gemini;
  if (gemini &&
      !RegExp(r'^v\d+(alpha|beta)?$').hasMatch(segments.lastOrNull ?? '')) {
    segments.add('v1beta');
  }
  final endpoint = base.replace(pathSegments: [...segments, 'models']);
  final key = apiKey.trim();
  final headers = switch (protocol) {
    AiProtocol.claude => {'x-api-key': key, 'anthropic-version': '2023-06-01'},
    AiProtocol.gemini => {'x-goog-api-key': key},
    _ => {'Authorization': 'Bearer $key'},
  };

  final ids = <String>{};
  final seenTokens = <String>{};
  final client = CertificateTrustService.client(serviceId);
  var next = endpoint;
  try {
    while (true) {
      final request = http.Request('GET', next)
        ..followRedirects = false
        ..headers.addAll(headers);
      final response = await client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      if (response.statusCode != 200) {
        // Upstream errors can echo API credentials or request contents.
        throw http.ClientException('HTTP ${response.statusCode}');
      }

      final body = jsonDecode(utf8.decode(response.bodyBytes)) as Map;
      final models = body[gemini ? 'models' : 'data'] as List;
      for (final item in models) {
        final raw = item is Map ? item[gemini ? 'name' : 'id'] : item;
        if (raw is! String) continue;
        final id = gemini
            ? raw.trim().replaceFirst(RegExp(r'^models/'), '')
            : raw.trim();
        if (id.isNotEmpty) ids.add(id);
      }

      final token = gemini
          ? body['nextPageToken']
          : protocol == AiProtocol.claude && body['has_more'] == true
              ? body['last_id']
              : null;
      if (token is! String || token.isEmpty || !seenTokens.add(token)) break;
      next = endpoint.replace(queryParameters: {
        ...endpoint.queryParametersAll,
        (gemini ? 'pageToken' : 'after_id'): token,
      });
    }
  } finally {
    client.close();
  }
  return ids.toList()..sort();
}
