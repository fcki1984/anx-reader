import 'ai_failure.dart';
import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:anx_reader/service/network/certificate_trust.dart';
import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';

/// OpenAI-compatible streaming clients return cache details in a usage-only
/// SSE event. LangChain maps token totals but drops prompt_tokens_details, so
/// retain only the small provider usage fragment and associate it by response
/// ID. This is per model/client and safe when requests overlap.
class ChatCompletionsUsageClient extends http.BaseClient {
  ChatCompletionsUsageClient({http.Client? inner})
      : _inner = inner ?? http.Client();

  final http.Client _inner;
  final Map<String, int> _cacheReadsByResponse = {};

  int? takeCacheReadTokens(String responseId) =>
      _cacheReadsByResponse.remove(responseId);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    if (!(response.headers['content-type']?.contains('text/event-stream') ??
        false)) {
      return response;
    }

    var pending = '';
    var finished = false;
    void inspectLine(String line) {
      if (!line.startsWith('data:')) return;
      final payload = line.substring(5).trimLeft();
      if (payload.trim() == '[DONE]') {
        finished = true;
        return;
      }
      if (!payload.contains('"usage"') && !payload.contains('"finish_reason"'))
        return;
      try {
        final event = jsonDecode(payload);
        if (event is! Map) return;
        final choices = event['choices'];
        if (choices is List &&
            choices.any((c) => c is Map && c['finish_reason'] != null)) {
          finished = true;
        }
        final id = event['id'];
        final usage = event['usage'];
        if (id is! String || id.isEmpty || usage is! Map) return;
        final details = usage['prompt_tokens_details'];
        final cacheRead = details is Map
            ? details['cached_tokens'] ?? details['cache_read_input_tokens']
            : usage['cache_read_input_tokens'];
        if (cacheRead is int && cacheRead >= 0) {
          if (!_cacheReadsByResponse.containsKey(id) &&
              _cacheReadsByResponse.length >= 32) {
            _cacheReadsByResponse.remove(_cacheReadsByResponse.keys.first);
          }
          _cacheReadsByResponse[id] = cacheRead;
        }
      } on FormatException {
        // Ignore malformed vendor events; token totals remain available from
        // the normal model adapter.
      }
    }

    final body = response.stream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (bytes, sink) {
          pending += utf8.decode(bytes, allowMalformed: true);
          var newline = pending.indexOf('\n');
          while (newline >= 0) {
            inspectLine(pending.substring(0, newline).replaceFirst('\r', ''));
            pending = pending.substring(newline + 1);
            newline = pending.indexOf('\n');
          }
          // Avoid retaining arbitrarily large unterminated proxy data.
          if (pending.length > 256 * 1024)
            pending = pending.substring(pending.length - 256 * 1024);
          sink.add(bytes);
        },
        handleError: (error, stack, sink) => sink.addError(error, stack),
        handleDone: (sink) {
          inspectLine(pending.replaceFirst('\r', ''));
          if (!finished && response.statusCode == 200)
            sink.addError(AiFailure.interrupted);
          sink.close();
        },
      ),
    );

    return http.StreamedResponse(
      body,
      response.statusCode,
      contentLength: response.contentLength,
      request: response.request,
      headers: response.headers,
      isRedirect: response.isRedirect,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() {
    _cacheReadsByResponse.clear();
    _inner.close();
  }
}

class ChatCompletionsUsageModel extends ChatOpenAI {
  factory ChatCompletionsUsageModel({
    required String? apiKey,
    required String baseUrl,
    required String serviceId,
    http.Client? client,
    Map<String, String>? headers,
    required ChatOpenAIOptions defaultOptions,
  }) {
    final usage = ChatCompletionsUsageClient(
      inner: client ?? CertificateTrustService.client(serviceId),
    );
    return ChatCompletionsUsageModel._(
      usage,
      apiKey: apiKey,
      baseUrl: baseUrl,
      headers: headers,
      defaultOptions: defaultOptions,
    );
  }

  ChatCompletionsUsageModel._(
    this.usageClient, {
    required String? apiKey,
    required String baseUrl,
    Map<String, String>? headers,
    required ChatOpenAIOptions defaultOptions,
  }) : super(
          apiKey: apiKey,
          baseUrl: baseUrl,
          headers: headers,
          defaultOptions: defaultOptions,
          client: usageClient,
        );

  final ChatCompletionsUsageClient usageClient;

  @override
  void close() {
    usageClient.close();
    super.close();
  }

  @override
  Stream<ChatResult> stream(PromptValue input, {ChatOpenAIOptions? options}) {
    return super.stream(input, options: options).map((result) {
      final cacheReads = usageClient.takeCacheReadTokens(result.id);
      if (cacheReads == null) return result;
      return ChatResult(
        id: result.id,
        output: result.output,
        finishReason: result.finishReason,
        metadata: {...result.metadata, 'cacheReadTokens': cacheReads},
        usage: result.usage,
        streaming: result.streaming,
      );
    });
  }
}
