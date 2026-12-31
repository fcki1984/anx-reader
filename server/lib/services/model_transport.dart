import 'dart:async';
import 'dart:convert';
import 'cloud_services_config.dart';
import 'tool_receipts.dart';
import 'package:anx_sync_core/chat_transcript.dart';
import 'package:anx_sync_core/model_generation.dart';
import 'package:http/http.dart' as http;

typedef Json = Map<String, dynamic>;

// Match the native chat runner. Utility calls keep their own time limits.
const chatIdleTimeout = Duration(minutes: 3);

/// Tools exist only for this turn. Never accept executable tool definitions
/// or a continuation URL from the browser or a model response.
class ReaderTool {
  const ReaderTool(this.description, this.field, this.run,
      {this.allowed, this.maxUses = 1})
      : _schema = null,
        _structured = null;
  const ReaderTool.structured(
      this.description, Json schema, Future<Json> Function(Json) handler,
      {this.maxUses = 1})
      : field = '',
        allowed = null,
        run = null,
        _schema = schema,
        _structured = handler;
  final String description, field;
  final int maxUses;
  final List<String>? allowed;
  final Json? _schema;
  final Future<Json> Function(Json)? _structured;
  final Future<Json> Function(String)? run;
  Json get schema =>
      _schema ??
      {
        'type': 'object',
        'properties': {
          field: {'type': 'string', if (allowed != null) 'enum': allowed}
        },
        'required': [field],
      };
  Future<Json> invoke(dynamic raw) async {
    final args = raw is String ? jsonDecode(raw) : raw;
    if (args is! Map) throw const FormatException('Expected an object');
    if (_structured case final handler?) return handler(Json.from(args));
    if (args.length != 1 || args[field] is! String)
      throw const FormatException('Invalid arguments');
    final value = args[field] as String;
    if (value.trim().isEmpty ||
        value.length > 512 ||
        (allowed != null && !allowed!.contains(value)))
      throw const FormatException('Unknown argument');
    return run!(value);
  }
}

class ModelInputTooLarge implements Exception {
  const ModelInputTooLarge();
}

/// Count the last usage snapshot once per upstream call. Never report a
/// cache percentage when a provider omits either counter on any round.
class ModelUsage {
  final _current = <String, int>{}, _total = <String, int>{};
  var _requests = 0;
  Map<String, int> _first = const {};
  Map<String, int> _last = const {};
  final _requestUsage = <Map<String, int>>[];
  void observe(Json obj) {
    final u = obj['usage'] ??
        (obj['response'] is Map ? obj['response']['usage'] : null) ??
        (obj['message'] is Map ? obj['message']['usage'] : null) ??
        obj['usageMetadata'];
    if (u is! Map) return;
    void read(String name, dynamic v) {
      if (v is int && v >= 0) _current[name] = v;
    }

    final cached = u['cache_read_input_tokens'] ??
        u['cachedContentTokenCount'] ??
        u['prompt_tokens_details']?['cached_tokens'] ??
        u['input_tokens_details']?['cached_tokens'] ??
        u['prompt_cache_hit_tokens'];
    read('cacheReadTokens', cached);
    final input =
        u['input_tokens'] ?? u['prompt_tokens'] ?? u['promptTokenCount'];
    if (input is int)
      read(
          'inputTokens',
          input +
              (u['cache_creation_input_tokens'] ?? 0) +
              (u['cache_read_input_tokens'] ?? 0));
    read(
        'outputTokens',
        u['output_tokens'] ??
            u['completion_tokens'] ??
            u['candidatesTokenCount']);
  }

  void finish() {
    final snapshot = Map<String, int>.of(_current);
    final request = ++_requests;
    if (request == 1) _first = snapshot;
    _last = snapshot;
    _requestUsage.add({'request': request, ...snapshot});
    if (request == 1) {
      _total.addAll(snapshot);
    } else {
      _total.removeWhere((k, v) => !snapshot.containsKey(k));
      _total.updateAll((k, v) => v + snapshot[k]!);
    }
    _current.clear();
  }

  Map<String, dynamic> get totals => {
        ..._total,
        'requestCount': _requests,
        if (_first['inputTokens'] != null)
          'firstInputTokens': _first['inputTokens'],
        if (_first['cacheReadTokens'] != null)
          'firstCacheReadTokens': _first['cacheReadTokens'],
        if (_last['inputTokens'] != null)
          'lastInputTokens': _last['inputTokens'],
        if (_last['outputTokens'] != null)
          'lastOutputTokens': _last['outputTokens'],
        'requests': [
          for (final item in _requestUsage) Map<String, int>.of(item)
        ],
      };
}

/// The destination and all credential headers come from the server. An SDK
/// request may only name one of the configured models, never a URL.
http.AbortableRequest modelRequest(Json provider, String key, bool live,
    {Future<void>? abort}) {
  final protocol = provider['protocol'];
  final base =
      (provider['baseUrl'] as String).trim().replaceFirst(RegExp(r'/+$'), '');
  final path = switch (protocol) {
    'responses' => '/responses',
    'anthropic' => '/messages',
    _ => '/chat/completions',
  };
  var url = base.endsWith(path) ? base : '$base$path';
  if (protocol == 'gemini') {
    final model = provider['model'] as String;
    final suffix = RegExp(r':(?:streamG|g)enerateContent$');
    final prefix = base.contains(suffix)
        ? base.replaceFirst(suffix, '')
        : '$base/models/${Uri.encodeComponent(model)}';
    url = live
        ? '$prefix:streamGenerateContent?alt=sse'
        : '$prefix:generateContent';
  }
  final uri = Uri.parse(url);
  if (!['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      Uri.parse(base).hasQuery) {
    throw const FormatException('Invalid provider URL');
  }
  final request = http.AbortableRequest('POST', uri, abortTrigger: abort)
    ..followRedirects = false;
  request.headers['content-type'] = 'application/json';
  if (protocol == 'anthropic')
    request.headers['anthropic-version'] = '2023-06-01';
  if (key.isNotEmpty) {
    if (protocol == 'anthropic') {
      request.headers['x-api-key'] = key;
    } else if (protocol == 'gemini') {
      request.headers['x-goog-api-key'] = key;
    } else {
      request.headers['authorization'] = 'Bearer $key';
    }
  }
  return request;
}

String _outputKey(String protocol, String model, bool reasoning) =>
    switch (protocol) {
      'gemini' => 'maxOutputTokens',
      'responses' => 'max_output_tokens',
      'openai' when usesCompletionTokens(model, reasoning) =>
        'max_completion_tokens',
      _ => 'max_tokens',
    };

bool _explicitPromptCacheKeyRejection(String responseBody) {
  final body = responseBody.toLowerCase();
  if (!body.contains('prompt_cache_key') && !body.contains('prompt cache key'))
    return false;
  return RegExp(
    r'(unknown|unsupported|unrecognized|unexpected|invalid|not allowed|not permitted|forbidden|extra|additional|not support).{0,80}(prompt[_ ]cache[_ ]key)|(prompt[_ ]cache[_ ]key).{0,80}(unknown|unsupported|unrecognized|unexpected|invalid|not allowed|not permitted|forbidden|extra|additional|not support)',
    caseSensitive: false,
  ).hasMatch(body);
}

/// Keep the SDK's conversation, tools and image payloads intact. Only the
/// confirmed provider's generation settings and task-specific budget differ.
void nativeGeneration(Json body, Json provider, String? mode) {
  if (mode != null && !{'provider', 'task'}.contains(mode)) {
    throw const FormatException('Unknown output mode');
  }
  final protocol = provider['protocol'] as String;
  final model = provider['model'] as String;
  final gemini = protocol == 'gemini';
  if (gemini &&
      body['generationConfig'] != null &&
      body['generationConfig'] is! Json) {
    throw const FormatException('Invalid generation config');
  }
  final options = gemini
      ? (body['generationConfig'] ??= <String, dynamic>{}) as Json
      : body;
  final canReason = supportsModelEffort(protocol, model);
  if (!canReason && protocol == 'openai') body.remove('reasoning_effort');
  if (!canReason && protocol == 'responses') body.remove('reasoning');
  final reasoning = canReason &&
      (body['reasoning_effort'] != null || body['reasoning'] is Map);
  final outputKey = _outputKey(protocol, model, reasoning);
  final budgets = [
    for (final name in [
      'max_tokens',
      'max_completion_tokens',
      'max_output_tokens',
      'maxOutputTokens'
    ])
      if (options[name] != null) options.remove(name)
  ];
  if (budgets.length > 1 ||
      budgets.any((v) => v is! int || v <= 0) ||
      mode == 'task' && budgets.isEmpty) {
    throw const FormatException('Invalid output budget');
  }
  final requested = budgets.firstOrNull as int?;
  final configured = provider['maxTokens'] as int?;
  // An older device cannot distinguish a task from its default. Respect an
  // explicit SDK budget in that case, even if it is larger than a chat's.
  final selected =
      mode == 'provider' ? configured ?? requested : requested ?? configured;
  options[outputKey] = modelReplyTokens(
      provider['contextLimit'] as int? ?? 256000, selected,
      automatic: 8192);
  options.remove('temperature');
  final temperature = modelTemperature(
      protocol, model, provider['temperature'] ?? 0.4,
      reasoning: reasoning);
  if (temperature != null) options['temperature'] = temperature;
}

/// One protocol implementation for reading chats, isolated utility prompts
/// and translation. Only public answer text can reach the UI or cache.
Future<void> streamModel(
  http.Client client, {
  required Json provider,
  CloudServicesConfigStore? access,
  String? affinity,
  required String systemPrompt,
  required List<Map<String, String>> messages,
  String? promptCacheKey,
  required void Function(String) onDelta,
  bool stream = true,
  List<({String mime, String data})> images = const [],
  Duration timeout = const Duration(seconds: 60),
  ModelUsage? usage,
  void Function(int)? onTrim,
  void Function(List<Json>)? onToolSteps,
  Map<String, int> pinnedReferences = const {},
  Future<void>? abort,
  bool Function()? allowed,
  Map<String, ReaderTool> tools = const {},
}) async {
  final protocol = provider['protocol'] ?? 'openai';
  final responses = protocol == 'responses',
      gemini = protocol == 'gemini',
      claude = protocol == 'anthropic';
  final model = provider['model'] as String;
  final effort = provider['effort'];
  final useEffort = supportsModelEffort(protocol, model) &&
      const ['low', 'medium', 'high'].contains(effort);
  String? key;
  final limit = provider['contextLimit'] as int? ?? 256000;
  final max =
      modelReplyTokens(limit, provider['maxTokens'] as int?, automatic: 2048);
  final temperature = modelTemperature(
      protocol, model, provider['temperature'] ?? 0.4,
      reasoning: useEffort);

  final history = <dynamic>[
    if (!responses && !gemini && !claude && systemPrompt.isNotEmpty)
      {'role': 'system', 'content': systemPrompt},
    for (final m in messages)
      if (gemini)
        {
          'role': m['role'] == 'assistant' ? 'model' : 'user',
          'parts': [
            {'text': m['content']}
          ]
        }
      else
        m,
  ];
  if (images.isNotEmpty) {
    if (messages.isEmpty || messages.last['role'] != 'user') {
      throw const FormatException('Images must belong to the current question');
    }
    final content = [
      if (gemini)
        {'text': messages.last['content']}
      else
        {
          'type': responses ? 'input_text' : 'text',
          'text': messages.last['content']
        },
      for (final image in images)
        if (gemini)
          {
            'inlineData': {'mimeType': image.mime, 'data': image.data}
          }
        else if (claude)
          {
            'type': 'image',
            'source': {
              'type': 'base64',
              'media_type': image.mime,
              'data': image.data
            }
          }
        else if (responses)
          {
            'type': 'input_image',
            'image_url': 'data:${image.mime};base64,${image.data}'
          }
        else
          {
            'type': 'image_url',
            'image_url': {'url': 'data:${image.mime};base64,${image.data}'}
          },
    ];
    history.last = {'role': 'user', (gemini ? 'parts' : 'content'): content};
  }
  final imageTurn = images.isEmpty ? null : history.last;
  // Protect pinned quotes even if the hard window later evicts another turn.
  // Never modify stored messages, the original question or attachment parts.
  final original = messages.isEmpty ? '' : messages.last['content']!;
  var question = original;
  if (pinnedReferences.isNotEmpty && !gemini && images.isEmpty) {
    history.last = Map<String, String>.of(messages.last);
  }
  final currentTurn = history.lastOrNull;
  var removed = 0;
  var restored = 0;
  bool restorePins(int before) {
    if (pinnedReferences.isEmpty) return false;
    final missing = [
      for (final pin in pinnedReferences.entries)
        if (pin.value < before) pin.key,
    ];
    if (missing.length == restored) return false;
    restored = missing.length;
    question = [...missing, original].join('\n\n');
    if (gemini || images.isNotEmpty) {
      currentTurn[gemini ? 'parts' : 'content'].first['text'] = question;
    } else {
      currentTurn['content'] = question;
    }
    return true;
  }

  restorePins(0);
  final visited = <String, int>{};
  final receipts = <Json>[];
  var wrote = false;
  void emit(dynamic value) {
    if (value is String && value.isNotEmpty) {
      if (value.trim().isNotEmpty) wrote = true;
      onDelta(value);
    }
  }

  void answer(Json obj, {required bool delta}) {
    if (obj['error'] != null ||
        ['error', 'response.failed', 'response.incomplete']
            .contains(obj['type']) ||
        ['failed', 'incomplete', 'cancelled'].contains(obj['status']))
      throw const FormatException('Incomplete model reply');
    if (responses) {
      if (delta) {
        if (obj['type'] == 'response.output_text.delta') emit(obj['delta']);
      } else {
        for (final out in obj['output'] ?? []) {
          if (out['type'] == 'message')
            for (final p in out['content'] ?? [])
              if (p['type'] == 'output_text') emit(p['text']);
        }
      }
    } else if (gemini) {
      final candidate = (obj['candidates'] as List?)?.firstOrNull;
      if (candidate?['finishReason'] != null &&
          candidate['finishReason'] != 'STOP')
        throw const FormatException('Generation stopped');
      for (final p in candidate?['content']?['parts'] ?? [])
        if (p['thought'] != true) emit(p['text']);
    } else if (claude) {
      if (obj['stop_reason'] == 'max_tokens' ||
          obj['delta']?['stop_reason'] == 'max_tokens')
        throw const FormatException('Generation stopped');
      if (delta) {
        if (obj['type'] == 'content_block_delta') emit(obj['delta']?['text']);
      } else {
        for (final p in obj['content'] ?? [])
          if (p['type'] == 'text') emit(p['text']);
      }
    } else {
      final choice = (obj['choices'] as List?)?.firstOrNull;
      if (['length', 'content_filter'].contains(choice?['finish_reason']))
        throw const FormatException('Generation stopped');
      emit(choice?[delta ? 'delta' : 'message']?['content']);
    }
  }

  // With tools enabled, parse the complete provider envelope before acting.
  // Never run an unadvertised tool, including one discovered in the very
  // same upstream response. Restrict retries to tools that allow pagination.
  int steps = 0;
  var promptCacheKeyRejected = false;
  while (true) {
    final available = tools.entries
        .where((t) => steps < 12 && (visited[t.key] ?? 0) < t.value.maxUses)
        .toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final live = stream && available.isEmpty;
    final declarations = [
      for (final t in available)
        {
          'name': t.key,
          'description': t.value.description,
          (claude ? 'input_schema' : 'parameters'): t.value.schema,
        }
    ];
    var sendPromptCacheKey = responses &&
        !promptCacheKeyRejected &&
        promptCacheKey?.isNotEmpty == true;
    Map<String, dynamic> envelope() => {
          if (gemini) ...{
            'systemInstruction': {
              'parts': [
                {'text': systemPrompt}
              ]
            },
            'contents': history,
            'generationConfig': {
              if (temperature != null) 'temperature': temperature,
              'maxOutputTokens': max
            },
          } else ...{
            'model': model,
            'stream': live,
            if (live && !responses && !claude && usage != null)
              'stream_options': {'include_usage': true},
            if (useEffort && responses) 'reasoning': {'effort': effort},
            if (useEffort && !responses) 'reasoning_effort': effort,
            if (temperature != null) 'temperature': temperature,
            _outputKey(protocol, model, useEffort): max,
            if (responses) 'instructions': systemPrompt,
            if (sendPromptCacheKey) 'prompt_cache_key': promptCacheKey,
            if (responses) 'store': false,
            if (claude) 'system': systemPrompt,
            (responses ? 'input' : 'messages'): history,
          },
          if (declarations.isNotEmpty)
            'tools': [
              if (gemini)
                {'functionDeclarations': declarations}
              else
                for (final d in declarations)
                  if (claude)
                    d
                  else if (responses)
                    {'type': 'function', ...d, 'strict': false}
                  else
                    {'type': 'function', 'function': d},
            ]
        };
    // The provider tokenizes the pixels, not the base64 transport. Reserve
    // room per image without repeatedly serializing their bytes for estimates.
    final budget = limit - max - 1536 * images.length;
    int estimate() {
      if (images.isEmpty) return estimateChatTokens(jsonEncode(envelope()));
      // The image-bearing turn stays in the history while tools append results
      // or older pairs are trimmed. Use the actual object, not the old index.
      final view = envelope();
      final field = gemini
          ? 'contents'
          : responses
              ? 'input'
              : 'messages';
      view[field] = [
        for (final item in history)
          if (identical(item, imageTurn))
            {'role': 'user', 'content': question}
          else
            item
      ];
      return estimateChatTokens(jsonEncode(view));
    }

    var excess = estimate() - budget;
    if (excess > 0) {
      int skipped = 0;
      final offset =
          !responses && !gemini && !claude && systemPrompt.isNotEmpty ? 1 : 0;
      // Drop only whole old turns. Protect the current question plus any
      // tools and their paired results already generated for this request.
      final current = messages.lastIndexWhere((m) => m['role'] == 'user');
      while (excess > 0 && skipped < current) {
        do {
          final item = history.removeAt(offset);
          excess -= estimateChatTokens(jsonEncode(item));
          skipped++;
        } while (skipped < current && messages[skipped]['role'] != 'user');
        // Per-item rounding is approximate. Recheck the whole request
        // before concluding there is no more room to reclaim.
        if (restorePins(removed + skipped) || excess <= 0) {
          excess = estimate() - budget;
        }
      }
      if (excess > 0 && estimate() > budget) {
        throw const ModelInputTooLarge();
      }
      if (skipped > 0) {
        removed += skipped;
        messages = messages.skip(skipped).toList();
        onTrim?.call(skipped);
      }
    }
    key ??= access != null
        ? await access.acquire(provider,
            affinity: affinity, abort: abort, allowed: allowed)
        : provider['apiKey']?.toString().trim() ?? '';
    // Future.timeout alone only stops the caller waiting. Abort the socket
    // too, without closing the shared client used by other conversations.
    final expired = Completer<void>();
    final cancel = abort == null
        ? expired.future
        : Future.any<void>([abort, expired.future]);
    Future<http.StreamedResponse> send() async {
      // The edition or destination can change while the provider rejects
      // a cache key. Recheck even for the one compatibility retry.
      if (allowed != null && !allowed()) throw const ServicesChanged();
      access?.checkProvider(provider);
      final req = modelRequest(provider, key!, live, abort: cancel)
        ..body = jsonEncode(envelope());
      return client.send(req).timeout(timeout, onTimeout: () {
        expired.complete();
        throw TimeoutException('No response headers', timeout);
      });
    }

    var resp = await send();
    if (sendPromptCacheKey && const [400, 422].contains(resp.statusCode)) {
      final body = await resp.stream.bytesToString();
      if (_explicitPromptCacheKeyRejection(body)) {
        sendPromptCacheKey = false;
        promptCacheKeyRejected = true;
        resp = await send();
      } else {
        throw const FormatException('Service request failed');
      }
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      await resp.stream.timeout(timeout).drain<void>();
      throw const FormatException('Service request failed');
    }
    final chunks = resp.stream.timeout(timeout).transform(utf8.decoder);
    if ((resp.headers['content-type'] ?? '').contains('event-stream')) {
      var complete = false;
      await for (final line in chunks.transform(const LineSplitter())) {
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data == '[DONE]') {
          if (!responses && !claude && !gemini) complete = true;
          break;
        }
        if (data.isEmpty) continue;
        final obj = jsonDecode(data) as Json;
        usage?.observe(obj);
        answer(obj, delta: true);
        if (obj['type'] == 'response.completed' ||
            obj['type'] == 'message_stop' ||
            (obj['candidates'] as List?)?.firstOrNull?['finishReason'] ==
                'STOP' ||
            (obj['choices'] as List?)?.firstOrNull?['finish_reason'] == 'stop')
          complete = true;
      }
      usage?.finish();
      if (!complete) throw const FormatException('Incomplete stream');
      break;
    }
    final obj = jsonDecode(await chunks.join()) as Json;
    usage?.observe(obj);
    usage?.finish();
    final msg = gemini
        ? ((obj['candidates'] as List?)?.firstOrNull?['content'])
        : (obj['choices'] as List?)?.firstOrNull?['message'];
    final List calls = responses
        ? [
            for (final p in obj['output'] ?? [])
              if (p['type'] == 'function_call') p
          ]
        : gemini
            ? [
                for (final p in msg?['parts'] ?? [])
                  if (p['functionCall'] != null) p['functionCall']
              ]
            : claude
                ? [
                    for (final p in obj['content'] ?? [])
                      if (p['type'] == 'tool_use') p
                  ]
                : msg?['tool_calls'] ?? [];
    if (calls.isEmpty) {
      answer(obj, delta: false);
      break;
    }
    if (calls.length > 12 - steps ||
        calls.length >
            available.fold<int>(
                0, (n, t) => n + t.value.maxUses - (visited[t.key] ?? 0))) {
      throw const FormatException('Unexpected tool calls');
    }
    final advertised = Map.fromEntries(available);
    steps += calls.length;
    if (responses) {
      history.addAll(obj['output']);
    } else if (claude) {
      history.add({'role': 'assistant', 'content': obj['content']});
    } else {
      history.add(msg);
    }
    final results = <Json>[];
    for (final call in calls) {
      if (allowed != null && !allowed()) throw const ServicesChanged();
      final fn = call['function'] ?? call;
      final name = fn['name'];
      final handler = advertised[name];
      if (handler == null || (visited[name] ?? 0) >= handler.maxUses) {
        throw const FormatException('Unknown tool');
      }
      visited[name as String] = (visited[name] ?? 0) + 1;
      // A receipt starts only when we dispatch an advertised tool. The
      // provider's call ID, arguments, result and errors stay in this turn.
      receipts.add(toolReceipt(name, 'pending'));
      onToolSteps?.call(List.unmodifiable(receipts));
      final Json result;
      try {
        result =
            await handler.invoke(fn['arguments'] ?? fn['args'] ?? fn['input']);
      } catch (_) {
        receipts.last = toolReceipt(name, 'failed');
        onToolSteps?.call(List.unmodifiable(receipts));
        rethrow;
      }
      // Rejected markup still yields a useful text answer. Do not mark the
      // view as created or expose the rejected document in the receipt.
      final rejected =
          name == 'render_visualization' && result['accepted'] == false;
      receipts.last =
          toolReceipt(name, rejected ? 'failed' : 'success', result);
      onToolSteps?.call(List.unmodifiable(receipts));
      final output = jsonEncode(result);
      if (claude) {
        results.add({
          'type': 'tool_result',
          'tool_use_id': call['id'],
          'content': output
        });
      } else if (gemini) {
        results.add({
          'functionResponse': {
            'name': name,
            'response': result,
            if (call['id'] != null) 'id': call['id']
          }
        });
      } else if (responses) {
        history.add({
          'type': 'function_call_output',
          'call_id': call['call_id'],
          'output': output
        });
      } else {
        history.add(
            {'role': 'tool', 'tool_call_id': call['id'], 'content': output});
      }
    }
    if (claude) history.add({'role': 'user', 'content': results});
    if (gemini) history.add({'role': 'user', 'parts': results});
  }
  if (!wrote) throw const FormatException('Empty answer');
}
