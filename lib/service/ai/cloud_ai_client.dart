import 'dart:convert';

import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/sync/cloud/cloud_service_profile.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:http/http.dart' as http;

import 'cloud_ai.dart';

/// The SDK builds the native protocol body. Its headers, target URL, cookies
/// and query string are never forwarded to the cloud library.
class CloudAiClient extends http.BaseClient {
  CloudAiClient(this.provider, {String? sessionId, this.taskOutput = false})
      : _cloud = CloudServiceProfile.client('ai'),
        affinity = sessionId == null || sessionId.isEmpty
            ? null
            : sha256.convert(utf8.encode(sessionId)).toString();

  final CloudServiceClient _cloud;
  final AiProvider provider;
  final bool taskOutput;
  final String? affinity;
  final _cancel = CancelToken();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_cancel.isCancelled ||
        request.method != 'POST' ||
        !CloudAi.isVirtual(provider) ||
        !CloudAi.available(provider) ||
        provider.protocol != provider.protocolFor(provider.model)) {
      throw StateError('AI service or model unavailable');
    }
    final data = await request.finalize().toBytes();
    final gemini = provider.protocol == AiProtocol.gemini;
    final bool streaming;
    if (gemini) {
      final path = request.url.path;
      if (!path.endsWith(':generateContent') &&
          !path.endsWith(':streamGenerateContent')) {
        throw StateError('Unknown model request');
      }
      streaming = path.endsWith(':streamGenerateContent');
    } else {
      final body = jsonDecode(utf8.decode(data));
      if (body is! Map || body['model'] != provider.model) {
        throw StateError('Unexpected model request');
      }
      streaming = body['stream'] == true;
    }
    return _cloud.forward(
        '/api/services/model/${Uri.encodeComponent(provider.id)}',
        Stream.value(data),
        {
          'x-anx-model': base64Url.encode(utf8.encode(provider.model)),
          'x-anx-protocol': CloudAi.wireProtocol(provider.protocol),
          'x-anx-stream': streaming ? '1' : '0',
          'x-anx-output-mode': taskOutput ? 'task' : 'provider',
          if (affinity != null) 'x-anx-affinity': affinity!,
        },
        cancelToken: _cancel);
  }

  @override
  void close() {
    if (!_cancel.isCancelled) _cancel.cancel();
  }
}
