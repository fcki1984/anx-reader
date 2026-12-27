import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;

import 'package:langchain/langchain.dart';
import 'package:langchain_openai/langchain_openai.dart';

import 'package:anx_reader/service/network/certificate_trust.dart';
import 'langchain_ai_config.dart';

typedef _Json = Map<String, dynamic>;

/// Stateless Responses requests for one runner. The LangChain adapter loses
/// reasoning items and emits the full text again on response.completed.
class ResponsesChatModel extends BaseChatModel<ChatOpenAIResponsesOptions> {
  ResponsesChatModel(this._config, {this.promptCacheKey})
      : super(
          defaultOptions: ChatOpenAIResponsesOptions(
            model: _config.model,
            store: false,
            temperature: _config.temperature,
            topP: _config.topP,
            maxOutputTokens: _config.maxOutputTokens ?? _config.maxTokens,
            reasoningEffort: ChatOpenAIResponsesReasoningEffort.values
                .where((effort) => effort.name == _config.reasoningEffort.code)
                .firstOrNull,
          ),
        );

  final LangchainAiConfig _config;
  final String? promptCacheKey;
  bool _omitCacheKey = false;
  bool _inlineInstructions = false;
  final _clients = <HttpClient>{};
  // The runner rebuilds AIChatMessages between tool rounds. The first call
  // identifies the original ordered output, including opaque reasoning items.
  final _toolTurns = <String, List<_Json>>{};

  @override
  String get modelType => 'openai-responses';

  @override
  Future<ChatResult> invoke(
    PromptValue input, {
    ChatOpenAIResponsesOptions? options,
  }) =>
      _request(input, options, streaming: false).reduce((a, b) => a.concat(b));

  @override
  Stream<ChatResult> stream(
    PromptValue input, {
    ChatOpenAIResponsesOptions? options,
  }) =>
      _request(input, options, streaming: true);

  Stream<ChatResult> _request(
    PromptValue input,
    ChatOpenAIResponsesOptions? options, {
    required bool streaming,
  }) {
    return Stream.multi((controller) async {
      final proxy = _config.client;
      final client = proxy == null
          ? CertificateTrustService.createClient(
              'ai-provider:${_config.identifier}',
            )
          : null;
      if (client != null) _clients.add(client);
      void dispose() {
        if (client != null && _clients.remove(client)) {
          client.close(force: true);
        }
      }

      // An async* generator alone can wait indefinitely for the next byte
      // when the user stops a request before the server sends any headers.
      controller.onCancel = () {
        dispose();
        proxy?.close();
      };
      try {
        final base = Uri.parse(_config.baseUrl ?? 'https://api.openai.com/v1');
        final path = base.path.replaceFirst(RegExp(r'/+$'), '');
        final uri = base.replace(
          path: path.endsWith('/responses') ? path : '$path/responses',
        );
        late Stream<List<int>> response;
        late int status;
        while (!controller.isClosed) {
          final payload =
              _body(input, defaultOptions.merge(options), streaming);
          final data = utf8.encode(jsonEncode(payload));
          if (proxy != null) {
            final request = http.Request('POST', uri)..bodyBytes = data;
            final received = await proxy.send(request);
            response = received.stream;
            status = received.statusCode;
          } else {
            final request = await client!.postUrl(uri);
            request.headers
              ..contentType = ContentType.json
              ..set(
                  HttpHeaders.acceptHeader,
                  streaming
                      ? 'text/event-stream, application/json'
                      : 'application/json');
            if (_config.apiKey.isNotEmpty) {
              request.headers.set(
                  HttpHeaders.authorizationHeader, 'Bearer ${_config.apiKey}');
            }
            _config.headers.forEach(request.headers.set);
            request.add(data);
            final received = await request.close();
            response = received;
            status = received.statusCode;
          }
          if (status < 200 || status >= 300) {
            if (status == 400 || status == 413) {
              // Gateways sometimes echo the prompt. Surface only a known code.
              final bytes = <int>[];
              await for (final part
                  in response.timeout(const Duration(seconds: 5))) {
                if (bytes.length + part.length > 16384) break;
                bytes.addAll(part);
              }
              try {
                final body = jsonDecode(utf8.decode(bytes));
                // Retry once only when the gateway explicitly rejects this
                // optional parameter, never on a timeout or a generation error.
                if (status == 400 &&
                    promptCacheKey != null &&
                    body is Map &&
                    body['error'] is Map) {
                  final error = body['error'] as Map;
                  final message = error['message'].toString().toLowerCase();
                  bool rejected(String key) =>
                      error['param'] == key ||
                      (message.contains(key) &&
                          RegExp(r'unsupported|not supported|unknown|unrecognized|unexpected|not permitted|extra inputs')
                              .hasMatch(message));
                  if (payload.containsKey('prompt_cache_key') &&
                      rejected('prompt_cache_key')) {
                    _omitCacheKey = true;
                    continue;
                  }
                  if (!_inlineInstructions &&
                      options?.instructions == null &&
                      payload.containsKey('instructions') &&
                      rejected('instructions')) {
                    // Retry with the identical system message in input. Never
                    // omit role, privacy or formatting instructions.
                    _inlineInstructions = true;
                    continue;
                  }
                }
                if (body is Map && _contextError(body['error'])) {
                  throw const _ResponsesError('context_length_exceeded');
                }
              } on FormatException {
                // Otherwise report only the HTTP status.
              }
            }
            throw _ResponsesError('HTTP $status');
          }
          break;
        }
        if (controller.isClosed) return;
        final output = _Output({
          for (final tool in defaultOptions.merge(options).tools ?? const [])
            if (_acceptsEmptyObject(tool.inputJsonSchema)) tool.name,
        });
        await for (final event in _events(response)) {
          if (controller.isClosed) return;
          final chunk = output.add(event);
          if (chunk != null) {
            final calls = chunk.output.toolCalls;
            if (calls.isNotEmpty) {
              _toolTurns[calls.first.id] = output.items.values.toList();
            }
            controller.add(chunk);
            if (chunk.finishReason != FinishReason.unspecified) return;
          }
        }
        throw const _ResponsesError('Stream ended before completion');
      } catch (error, stack) {
        // HTTP exceptions can contain a signed URL, and decoder exceptions
        // can contain prompt text or arguments echoed by a gateway.
        if (!controller.isClosed) {
          controller.addError(
            error is _ResponsesError
                ? error
                : _ResponsesError(error is IOException
                    ? 'Connection failed'
                    : 'Invalid response'),
            stack,
          );
        }
      } finally {
        // Stream.multi also invokes onCancel after normal completion. Keep
        // the shared cloud client open for subsequent tool rounds.
        controller.onCancel = null;
        dispose();
        controller.close();
      }
    });
  }

  _Json _body(
      PromptValue input, ChatOpenAIResponsesOptions options, bool streaming) {
    final tools = options.tools;
    final messages = input.toChatMessages();
    // Some Responses gateways install their own default instructions when
    // this field is absent. Only promote the session's static first message.
    // Later system messages (memory, context) must keep their original order.
    final promote = promptCacheKey != null &&
        !_inlineInstructions &&
        options.instructions == null &&
        messages.length > 1 &&
        messages.first is SystemChatMessage &&
        (messages.first as SystemChatMessage).content.trim().isNotEmpty;
    return {
      'model': options.model,
      'store': false,
      'stream': streaming,
      if (!_omitCacheKey && promptCacheKey != null)
        'prompt_cache_key': promptCacheKey,
      'input': messages.skip(promote ? 1 : 0).expand(_inputItems).toList(),
      if (promote)
        'instructions': (messages.first as SystemChatMessage).content,
      if (options.instructions != null) 'instructions': options.instructions,
      if (options.temperature != null) 'temperature': options.temperature,
      if (options.topP != null) 'top_p': options.topP,
      if (options.maxOutputTokens != null)
        'max_output_tokens': options.maxOutputTokens,
      if (options.reasoningEffort != null)
        'reasoning': {'effort': options.reasoningEffort!.name},
      if (tools != null && tools.isNotEmpty) ...{
        'include': ['reasoning.encrypted_content'],
        'tools': [
          for (final tool in tools)
            {
              'type': 'function',
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputJsonSchema,
              'strict': tool.strict,
            },
        ],
        if (options.parallelToolCalls != null)
          'parallel_tool_calls': options.parallelToolCalls,
        if (options.toolChoice case final choice?)
          'tool_choice': switch (choice) {
            ChatToolChoiceForced(:final name) => {
                'type': 'function',
                'name': name
              },
            _ => choice.toMap()['type'],
          },
      },
    };
  }

  Iterable<_Json> _inputItems(ChatMessage message) sync* {
    switch (message) {
      case SystemChatMessage():
        yield {'role': 'system', 'content': message.content};
      case CustomChatMessage():
        yield {'role': message.role, 'content': message.content};
      case HumanChatMessage(:final content):
        yield {
          'role': 'user',
          'content': content is ChatMessageContentText
              ? content.text
              : _parts(content).toList(),
        };
      case AIChatMessage():
        final turn = _toolTurns[message.toolCalls.firstOrNull?.id];
        if (turn != null) {
          // Responses also replays reasoning and provider-specific IDs. Honor
          // compacted call arguments without losing the other output items.
          for (final item in turn) {
            if (item['type'] == 'function_call' &&
                item['name'] == 'render_visualization') {
              final call = message.toolCalls
                  .where((c) => c.id == item['call_id'])
                  .firstOrNull;
              if (call != null) {
                yield {...item, 'arguments': call.argumentsRaw};
                continue;
              }
            }
            yield item;
          }
          return;
        }
        if (message.content.isNotEmpty) {
          yield {'role': 'assistant', 'content': message.content};
        }
        for (final call in message.toolCalls) {
          yield {
            'type': 'function_call',
            'call_id': call.id,
            'name': call.name,
            'arguments': call.argumentsRaw.isEmpty
                ? jsonEncode(call.arguments)
                : call.argumentsRaw,
          };
        }
      case ToolChatMessage():
        yield {
          'type': 'function_call_output',
          'call_id': message.toolCallId,
          'output': message.content,
        };
    }
  }

  Iterable<_Json> _parts(ChatMessageContent part) sync* {
    switch (part) {
      case ChatMessageContentText():
        yield {'type': 'input_text', 'text': part.text};
      case ChatMessageContentImage():
        final data = part.data.trim();
        final url = data.startsWith('http://') ||
            data.startsWith('https://') ||
            data.startsWith('data:');
        yield {
          'type': 'input_image',
          'image_url':
              url ? data : 'data:${part.mimeType ?? 'image/png'};base64,$data',
          'detail': part.detail.name,
        };
      case ChatMessageContentMultiModal():
        yield* part.parts.expand(_parts);
    }
  }

  @override
  Future<List<int>> tokenize(PromptValue promptValue,
          {ChatOpenAIResponsesOptions? options}) =>
      throw UnsupportedError('Responses does not support local tokenization');

  @override
  void close() {
    _config.client?.close();
    for (final client in _clients) {
      client.close(force: true);
    }
    _clients.clear();
    _toolTurns.clear();
  }
}

/// Gateways may ignore stream=true and send a single JSON response instead.
Stream<_Json> _events(Stream<List<int>> response) async* {
  final data = StringBuffer();
  var isJson = false;
  var event = '';
  _Json decode() {
    final text = data.toString();
    data.clear();
    if (text == '[DONE]') return {'type': 'response.completed'};
    final json = jsonDecode(text) as _Json;
    if (event.isNotEmpty && event != 'message') json['type'] ??= event;
    event = '';
    return json;
  }

  await for (final line
      in response.transform(utf8.decoder).transform(const LineSplitter())) {
    if (isJson || line.trimLeft().startsWith('{')) {
      isJson = true;
      data.writeln(line);
    } else if (line.startsWith('event:')) {
      event = line.substring(6).trim();
    } else if (line.startsWith('data:')) {
      if (data.isNotEmpty) data.writeln();
      data.write(line.substring(5).trim());
    } else if (line.isEmpty && data.isNotEmpty) {
      yield decode();
    }
  }
  if (data.isNotEmpty) yield decode();
}

bool _contextError(Object? error) =>
    error is Map &&
    (error['code'] == 'context_length_exceeded' ||
        error['type'] == 'context_length_exceeded');

// The tools published by the reader use flat object schemas. Do not
// interpret a missing payload as permission to run a required-argument tool.
bool _acceptsEmptyObject(_Json schema) {
  final required = schema['required'];
  return schema['type'] == 'object' &&
      (required == null || required is List && required.isEmpty) &&
      (schema['minProperties'] ?? 0) == 0 &&
      !schema.keys.any(const {
        'anyOf',
        'oneOf',
        'allOf',
        'not',
        'if',
        'const',
        'enum',
        r'$ref'
      }.contains);
}

class _Output {
  _Output(this.allowEmpty);
  final Set<String> allowEmpty;

  final items = SplayTreeMap<int, _Json>();
  final _text = StringBuffer();
  String _id = '';

  ChatResult? add(_Json event) {
    final index = event['output_index'] as int? ?? 0;
    final response = event['response'] as _Json? ?? event;
    _id = response['id'] as String? ?? event['response_id'] as String? ?? _id;
    if (_contextError(response['error']) || _contextError(event)) {
      throw const _ResponsesError('context_length_exceeded');
    }
    if (response['error'] != null) {
      throw const _ResponsesError('Request failed');
    }
    switch (event['type']) {
      case 'response.output_text.delta':
      case 'response.refusal.delta':
        final delta = event['delta'] as String;
        _text.write(delta);
        return ChatResult(
          id: _id,
          output: AIChatMessage(content: delta),
          usage: const LanguageModelUsage(),
          metadata: const {},
          finishReason: FinishReason.unspecified,
          streaming: true,
        );
      case 'response.output_item.added':
      case 'response.output_item.done':
        items[index] = event['item'] as _Json;
      case 'response.function_call_arguments.delta':
      case 'response.function_call_arguments.done':
        final item = items[index]!;
        item['arguments'] =
            event['arguments'] ?? '${item['arguments'] ?? ''}${event['delta']}';
      case 'response.completed':
      case null:
        return _finish(response);
      case 'response.incomplete':
      case 'response.failed':
      case 'response.cancelled':
      case 'error':
        throw _ResponsesError(event['type'] as String);
    }
    return null;
  }

  ChatResult _finish(_Json response) {
    if (response['status'] != null && response['status'] != 'completed') {
      throw const _ResponsesError('Incomplete response');
    }
    final output = response['output'] as List?;
    if (output != null && output.isNotEmpty) {
      items
        ..clear()
        ..addAll(output.cast<_Json>().asMap());
    }
    final text = StringBuffer();
    final calls = <AIChatMessageToolCall>[];
    final callIds = <String>{};
    for (final item in items.values) {
      switch (item['type']) {
        case 'message':
          for (final part in item['content'] as List) {
            if (part['type'] == 'output_text') {
              text.write(part['text'] as String);
            }
            if (part['type'] == 'refusal') {
              text.write(part['refusal'] as String);
            }
          }
        case 'function_call':
          final id = item['call_id'] as String;
          final name = item['name'] as String;
          if (id.isEmpty || !callIds.add(id) || name.isEmpty) {
            throw const _ResponsesError('Invalid function call');
          }
          var raw = item['arguments'] as String;
          if (raw.trim().isEmpty && allowEmpty.contains(name)) {
            raw = '{}';
            item['arguments'] = raw;
          }
          calls.add(AIChatMessageToolCall(
            id: id,
            name: name,
            argumentsRaw: raw,
            arguments: jsonDecode(raw) as _Json,
          ));
      }
    }
    final fullText = text.isEmpty
        ? response['output_text'] as String? ?? ''
        : text.toString();
    if (fullText.isEmpty && _text.isEmpty && calls.isEmpty) {
      throw const _ResponsesError('Empty response');
    }
    final usage = response['usage'] as _Json?;
    return ChatResult(
      id: _id,
      output: AIChatMessage(
        content: fullText.startsWith(_text.toString())
            ? fullText.substring(_text.length)
            : '',
        toolCalls: calls,
      ),
      usage: LanguageModelUsage(
        promptTokens: usage?['input_tokens'] as int?,
        responseTokens: usage?['output_tokens'] as int?,
        totalTokens: usage?['total_tokens'] as int?,
      ),
      metadata: {
        if (usage?['input_tokens_details'] is Map &&
            (usage!['input_tokens_details'] as Map)['cached_tokens'] is int)
          'cacheReadTokens':
              (usage['input_tokens_details'] as Map)['cached_tokens'] as int,
      },
      finishReason: calls.isEmpty ? FinishReason.stop : FinishReason.toolCalls,
    );
  }
}

class _ResponsesError implements Exception {
  const _ResponsesError(this.reason);
  final String reason;

  @override
  String toString() => 'OpenAI Responses: $reason';
}
