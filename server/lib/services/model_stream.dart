part of 'model_transport.dart';

const _incomplete = FormatException('Incomplete model reply');

void _checkContextLimit(Object? value) {
  if (value is! Map) return;
  final response = value['response'];
  final error = value['error'] ??
      (response is Map ? response['error'] : null) ??
      (value['type'] == 'error' ? value : null);
  if (error is Map && error['code'] == 'context_length_exceeded') {
    throw const ModelInputTooLarge();
  }
}

/// An error can be sent in a successful HTTP response, including after a
/// syntactically complete function call. Never dispatch that call.
void _checkModelReply(Json obj) {
  _checkContextLimit(obj);
  final response = obj['response'];
  final delta = obj['delta'];
  final reason =
      obj['stop_reason'] ?? (delta is Map ? delta['stop_reason'] : null);
  if (reason == 'model_context_window_exceeded') {
    throw const ModelInputTooLarge();
  }
  final finish = (obj['choices'] as List?)?.firstOrNull?['finish_reason'];
  final gemini = (obj['candidates'] as List?)?.firstOrNull?['finishReason'];
  if (obj['error'] != null ||
      const [
        'error',
        'response.failed',
        'response.incomplete',
        'response.cancelled'
      ].contains(obj['type']) ||
      const ['failed', 'incomplete', 'cancelled'].contains(obj['status']) ||
      response is Map &&
          (response['error'] != null ||
              obj['type'] == 'response.completed' &&
                  response['status'] != null &&
                  response['status'] != 'completed') ||
      reason == 'max_tokens' ||
      const ['length', 'content_filter'].contains(finish) ||
      gemini != null && gemini != 'STOP') {
    throw _incomplete;
  }
}

/// Parse the provider's SSE first. In particular, HTTP/UTF-8 packet boundaries
/// need not match field lines, events, or individual tool arguments.
Stream<Json> _modelEvents(Stream<String> chunks, ModelUsage? usage) async* {
  final data = StringBuffer();
  var event = '';
  Json decode() {
    final raw = data.toString();
    data.clear();
    if (raw == '[DONE]') return const {'type': '[DONE]'};
    final obj = jsonDecode(raw) as Json;
    if (event.isNotEmpty && event != 'message') obj['type'] ??= event;
    usage?.observe(obj);
    _checkModelReply(obj);
    return obj;
  }

  await for (final line in chunks.transform(const LineSplitter())) {
    if (line.startsWith('event:')) {
      event = line.substring(6).trim();
    } else if (line.startsWith('data:')) {
      if (data.isNotEmpty) data.writeln();
      data.write(line.substring(5).trim());
    } else if (line.isEmpty) {
      if (data.isNotEmpty) yield decode();
      event = '';
    }
  }
  if (data.isNotEmpty) yield decode();
}

/// Forward public answer text while it arrives. Only a completed tool turn
/// returns a provider envelope for the normal, shared dispatch path. A null
/// result means all answer text has already been delivered.
Future<Json?> _readModelStream(
    Stream<String> chunks,
    String protocol,
    ModelUsage? usage,
    void Function(dynamic) emit,
    void Function(List<String>)? preview) {
  final events = _modelEvents(chunks, usage);
  return switch (protocol) {
    'responses' => _responsesStream(events, emit, preview),
    'anthropic' => _anthropicStream(events, emit),
    'gemini' => _geminiStream(events, emit),
    _ => _chatStream(events, emit),
  };
}

/// Provider-visible prose is separate from internal reasoning, signatures,
/// and tool arguments. A single response can contain multiple messages.
({Map<int, List<String>> progress, String answer}) _publicOutput(
    Json obj, String protocol, bool hasCalls) {
  final progress = <int, List<String>>{};
  final visible = PublicChatDeltas();
  final answer = StringBuffer();
  var after = 0;
  void record(Object? text, {bool commentary = false}) {
    if (text is! String || text.isEmpty) return;
    if (commentary || hasCalls) {
      final clean = visible.add(text);
      if (clean.trim().isNotEmpty) (progress[after] ??= []).add(clean);
    } else {
      answer.write(text);
    }
  }

  if (protocol == 'responses') {
    for (final item in obj['output'] ?? []) {
      if (item['type'] == 'function_call') after++;
      if (item['type'] != 'message' ||
          item['role'] != null && item['role'] != 'assistant') continue;
      record(_messageText(item), commentary: item['phase'] == 'commentary');
    }
  } else if (protocol == 'anthropic') {
    for (final block in obj['content'] ?? []) {
      if (block['type'] == 'tool_use') after++;
      if (block['type'] == 'text') record(block['text']);
    }
  } else if (protocol == 'gemini') {
    final candidate = (obj['candidates'] as List?)?.firstOrNull;
    final text = StringBuffer();
    for (final part in candidate?['content']?['parts'] ?? []) {
      if (part['functionCall'] != null) {
        record(text.toString());
        text.clear();
        after++;
      }
      if (part['thought'] != true && part['text'] is String)
        text.write(part['text']);
    }
    record(text.toString());
  } else {
    final choice = (obj['choices'] as List?)?.firstOrNull;
    record(choice?['message']?['content']);
  }
  return (progress: progress, answer: answer.toString());
}

String _messageText(Map item) => [
      for (final part in item['content'] ?? [])
        if (part['type'] == 'output_text' && part['text'] is String)
          part['text'] as String,
    ].join();

Future<Json?> _responsesStream(Stream<Json> events, void Function(dynamic) emit,
    void Function(List<String>)? preview) async {
  final items = SplayTreeMap<int, Json>();
  final args = <int, StringBuffer>{};
  final indices = <String, int>{};
  final fragments = <int, StringBuffer>{};
  final phases = <int, String>{};
  var hasCall = false;
  await for (final event in events) {
    final id = event['item_id'] ?? event['item']?['id'];
    final index = event['output_index'] as int? ?? indices[id] ?? 0;
    final item = items[index];
    if (id is String && (indices[id] ??= index) != index) throw _incomplete;
    if (id != null && item?['id'] != null && item?['id'] != id) {
      throw _incomplete;
    }
    switch (event['type']) {
      case 'response.output_item.added':
      case 'response.output_item.done':
        final next = event['item'] as Json;
        if (item != null && item['type'] != next['type']) throw _incomplete;
        if (next['type'] == 'function_call') {
          hasCall = true;
          if (item != null && !_sameCall(item, next)) throw _incomplete;
          if (next['arguments'] is String && next['arguments'].isNotEmpty) {
            args.remove(index);
          }
        }
        final phase = next['phase'] ?? item?['phase'] ?? phases[index];
        if (phase is String) phases[index] = phase;
        if (next['type'] == 'message' && phase != null) next['phase'] ??= phase;
        items[index] = next;
        if (!hasCall &&
            preview != null &&
            event['type'] == 'response.output_item.done' &&
            next['type'] == 'message' &&
            phase == 'commentary') {
          final current = _publicOutput({
            'output': [
              for (final e in items.entries)
                if (e.value['type'] == 'message')
                  {
                    ...e.value,
                    if (_messageText(e.value).isEmpty &&
                        fragments[e.key] != null)
                      'content': [
                        {
                          'type': 'output_text',
                          'text': fragments[e.key].toString()
                        }
                      ],
                  },
            ],
          }, 'responses', false);
          preview(current.progress[0] ?? const []);
        }
      case 'response.function_call_arguments.delta':
      case 'response.function_call_arguments.done':
        if (item?['type'] != 'function_call') throw _incomplete;
        if (event['arguments'] != null) {
          item!['arguments'] = event['arguments'];
          args.remove(index);
        } else if (event['delta'] case String fragment) {
          (args[index] ??= StringBuffer(item!['arguments'] ?? ''))
              .write(fragment);
        } else {
          throw _incomplete;
        }
      case 'response.output_text.delta':
      case 'response.output_text.done':
        if (item == null || item['type'] == 'message') {
          final phase = event['phase'] ?? item?['phase'];
          if (phase is String) phases[index] = phase;
          if (event['delta'] case String text) {
            (fragments[index] ??= StringBuffer()).write(text);
            if (!hasCall && phases[index] != 'commentary') emit(text);
          } else if (event['text'] case String text) {
            final chunks = fragments[index] ??= StringBuffer();
            if (text.startsWith(chunks.toString()))
              chunks.write(text.substring(chunks.length));
          }
        }
      case 'response.completed':
        // The final snapshot repeats output_item.done and argument deltas.
        // Use it once, retaining reasoning items/IDs for the next turn.
        final full = event['response']?['output'] as List?;
        if (full != null && full.isNotEmpty) {
          for (final draft
              in items.values.where((v) => v['type'] == 'function_call')) {
            if (!full.any((item) => _sameCall(draft, item))) throw _incomplete;
          }
        } else {
          for (final entry in args.entries) {
            items[entry.key]!['arguments'] = entry.value.toString();
          }
        }
        final output = full != null && full.isNotEmpty
            ? List<Json>.from(full)
            : items.values.toList();
        if (hasCall && !output.any((item) => item['type'] == 'function_call')) {
          throw _incomplete;
        }
        // Some compatible gateways omit the text, phase or entire item from
        // their final snapshot. Preserve the message at its original index.
        final messages = SplayTreeSet<int>.from(fragments.keys)
          ..addAll(items.keys.where((i) => items[i]?['type'] == 'message'));
        final originalPositions = items.keys.toList();
        for (final index in messages) {
          final prior = items[index];
          final position = prior?['id'] == null
              ? (full != null && full.isNotEmpty
                  ? index
                  : originalPositions.indexOf(index))
              : output.indexWhere((item) => item['id'] == prior?['id']);
          final current = position >= 0 && position < output.length
              ? output[position]
              : null;
          final found = current?['type'] == 'message' ? current : null;
          final message = <String, dynamic>{
            'type': 'message',
            'role': 'assistant',
            ...?prior,
            ...?found,
          };
          if (phases[index] != null) message['phase'] ??= phases[index];
          if (_messageText(message).isEmpty) {
            final previous = prior == null ? '' : _messageText(prior);
            final recovered = previous.isNotEmpty
                ? previous
                : fragments[index]?.toString() ?? '';
            if (recovered.isNotEmpty) {
              message['content'] = [
                {'type': 'output_text', 'text': recovered}
              ];
            }
          }
          if (found != null) {
            output[position] = message;
          } else {
            final position = index.clamp(0, output.length);
            output.insert(position, message);
            originalPositions.insert(
                position.clamp(0, originalPositions.length), index);
          }
        }
        return {'output': output};
      case '[DONE]':
        throw _incomplete;
    }
  }
  throw _incomplete;
}

bool _sameCall(Json a, Json b) =>
    b['type'] == 'function_call' &&
    a['call_id'] == b['call_id'] &&
    a['name'] == b['name'] &&
    (a['id'] == null || b['id'] == null || a['id'] == b['id']);

Future<Json?> _chatStream(
    Stream<Json> events, void Function(dynamic) emit) async {
  final calls = SplayTreeMap<int, Json>();
  final args = <int, StringBuffer>{};
  final reasoning = StringBuffer(), public = StringBuffer();
  var done = false;
  String? finish;
  await for (final event in events) {
    if (event['type'] == '[DONE]') {
      done = true;
      break;
    }
    final choice = (event['choices'] as List?)?.firstOrNull;
    if (choice == null) continue; // Usage-only chunk after finish_reason.
    if (finish != null) throw _incomplete;
    final delta = choice['delta'];
    for (final fragment in delta?['tool_calls'] ?? []) {
      final index = fragment['index'] as int? ?? 0;
      if (fragment['type'] != null && fragment['type'] != 'function') {
        throw _incomplete;
      }
      final call = calls[index] ??= <String, dynamic>{};
      final id = fragment['id'];
      if (id != null && id != '') {
        if (call['id'] != null && id != call['id']) throw _incomplete;
        call['id'] = id;
      }
      final fn = fragment['function'];
      if (fn?['name'] != null && fn['name'] != call['name']) {
        call['name'] = '${call['name'] ?? ''}${fn['name']}';
      }
      if (fn?['arguments'] != null) {
        (args[index] ??= StringBuffer()).write(fn['arguments'] as String);
      }
    }
    if (delta?['reasoning_content'] is String) {
      reasoning.write(delta['reasoning_content']);
    }
    if (delta?['content'] case String text) {
      public.write(text);
      if (calls.isEmpty) emit(text);
    }
    finish = choice['finish_reason'] as String?;
  }
  if (calls.isEmpty) {
    if (finish != 'stop' && !(done && finish == null)) throw _incomplete;
    return null;
  }
  if (finish != 'tool_calls') throw _incomplete;
  return {
    'choices': [
      {
        'message': {
          'role': 'assistant',
          if (reasoning.isNotEmpty) 'reasoning_content': reasoning.toString(),
          if (public.isNotEmpty) 'content': public.toString(),
          'tool_calls': [
            for (final entry in calls.entries)
              {
                'id': entry.value['id'],
                'type': 'function',
                'function': {
                  'name': entry.value['name'],
                  'arguments': args[entry.key]?.toString(),
                },
              }
          ],
        }
      }
    ]
  };
}

Future<Json?> _anthropicStream(
    Stream<Json> events, void Function(dynamic) emit) async {
  final blocks = SplayTreeMap<int, Json>();
  final pending = <int, StringBuffer>{};
  final content = <(int, String), StringBuffer>{};
  var hasCall = false;
  String? stop;
  await for (final event in events) {
    final index = event['index'] as int? ?? 0;
    final block = blocks[index];
    switch (event['type']) {
      case 'content_block_start':
        if (block != null) throw _incomplete;
        final next = blocks[index] = event['content_block'] as Json;
        if (next['type'] == 'tool_use') {
          hasCall = true;
          pending[index] = StringBuffer();
        } else if (next['type'] == 'text' && !hasCall) {
          emit(next['text']);
        }
      case 'content_block_delta':
        final delta = event['delta'] as Json;
        switch (delta['type']) {
          case 'input_json_delta':
            if (!pending.containsKey(index)) throw _incomplete;
            pending[index]!.write(delta['partial_json'] as String);
          case 'text_delta':
          case null:
            if (block == null || block['type'] == 'text') {
              if (!hasCall) emit(delta['text']);
              if (block != null) {
                (content[(index, 'text')] ??= StringBuffer(block['text'] ?? ''))
                    .write(delta['text'] ?? '');
              }
            }
          case 'thinking_delta':
          case 'signature_delta':
            if (block?['type'] == 'thinking') {
              final field =
                  delta['type'] == 'thinking_delta' ? 'thinking' : 'signature';
              (content[(index, field)] ??= StringBuffer(block![field] ?? ''))
                  .write(delta[field]);
            }
        }
      case 'content_block_stop':
        final raw = pending.remove(index);
        if (raw != null && raw.isNotEmpty) {
          try {
            block!['input'] = jsonDecode(raw.toString());
          } on FormatException {
            // Complete malformed block, still identified by tool_use.id.
            block!['input'] = null;
          }
        }
      case 'message_delta':
        stop = event['delta']?['stop_reason'] as String?;
      case 'message_stop':
        if (pending.isNotEmpty ||
            (stop != null && (stop == 'tool_use') != hasCall)) {
          throw _incomplete;
        }
        if (!hasCall) return null;
        for (final entry in content.entries) {
          final (index, field) = entry.key;
          blocks[index]![field] = entry.value.toString();
        }
        return {'content': blocks.values.toList()};
      case '[DONE]':
        throw _incomplete;
    }
  }
  throw _incomplete;
}

Future<Json?> _geminiStream(
    Stream<Json> events, void Function(dynamic) emit) async {
  final parts = <Json>[];
  var hasCall = false, complete = false;
  await for (final event in events) {
    if (event['type'] == '[DONE]') break;
    final candidate = (event['candidates'] as List?)?.firstOrNull;
    if (candidate == null) continue;
    if (complete) throw _incomplete;
    final batch = (candidate['content']?['parts'] as List?)?.cast<Json>() ??
        const <Json>[];
    // GenerateContent sends function calls as structured parts. A signature
    // belongs to its original part and must travel back in the same order.
    parts.addAll(batch);
    for (final part in batch) {
      final call = part['functionCall'];
      if (call == null) continue;
      // The generateContent endpoint is not opted into partialArgs. Never
      // invoke a prefix as a complete call if a gateway sends one anyway.
      if (call['willContinue'] == true || call['partialArgs'] != null) {
        throw _incomplete;
      }
      hasCall = true;
    }
    if (!hasCall) {
      for (final part in batch) {
        if (part['thought'] != true) emit(part['text']);
      }
    }
    complete = candidate['finishReason'] == 'STOP';
  }
  if (!complete) throw _incomplete;
  if (!hasCall) return null;
  return {
    'candidates': [
      {
        'content': {'role': 'model', 'parts': parts}
      }
    ]
  };
}
