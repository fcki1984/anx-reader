import 'dart:async';
import 'dart:convert';

import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:langchain/langchain.dart';

import 'search/search_report.dart';
import 'tools/visualization_tool.dart';

class CancelableLangchainRunner {
  CancelableLangchainRunner(
      {this.responseIdleTimeout = const Duration(minutes: 3)});

  // Each provider call starts its own idle timer. Tool execution, reader
  // confirmation and the duration of a steadily streaming answer do not count.
  final Duration responseIdleTimeout;

  static const String thinkTag = '<think/>';
  void Function()? _cancelStream;
  void Function()? _cancelAgent;
  AiMessageUsage _usage = const AiMessageUsage();
  AiMessageUsage get usage => _usage;
  int? lastInputTokens;
  AiMessageUsage _usageFrom(ChatResult result) {
    final usage = result.usage;
    final cache = result.metadata['cacheReadTokens'];
    final snapshot = AiMessageUsage(
      inputTokens: usage.promptTokens,
      outputTokens: usage.responseTokens,
      cacheReadTokens: cache is int ? cache : null,
    );
    return snapshot;
  }

  void _recordCall(AiMessageUsage reported) {
    if (reported.isEmpty) return;
    lastInputTokens = reported.inputTokens;
    _usage = _usage.plus(reported);
  }

  int _cancelRevision = 0;
  int get cancelRevision => _cancelRevision;

  void cancel() {
    _cancelRevision++;
    _cancelAgent?.call();
    _cancelStream?.call();
  }

  Stream<String> stream({
    required BaseChatModel model,
    required PromptValue prompt,
  }) {
    String thinkBuffer = '';
    String answerBuffer = '';
    var callUsage = const AiMessageUsage();
    bool reasoningDetected = false;
    bool answerPhaseStarted = false;

    late StreamController<String> controller;
    StreamSubscription<ChatResult>? subscription;
    void stop() {
      if (_cancelStream == stop) _cancelStream = null;
      _recordCall(callUsage);
      callUsage = const AiMessageUsage();
      final active = subscription;
      subscription = null;
      unawaited(_cancelSubscription(active));
      unawaited(_closeModel(model));
      if (!controller.isClosed) unawaited(controller.close());
    }

    controller = StreamController<String>(
      onListen: () {
        _cancelStream = stop;
        final source = model.stream(prompt).timeout(responseIdleTimeout);
        subscription = source.listen(
          (event) {
            final candidate = _usageFrom(event);
            if (!candidate.isEmpty)
              callUsage = callUsage.mergeReported(candidate);
            final rawChunk = event.output.content;
            final reasoningChunk = event.output.reasoningContent;
            if (rawChunk.isEmpty && reasoningChunk.isEmpty) {
              return;
            }

            if (reasoningChunk.isNotEmpty) {
              reasoningDetected = true;
              thinkBuffer += reasoningChunk;
            }

            var contentChunk = rawChunk;
            if (contentChunk.isNotEmpty && _isThinkChunk(contentChunk)) {
              reasoningDetected = true;
              thinkBuffer += _cleanThinkChunk(contentChunk);
              contentChunk = '';
            }

            if (contentChunk.isNotEmpty) {
              if (reasoningDetected && !answerPhaseStarted) {
                if (contentChunk.trim().isEmpty) {
                  thinkBuffer += contentChunk;
                } else {
                  answerPhaseStarted = true;
                  answerBuffer += contentChunk;
                }
              } else {
                answerBuffer += contentChunk;
              }
            }

            final aggregated = reasoningDetected
                ? composeReasoningEnvelope(
                    answerContent: answerBuffer,
                    reasoningContent: thinkBuffer.trim(),
                  )
                : answerBuffer;

            if (!controller.isClosed) {
              controller.add(aggregated);
            }
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!controller.isClosed) {
              controller.addError(error, stackTrace);
              stop();
            }
          },
          onDone: () {
            subscription = null;
            stop();
          },
          cancelOnError: true,
        );
      },
      onCancel: () {
        if (!controller.isClosed) stop();
      },
    );

    return controller.stream;
  }

  Stream<String> streamAgent({
    required BaseChatModel model,
    required List<Tool> tools,
    required List<ChatMessage> history,
    required String input,
    HumanChatMessage? inputMessage,
    ChatMessage? systemMessage,
    int maxIterations = 120,
    AiContextWindow window = const AiContextWindow(),
  }) {
    final cancelled = Completer<void>();
    void stop() {
      if (!cancelled.isCompleted) cancelled.complete();
    }

    final controller = StreamController<String>(onCancel: stop);
    _cancelAgent = stop;
    StreamSubscription<ChatResult>? subscription;

    Future<void>(() async {
      final parser = const ToolsAgentOutputParser();
      final steps = <AgentStep>[];
      final timeline = <_ReasoningItem>[];
      // String? pendingThought;
      var iterations = 0;

      void emit() {
        if (controller.isClosed || cancelled.isCompleted) return;
        controller.add(
          _composeAgentPayload(
            timeline: timeline,
          ),
        );
      }

      void appendThinkingChunk(String text) {
        if (timeline.isNotEmpty &&
            timeline.last.type == _ReasoningItemType.think) {
          timeline.last.appendText(text);
        } else {
          timeline.add(_ReasoningItem.think(text));
        }
      }

      void appendReplyChunk(String text) {
        if (timeline.isNotEmpty &&
            timeline.last.type == _ReasoningItemType.reply) {
          timeline.last.appendText(text);
        } else {
          timeline.add(_ReasoningItem.reply(text));
        }
      }

      List<ChatMessage> buildScratchpad() {
        final scratchpad = <ChatMessage>[];
        final seenLogs = <int>{};

        for (final step in steps) {
          for (final logMessage in step.action.messageLog) {
            final key = identityHashCode(logMessage);
            if (seenLogs.add(key)) {
              scratchpad.add(_withoutViewCode(logMessage));
            }
          }

          scratchpad.add(
            ChatMessage.tool(
              toolCallId: step.action.id,
              content: step.observation,
            ),
          );
        }

        return scratchpad;
      }

      List<ChatMessage> buildConversation() {
        return <ChatMessage>[
          if (systemMessage != null) systemMessage,
          ...history,
          inputMessage ?? ChatMessage.humanText(input),
          ...buildScratchpad(),
        ];
      }

      var streamFailed = false;
      var consecutiveToolErrors = 0;

      try {
        while (iterations < maxIterations && !cancelled.isCompleted) {
          // Discovery may grant another read-only schema for the next step.
          final toolMap = <String, Tool>{
            for (final tool in tools) tool.name: tool,
            ExceptionTool.toolName: ExceptionTool(),
          };
          final toolSpecs = tools.cast<ToolSpec>().toList(growable: false);
          final toolCost = AiContextWindow.toolCost(toolSpecs);
          final promptMessages =
              window.fit(buildConversation(), tools: toolCost);
          if (promptMessages.isEmpty) {
            throw StateError('Agent prompt messages cannot be empty');
          }

          final prompt = PromptValue.chat(promptMessages);
          final options = model.defaultOptions.copyWith(tools: toolSpecs);

          ChatResult? aggregated;
          var callUsage = const AiMessageUsage();
          final completer = Completer<void>();
          subscription = model
              .stream(prompt, options: options)
              .timeout(responseIdleTimeout)
              .listen(
            (chunk) {
              final candidate = AiMessageUsage(
                inputTokens: chunk.usage.promptTokens,
                outputTokens: chunk.usage.responseTokens,
                cacheReadTokens: chunk.metadata['cacheReadTokens'] is int
                    ? chunk.metadata['cacheReadTokens'] as int
                    : null,
              );
              // Streaming providers commonly repeat cumulative usage on the
              // terminal event. Keep the last report for this API call.
              if (!candidate.isEmpty)
                callUsage = callUsage.mergeReported(candidate);
              final normalizedChunk = _normalizeThinkChunk(chunk);

              aggregated = aggregated == null
                  ? normalizedChunk
                  : aggregated!.concat(normalizedChunk);
              final output = aggregated!.output;
              final reasoningChunk = normalizedChunk.output.reasoningContent;

              if (reasoningChunk.isNotEmpty) {
                appendThinkingChunk(reasoningChunk);
                emit();
              }

              if (output.toolCalls.isEmpty) {
                final textChunk = normalizedChunk.output.content;
                if (textChunk.isNotEmpty) {
                  appendReplyChunk(textChunk);
                  emit();
                }
              }
            },
            onError: (Object error, StackTrace stack) {
              _recordCall(callUsage);
              streamFailed = true;
              if (!controller.isClosed && !cancelled.isCompleted) {
                controller.addError(error, stack);
              }
              if (!completer.isCompleted) {
                completer.completeError(error, stack);
              }
            },
            onDone: () {
              subscription = null;
              if (!completer.isCompleted) {
                completer.complete();
              }
            },
            cancelOnError: true,
          );

          // Cancelling a subscription does not fire its onDone callback.
          await Future.any([completer.future, cancelled.future]);
          if (!streamFailed) _recordCall(callUsage);
          if (cancelled.isCompleted) return;

          if (aggregated == null) {
            throw StateError('Model returned no output');
          }

          final message = aggregated!.output;
          final hydratedMessage = _hydrateToolArguments(message);
          final actions = await parser.parseChatMessage(hydratedMessage);

          // if (message.toolCalls.isNotEmpty || pendingThought != null) {
          //   // pendingThought = null;
          // }

          var shouldStop = false;
          for (final action in actions) {
            if (cancelled.isCompleted) return;
            if (action is AgentFinish) {
              shouldStop = true;
              break;
            }

            final agentAction = action as AgentAction;

            final tool = toolMap[agentAction.tool];
            final toolStep = _ToolStep(
              action: agentAction,
              status: ToolStepStatus.pending,
            );
            timeline.add(_ReasoningItem.tool(toolStep));
            emit();

            try {
              if (tool == null) {
                throw StateError('Requested tool is unavailable');
              }
              final toolInput = tool.getInputFromJson(agentAction.toolInput);
              final observation = await Future.any<dynamic>([
                tool.invoke(toolInput),
                cancelled.future,
              ]);
              if (cancelled.isCompleted) return;
              final observationText = observation.toString();
              _checkToolResult(observationText, agentAction.tool);
              consecutiveToolErrors = 0;
              toolStep.status = ToolStepStatus.success;
              // The model receives the observation for this run. Only the
              // display receipt goes into saved messages and sync.
              toolStep.output = toolReceipt(agentAction.tool, observationText);
              toolStep.observation = observationText;
              emit();
              steps.add(
                AgentStep(
                  action: agentAction,
                  observation: observationText,
                ),
              );
            } catch (error) {
              if (cancelled.isCompleted) return;
              AnxLog.severe(
                  'Tool ${tool?.name ?? "unknown"} failed (${error.runtimeType})');
              final message = error.toString();
              consecutiveToolErrors += 1;
              toolStep.status = ToolStepStatus.failed;
              final search = _isSearch(agentAction.tool)
                  ? SearchIssue.fromError(error)
                  : null;
              toolStep.error = search?.name ?? message;
              final recoveryObservation = search != null
                  ? '${search.description} Answer from available evidence and state the gap. Do not retry or switch tools.'
                  : 'Tool ${agentAction.tool} failed with error: $message. '
                      'Either correct the input, use another available tool, or answer with the context already available.';
              toolStep.observation = recoveryObservation;
              emit();
              steps.add(
                AgentStep(
                  action: agentAction,
                  observation: recoveryObservation,
                ),
              );
              if (consecutiveToolErrors >= 3) {
                // The failed step already contains the diagnostic. Do not copy
                // internal errors into the reader-visible response or comments.
                emit();
                shouldStop = true;
                break;
              }
              continue;
            }

            if (tool.returnDirect) {
              final direct = toolStep.output ?? '';
              appendReplyChunk(direct);
              emit();
              shouldStop = true;
              break;
            }
          }

          if (shouldStop) {
            break;
          }

          iterations += 1;
        }
      } catch (error, stack) {
        if (!controller.isClosed && !streamFailed && !cancelled.isCompleted) {
          controller.addError(error, stack);
        }
      } finally {
        if (_cancelAgent == stop) _cancelAgent = null;
        final cleanup = _cancelSubscription(subscription);
        await _closeModel(model);
        await cleanup;
        if (!controller.isClosed) {
          await controller.close();
        }
      }
    });

    return controller.stream;
  }

  bool _isSearch(String name) =>
      name == 'web_search' || name == 'book_content_search';

  // RepositoryTool reports failures in an envelope. Plain text tools can
  // still return arbitrary strings, including non-JSON data.
  void _checkToolResult(String result, String tool) {
    if (!result.trimLeft().startsWith('{')) return;
    try {
      final decoded = jsonDecode(result);
      if (decoded is Map && decoded['status'] == 'error') {
        if (_isSearch(tool)) {
          throw SearchFailure(SearchIssue.fromCode(decoded['reason']));
        }
        throw StateError(decoded['message']?.toString() ?? 'Tool failed');
      }
    } on FormatException {
      return;
    }
  }

  ChatResult _normalizeThinkChunk(ChatResult chunk) {
    final content = _normalizeThinkText(chunk.output.content);
    final reasoningContent = _normalizeThinkText(chunk.output.reasoningContent);
    final output = AIChatMessage(
      content: content,
      reasoningContent: reasoningContent,
      toolCalls: chunk.output.toolCalls,
    );

    return ChatResult(
      output: output,
      usage: chunk.usage,
      id: chunk.id,
      finishReason: chunk.finishReason,
      metadata: chunk.metadata,
    );
  }

  String _normalizeThinkText(String text) {
    if (text.isEmpty || !_isThinkChunk(text)) {
      return text;
    }
    return _cleanThinkChunk(text);
  }

  String _composeAgentPayload({
    required List<_ReasoningItem> timeline,
  }) {
    final timer = ChatMeasurement.start();
    final buffer = StringBuffer();
    for (final item in timeline) {
      final tag = item.toTag();
      if (tag.isNotEmpty) {
        buffer.write(tag);
      }
    }
    final payload = buffer.toString();
    ChatMeasurement.record
        ?.call('timeline', micros: timer?.elapsedMicroseconds);
    return payload;
  }

  bool _isThinkChunk(String chunk) {
    return chunk.startsWith(thinkTag);
  }

  String _cleanThinkChunk(String chunk) {
    return chunk.substring(thinkTag.length);
  }

  AIChatMessage _hydrateToolArguments(AIChatMessage message) {
    if (message.toolCalls.isEmpty) {
      return message;
    }

    var mutated = false;
    final enrichedToolCalls = <AIChatMessageToolCall>[];

    for (final toolCall in message.toolCalls) {
      if (toolCall.arguments.isNotEmpty ||
          toolCall.argumentsRaw.trim().isEmpty) {
        enrichedToolCalls.add(toolCall);
        continue;
      }

      try {
        final decoded = jsonDecode(toolCall.argumentsRaw);
        if (decoded is Map<String, dynamic>) {
          enrichedToolCalls.add(
            AIChatMessageToolCall(
              id: toolCall.id,
              name: toolCall.name,
              argumentsRaw: toolCall.argumentsRaw,
              arguments: decoded,
            ),
          );
          mutated = true;
          continue;
        }
      } catch (_) {
        // Keep original tool call if decoding fails.
      }

      enrichedToolCalls.add(toolCall);
    }

    if (!mutated) {
      return message;
    }

    return AIChatMessage(
      content: message.content,
      reasoningContent: message.reasoningContent,
      toolCalls: enrichedToolCalls,
    );
  }

  // Terminating an HTTP stream can itself surface an incomplete SSE frame.
  // The initiating stop or stream error has already determined the outcome.
  Future<void> _cancelSubscription(
      StreamSubscription<ChatResult>? active) async {
    try {
      await active?.cancel();
    } catch (_) {
      // Keep late transport cleanup errors out of the next conversation.
    }
  }

  Future<void> _closeModel(BaseChatModel model) async {
    try {
      model.close();
    } catch (_) {
      // ignore close errors
    }
  }
}

// Preserve call IDs and all sibling calls for the tool protocol. The view
// stays in the saved message, not in each subsequent request of this turn.
ChatMessage _withoutViewCode(ChatMessage message) {
  if (message is! AIChatMessage ||
      !message.toolCalls.any((c) => c.name == VisualizationTool.id)) {
    return message;
  }
  AIChatMessageToolCall compact(AIChatMessageToolCall call) {
    if (call.name != VisualizationTool.id) return call;
    final title = call.arguments['title'];
    final args = <String, dynamic>{
      'title': title is String && title.length <= 160 ? title : '',
      'html': '[local visualization omitted]',
      'text': '[local alternative omitted]',
    };
    return AIChatMessageToolCall(
        id: call.id,
        name: call.name,
        arguments: args,
        argumentsRaw: jsonEncode(args));
  }

  return AIChatMessage(
      content: message.content,
      reasoningContent: message.reasoningContent,
      toolCalls: message.toolCalls.map(compact).toList());
}

/// Preserve pagination and truncation notices, never private note bodies,
/// IDs or anchors. A malformed response must also fail closed.
String? toolReceipt(String name, String observation) {
  if (name == 'load_reading_skill') return null;
  if (name != 'notes_search') return observation;
  try {
    final raw = jsonDecode(observation);
    if (raw case {'status': 'ok', 'name': 'notes_search', 'data': Map data}) {
      final rows = data['results'];
      if (rows is! List) return null;
      return jsonEncode({
        'status': 'ok',
        'name': name,
        'data': {
          for (final key in [
            'offset',
            'returned',
            'total',
            'nextOffset',
            'covered',
            'resumeOffset',
            'shortened',
            'uncited'
          ])
            if (data[key] is int) key: data[key],
          if (data['complete'] is bool) 'complete': data['complete'],
          if (data['thoughtsDenied'] == true) 'thoughtsDenied': true,
          if (const {'page_limit', 'response_budget'}.contains(data['reason']))
            'reason': data['reason'],
          'results': [
            for (final row in rows)
              <String, bool>{
                if (row is Map && row['clipped'] == true) 'clipped': true
              }
          ],
        }
      });
    }
  } on FormatException {
    return null;
  }
  return null;
}

class _ToolStep {
  _ToolStep({
    required this.action,
    required this.status,
  }) : observation = '';

  final AgentAction action;
  ToolStepStatus status;
  String observation;
  String? output;
  String? error;

  AgentStep toAgentStep() =>
      AgentStep(action: action, observation: observation);

  String toTag() {
    String? encode(String? value) {
      if (value == null || value.isEmpty) {
        return null;
      }
      final encoded = base64Encode(utf8.encode(value));
      return _escapeAttr(encoded);
    }

    final buffer = StringBuffer(
      '<tool-step name=\'${_escapeAttr(action.tool)}\' '
      "status='${status.name}'",
    );
    final inputEncoded = switch ((action.tool, status)) {
      ('notes_search', _) ||
      (VisualizationTool.id, ToolStepStatus.pending) =>
        null,
      (VisualizationTool.id, ToolStepStatus.failed) =>
        encode(VisualizationTool.fallbackInput(action.toolInput)),
      _ => encode(jsonEncode(action.toolInput)),
    };
    if (inputEncoded != null) {
      buffer.write(" input_b64='$inputEncoded'");
    }
    final outputEncoded = encode(output);
    if (outputEncoded != null) {
      buffer.write(" output_b64='$outputEncoded'");
    }
    final errorEncoded = encode(error);
    if (errorEncoded != null) {
      buffer.write(" error_b64='$errorEncoded'");
    }
    buffer.write('/>');
    return buffer.toString();
  }
}

enum ToolStepStatus { pending, success, failed }

String _escapeAttr(String value) {
  return Uri.encodeComponent(value);
}

enum _ReasoningItemType { think, reply, tool }

class _ReasoningItem {
  _ReasoningItem.think(String text)
      : reply = text,
        toolStep = null,
        type = _ReasoningItemType.think;

  _ReasoningItem.reply(String text)
      : reply = text,
        toolStep = null,
        type = _ReasoningItemType.reply;

  _ReasoningItem.tool(this.toolStep)
      : reply = null,
        type = _ReasoningItemType.tool;

  String? reply;
  final _ToolStep? toolStep;
  final _ReasoningItemType type;

  void appendText(String text) {
    if (type != _ReasoningItemType.reply && type != _ReasoningItemType.think) {
      return;
    }
    reply = (reply ?? '') + text;
  }

  String toTag() {
    switch (type) {
      case _ReasoningItemType.think:
        final text = reply;
        if (text == null || text.isEmpty) {
          return '';
        }
        final encoded = base64Encode(utf8.encode(text));
        return "<think-block text_b64='${_escapeAttr(encoded)}'/>";
      case _ReasoningItemType.reply:
        final text = reply;
        if (text == null || text.isEmpty) {
          return '';
        }
        final encoded = base64Encode(utf8.encode(text));
        return "<reply text_b64='${_escapeAttr(encoded)}'/>";
      case _ReasoningItemType.tool:
        if (toolStep == null) {
          return '';
        }
        return toolStep!.toTag();
    }
  }
}
