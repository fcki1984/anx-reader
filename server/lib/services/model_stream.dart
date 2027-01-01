part of 'model_transport.dart';

const _incomplete = FormatException('Incomplete model reply');

bool _contextError(Object? value) {
  if (value is! Map) return false;
  final response = value['response'];
  final error = value['error'] ??
      (response is Map ? response['error'] : null) ??
      (value['type'] == 'error' ? value : null);
  return error is Map && error['code'] == 'context_length_exceeded';
}

void _checkContextLimit(Object? value) {
  if (_contextError(value)) throw const ModelInputTooLarge();
}

// A provider may report a context error after it has already generated
// billable content. Never let a summary worker split and resend that input.
bool _generated(Json value) {
  final type = value['type'];
  if (type is String &&
      (type.startsWith('response.output_') ||
          type.startsWith('response.function_call_arguments.') ||
          type.startsWith('response.reasoning_') ||
          type.startsWith('content_block_'))) return true;
  final parts = value['output'] ??
      value['content'] ??
      value['choices'] ??
      value['candidates'];
  if (parts is List && parts.isNotEmpty) return true;
  final message = value['message'];
  final usage = value['usage'] ??
      value['usageMetadata'] ??
      (message is Map ? message['usage'] : null);
  if (usage is! Map) return false;
  final generated = usage['output_tokens'] ??
      usage['completion_tokens'] ??
      usage['candidatesTokenCount'];
  return generated is int && generated > 0;
}

// An interrupted generation may carry public text, but never authorizes
// a tool call, a new answer or a retry of the original request.
typedef _ModelReply = ({Json body, String? interruption});

const _delivered = (body: <String, dynamic>{}, interruption: null);

/// Errors can arrive with HTTP 200, even after a complete-looking call.
_ModelReply _modelReply(Json obj, {bool packet = false, bool started = false}) {
  final type = obj['type'];
  final response = obj['response'];
  final snapshot = response is Json ? response : obj;
  final status = snapshot['status'];
  final contextError = _contextError(obj);
  if (contextError) {
    if (!started && !_generated(snapshot)) throw const ModelInputTooLarge();
  } else if (type == 'response.cancelled' || status == 'cancelled') {
    throw AiFailure('model_cancelled');
  } else if (obj['error'] != null ||
      snapshot['error'] != null ||
      type == 'error' ||
      type == 'response.failed' ||
      status == 'failed') {
    // An explicit upstream failure is distinct from an invalid response.
    // Do not forward the service's free-form error details or retry here.
    throw AiFailure('model_failed');
  }

  final delta = obj['delta'];
  final reason =
      obj['stop_reason'] ?? (delta is Map ? delta['stop_reason'] : null);
  final choice = (obj['choices'] as List?)?.firstOrNull;
  final finish = choice?['finish_reason'];
  final candidate = (obj['candidates'] as List?)?.firstOrNull;
  final gemini = candidate?['finishReason'];
  final details = snapshot['incomplete_details'];
  final incomplete = type == 'response.incomplete' || status == 'incomplete';
  final cause = incomplete && details is Map ? details['reason'] : null;
  String? interruption;
  if (contextError ||
      reason == 'model_context_window_exceeded' ||
      cause == 'context_length_exceeded') {
    interruption = 'model_context_limit';
  } else if (finish == 'length' ||
      reason == 'max_tokens' ||
      gemini == 'MAX_TOKENS' ||
      cause == 'max_output_tokens') {
    interruption = 'model_length';
  } else {
    final terminal = packet || type == 'response.completed';
    if (incomplete ||
        terminal && snapshot.containsKey('status') && status != 'completed') {
      throw _incomplete;
    }
    if (packet &&
        const ['response.created', 'response.in_progress', 'response.queued']
            .contains(type)) {
      throw _incomplete;
    }

    // Null means "still generating" in a delta. A complete packet can
    // omit a finish field for compatibility, but cannot leave it pending.
    void checkStop(Map? frame, String name, Object? stop, List<String> valid) {
      if (stop == null && (!packet || frame?.containsKey(name) != true)) return;
      if (!valid.contains(stop)) throw _incomplete;
    }

    checkStop(choice, 'finish_reason', finish, const ['stop', 'tool_calls']);
    checkStop(obj, 'stop_reason', reason,
        const ['end_turn', 'stop_sequence', 'tool_use']);
    checkStop(candidate, 'finishReason', gemini, const ['STOP']);
  }
  final wrapped = packet &&
      const ['response.incomplete', 'response.completed', 'response.failed']
          .contains(type);
  return (body: wrapped ? snapshot : obj, interruption: interruption);
}

// Some gateways omit optional finish fields from a complete JSON packet.
// An explicit unfinished item or a contradictory tool stop is never valid.
void _checkCompletedReply(Json obj, String protocol, bool hasCalls) {
  switch (protocol) {
    case 'responses':
      for (final item in obj['output'] ?? []) {
        if (item['status'] != null && item['status'] != 'completed') {
          throw _incomplete;
        }
      }
    case 'anthropic':
      final stop = obj['stop_reason'];
      if (stop != null && (stop == 'tool_use') != hasCalls) throw _incomplete;
    case 'openai':
      final finish = (obj['choices'] as List?)?.firstOrNull?['finish_reason'];
      if (finish != null && (finish == 'tool_calls') != hasCalls)
        throw _incomplete;
  }
}

/// Parse the provider's SSE first. In particular, HTTP/UTF-8 packet boundaries
/// need not match field lines, events, or individual tool arguments.
Stream<_ModelReply> _modelEvents(
    Stream<String> chunks, ModelUsage? usage) async* {
  final data = StringBuffer();
  var event = '';
  var started = false;
  _ModelReply decode() {
    final raw = data.toString();
    data.clear();
    if (raw == '[DONE]')
      return const (
        body: <String, dynamic>{'type': '[DONE]'},
        interruption: null
      );
    final obj = jsonDecode(raw) as Json;
    if (event.isNotEmpty && event != 'message') obj['type'] ??= event;
    usage?.observe(obj);
    final reply = _modelReply(obj, started: started);
    if (!started) started = _generated(obj);
    return reply;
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

/// Forward public text as it arrives. The terminal snapshot reconciles
/// streamed text, commentary and tools before any call can be dispatched.
Future<_ModelReply> _readModelStream(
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

Future<_ModelReply> _responsesStream(Stream<_ModelReply> events,
    void Function(dynamic) emit, void Function(List<String>)? preview) async {
  final items = SplayTreeMap<int, Json>();
  final args = <int, StringBuffer>{};
  final indices = <String, int>{};
  final fragments = <int, StringBuffer>{};
  final phases = <int, String>{};
  var hasCall = false;
  await for (final (body: event, :interruption) in events) {
    final id = event['item_id'] ?? event['item']?['id'];
    final index = event['output_index'] as int? ?? indices[id] ?? 0;
    final item = items[index];
    if (id is String && (indices[id] ??= index) != index) throw _incomplete;
    if (id != null && item?['id'] != null && item?['id'] != id) {
      throw _incomplete;
    }
    switch (interruption == null ? event['type'] : 'response.incomplete') {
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
      case 'response.incomplete':
      case 'response.completed':
        // The final snapshot repeats output_item.done and argument deltas.
        // Use it once, retaining reasoning items/IDs for the next turn.
        final full = (event['response']?['output'] ?? event['output']) as List?;
        if (interruption == null && full != null && full.isNotEmpty) {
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
        if (interruption == null &&
            hasCall &&
            !output.any((item) => item['type'] == 'function_call')) {
          throw _incomplete;
        }
        // Some compatible gateways omit the text, phase or entire item from
        // their final snapshot. Preserve the message at its original index.
        final messages = SplayTreeSet<int>.from(fragments.keys)
          ..addAll(items.keys.where((i) => items[i]?['type'] == 'message'));
        final originalPositions = items.keys.toList();
        for (final index in messages) {
          final prior = items[index];
          var position = full != null && full.isNotEmpty
              ? index
              : originalPositions.indexOf(index);
          if (prior?['id'] != null) {
            final byId =
                output.indexWhere((item) => item['id'] == prior?['id']);
            // Some gateways omit the message ID in the final snapshot.
            // Reconcile by slot only when there is no conflicting ID.
            if (byId >= 0 ||
                position >= 0 &&
                    position < output.length &&
                    output[position]['id'] != null) {
              position = byId;
            }
          }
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
          // Only the status from the terminal snapshot can supersede an
          // earlier output_item.added status. Do not inherit a stale
          // "in_progress" when a compatible gateway omits that field.
          if (found != null &&
              !found.containsKey('status') &&
              prior?['status'] == 'in_progress') {
            message.remove('status');
          }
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
        return (body: {'output': output}, interruption: interruption);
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

Future<_ModelReply> _chatStream(
    Stream<_ModelReply> events, void Function(dynamic) emit) async {
  final calls = SplayTreeMap<int, Json>();
  final args = <int, StringBuffer>{};
  final reasoning = StringBuffer(), public = StringBuffer();
  var done = false, sawChoice = false;
  String? finish, failure;
  await for (final (body: event, :interruption) in events) {
    if (event['type'] == '[DONE]') {
      done = true;
      break;
    }
    final choice = (event['choices'] as List?)?.firstOrNull;
    failure ??= interruption;
    if (choice == null && interruption != null) break;
    if (choice == null) continue; // Usage-only chunk after finish_reason.
    if (finish != null) throw _incomplete;
    sawChoice = true;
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
    if (failure != null) return (body: _delivered.body, interruption: failure);
    if (finish != 'stop' && !(done && sawChoice && finish == null))
      throw _incomplete;
    return _delivered;
  }
  if (failure == null && finish != 'tool_calls') throw _incomplete;
  return (
    body: {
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
    },
    interruption: failure
  );
}

Future<_ModelReply> _anthropicStream(
    Stream<_ModelReply> events, void Function(dynamic) emit) async {
  final blocks = SplayTreeMap<int, Json>();
  final pending = <int, StringBuffer>{};
  final content = <(int, String), StringBuffer>{};
  var hasCall = false;
  String? stop;
  await for (final (body: event, :interruption) in events) {
    final index = event['index'] as int? ?? 0;
    final block = blocks[index];
    switch (interruption == null ? event['type'] : 'message_stop') {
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
        if (interruption == null &&
            (pending.isNotEmpty || (stop == 'tool_use') != hasCall)) {
          throw _incomplete;
        }
        if (!hasCall)
          return (body: _delivered.body, interruption: interruption);
        for (final entry in content.entries) {
          final (index, field) = entry.key;
          blocks[index]![field] = entry.value.toString();
        }
        return (
          body: {'content': blocks.values.toList()},
          interruption: interruption
        );
      case '[DONE]':
        throw _incomplete;
    }
  }
  throw _incomplete;
}

Future<_ModelReply> _geminiStream(
    Stream<_ModelReply> events, void Function(dynamic) emit) async {
  final parts = <Json>[];
  var hasCall = false, complete = false;
  String? failure;
  await for (final (body: event, :interruption) in events) {
    if (event['type'] == '[DONE]') break;
    final candidate = (event['candidates'] as List?)?.firstOrNull;
    failure ??= interruption;
    if (candidate == null && interruption != null) break;
    if (candidate == null) continue;
    if (complete) throw _incomplete;
    final batch = (candidate['content']?['parts'] as List?)?.cast<Json>() ??
        const <Json>[];
    // GenerateContent sends function calls as structured parts. A signature
    // belongs to its original part and must travel back in the same order.
    parts.addAll(batch);
    // Dispatch checks partialArgs and willContinue for both JSON and SSE.
    // Wait for the terminal reason before classifying a partial tool call.
    hasCall |= batch.any((part) => part['functionCall'] != null);
    if (!hasCall) {
      for (final part in batch) {
        if (part['thought'] != true) emit(part['text']);
      }
    }
    complete = candidate['finishReason'] == 'STOP' || interruption != null;
  }
  if (!complete && failure == null) throw _incomplete;
  if (!hasCall) return (body: _delivered.body, interruption: failure);
  return (
    body: {
      'candidates': [
        {
          'content': {'role': 'model', 'parts': parts}
        }
      ]
    },
    interruption: failure
  );
}
