import 'tools/tool_selection.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'dart:async';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_key_rotator.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/service/ai/session_tools.dart';
import 'package:anx_reader/service/ai/tools/mindmap_tool.dart';
import 'package:anx_reader/service/ai/tools/study_cards_tool.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/prompts.dart';

final CancelableLangchainRunner _runner = CancelableLangchainRunner();

// Global request timestamps list for RPM throttling
final List<DateTime> _aiRequestTimestamps = [];

/// Throttle AI requests if RPM limit is configured (sliding 1-minute window).
Future<void> _throttleIfNeeded() async {
  final rpm = Prefs().aiRpm;
  if (rpm <= 0) return;
  final now = DateTime.now();
  final windowStart = now.subtract(const Duration(minutes: 1));
  _aiRequestTimestamps.removeWhere((ts) => ts.isBefore(windowStart));
  if (_aiRequestTimestamps.length >= rpm) {
    final oldest = _aiRequestTimestamps.first;
    final waitUntil = oldest.add(const Duration(minutes: 1));
    final waitDuration = waitUntil.difference(DateTime.now());
    if (waitDuration > Duration.zero) {
      await Future.delayed(waitDuration);
    }
    final newNow = DateTime.now();
    _aiRequestTimestamps.removeWhere(
        (ts) => ts.isBefore(newNow.subtract(const Duration(minutes: 1))));
  }
  _aiRequestTimestamps.add(DateTime.now());
}

Stream<String> aiGenerateStream(
  List<ChatMessage> messages, {
  String? identifier,
  AiScenario scenario = AiScenario.chat,
  AiRoute? route,
  AiProvider? explicitProvider,
  bool regenerate = false,
  bool Function()? isCurrent,
  bool useAgent = false,
  ChatBookSources? sources,
  String? toolQuery,
  bool discussion = false,
  int? maxOutputTokens,
  String? sessionId,
  Future<List<ChatMessage>> Function(AiProvider provider, int overhead)?
      prepareChat,
  WidgetRef? ref,
  CancelableLangchainRunner? runner,
}) async* {
  assert(!useAgent || ref != null);
  // Explicit background/diagnostic calls without a scene have their
  // own controls (automatic memory, compression and connection tests).
  final checkScene =
      explicitProvider == null || scenario != AiScenario.chat || useAgent;
  void checkEnabled() {
    if (checkScene && !isAiScenarioEnabled(scenario)) {
      final context = navigatorKey.currentContext;
      throw StateError(
          context == null ? 'AI task disabled' : L10n.of(context).aiSceneOff);
    }
  }

  checkEnabled();
  await _throttleIfNeeded();
  checkEnabled();
  // The reader can be paused or closed while waiting for the rate limit.
  if (isCurrent?.call() == false) return;
  final registry = LangchainAiRegistry(ref,
      sources: sources, sessionId: sessionId, discussion: discussion);
  final provider = explicitProvider ??
      resolveAiProvider(
        loadAiProviders(),
        scenario,
        override: route ??
            (identifier == null
                ? null
                : AiRoute(providerId: identifier, model: '')),
      );
  if (provider == null ||
      !provider.hasValidKey ||
      provider.url.trim().isEmpty ||
      provider.model.trim().isEmpty) {
    final context = navigatorKey.currentContext;
    throw StateError(context == null
        ? 'AI service or model unavailable'
        : L10n.of(context).aiServiceNotConfigured);
  }
  final window = AiContextWindow.forProvider(provider);
  final output = (maxOutputTokens ?? window.replyTokens)
      .clamp(1, window.replyTokens)
      .toInt();
  final config = LangchainAiConfig.fromProvider(
    providerId: provider.id,
    model: provider.model,
    apiKey: explicitProvider == null
        ? AiKeyRotator.getNextKey(provider,
            sessionId: useAgent ? sessionId : null)!
        : provider.currentApiKey!,
    url: provider.url,
    reasoningEffort: provider.reasoningEffort,
  ).copyWith(maxTokens: output, maxOutputTokens: output);
  final agent = useAgent &&
      (discussion ||
          scenario == AiScenario.chat ||
          scenario == AiScenario.vision);
  final available =
      registry.resolveByProtocol(provider.protocol, config, useAgent: agent);
  final query =
      toolQuery ?? _latestHumanMessage(messages)?.contentAsString ?? '';
  final status = agent && !discussion
      ? toolAvailabilityForTurn(query, available.tools, sessionId)
      : null;
  // The notes page already supplies the material. Offer only the requested
  // renderer, without adding regular chat tools or its system prompt.
  final renderer = switch (scenario) {
    AiScenario.mindmap => MindmapTool().tool,
    AiScenario.cards => StudyCardsTool().tool,
    _ => null,
  };
  var tools = available.tools;
  if (renderer != null) {
    tools = [
      if (SessionTools(sessionId).enabled.contains(renderer.name)) renderer,
    ];
  } else if (status != null) {
    tools = const [];
  } else if (agent && tools.isNotEmpty) {
    tools = await selectTurnTools(tools, query, bookAttached: sources != null);
  }
  final pipeline = LangchainPipeline(
    model: available.model,
    systemMessage: available.systemMessage,
    tools: tools,
  );
  if (checkScene && !isAiScenarioEnabled(scenario)) {
    pipeline.model.close();
    checkEnabled();
  }
  if (isCurrent?.call() == false) {
    pipeline.model.close();
    return;
  }
  final input = <ChatMessage>[
    if (prepareChat == null) ...messages,
  ];
  if (prepareChat != null) {
    final extra = [
      ...input,
      if (pipeline.systemMessage != null) pipeline.systemMessage!,
      if (status != null) ChatMessage.system(status),
    ];
    try {
      final prepared = await prepareChat(
          provider,
          AiContextWindow.toolCost(pipeline.tools) +
              extra.fold<int>(
                  0, (cost, m) => cost + AiContextWindow.messageCost(m)));
      if (isCurrent?.call() == false) {
        pipeline.model.close();
        return;
      }
      input.addAll(prepared);
    } catch (_) {
      pipeline.model.close();
      rethrow;
    }
  }
  if (status != null && input.isNotEmpty) {
    input.insert(input.length - 1, ChatMessage.system(status));
  }
  yield* _executeStream(
    window: window,
    runner: runner ?? _runner,
    model: pipeline.model,
    pipeline: pipeline,
    sanitizedMessages: _sanitizeMessagesForPrompt(input),
    useAgent: agent || renderer != null,
  );
}

void cancelActiveAiRequest() {
  _runner.cancel();
}

/// Exposed for unit tests to verify agent vs zero-tool fallback streaming
/// (both text and multimodal image inputs) without requiring live network calls.
@visibleForTesting
Stream<String> executeAiPipelineForTest({
  required BaseChatModel model,
  required LangchainPipeline pipeline,
  required List<ChatMessage> messages,
  required bool useAgent,
  AiContextWindow window = const AiContextWindow(),
}) {
  return _executeStream(
    window: window,
    runner: _runner,
    model: model,
    pipeline: pipeline,
    sanitizedMessages: _sanitizeMessagesForPrompt(messages),
    useAgent: useAgent,
  );
}

/// Execute the AI stream with the given model and pipeline
Stream<String> _executeStream({
  required CancelableLangchainRunner runner,
  required BaseChatModel model,
  required LangchainPipeline pipeline,
  required List<ChatMessage> sanitizedMessages,
  required AiContextWindow window,
  required bool useAgent,
}) async* {
  try {
    Stream<String> stream;
    if (useAgent && pipeline.tools.isNotEmpty) {
      final latestHuman = _latestHumanMessage(sanitizedMessages);
      if (latestHuman == null) {
        yield 'No user input provided';
        return;
      }

      final historyMessages = sanitizedMessages
          .sublist(0, sanitizedMessages.length - 1)
          .toList(growable: false);

      stream = runner.streamAgent(
        window: window,
        model: model,
        tools: pipeline.tools,
        history: historyMessages,
        input: chatMessageDisplayContent(latestHuman),
        inputMessage: latestHuman,
        systemMessage: pipeline.systemMessage,
      );
    } else {
      // When Agent mode is requested with 0 enabled tools, seamlessly fall back
      // to normal chat streaming while keeping system guidance and all text +
      // multimodal image parts intact.
      final promptMessages = <ChatMessage>[
        if (pipeline.systemMessage != null) pipeline.systemMessage!,
        ...sanitizedMessages,
      ];
      final prompt = PromptValue.chat(window.fit(promptMessages));
      stream = runner.stream(model: model, prompt: prompt);
    }

    yield* stream;
  } on AiContextTooLong {
    rethrow;
  } catch (error) {
    final message = error.toString().toLowerCase();
    if (message.contains('context_length_exceeded') ||
        message.contains('context length') ||
        message.contains('context window')) {
      throw const AiContextTooLong();
    }
    throw StateError(_mapError(error));
  } finally {
    try {
      model.close();
    } catch (_) {}
  }
}

String _mapError(Object error) {
  final base = 'Error: ';

  if (error is TimeoutException) {
    return '${base}Request timed out';
  }

  if (error is SocketException) {
    return '${base}Network error';
  }

  final message = error.toString().toLowerCase();

  if (message.contains('401') ||
      message.contains('unauthorized') ||
      message.contains('invalid api key')) {
    return '${base}Authentication failed. Please verify API key.';
  }

  if (message.contains('429') || message.contains('rate limit')) {
    return '${base}Rate limit reached. Try again later.';
  }

  if (message.contains('timeout')) {
    return '${base}Request timed out';
  }

  if (message.contains('network') ||
      message.contains('socket') ||
      message.contains('failed host lookup')) {
    return '${base}Network error';
  }

  if (error is TypeError ||
      message.contains("is not a subtype of type 'string'") ||
      (message.contains('null') && message.contains('string'))) {
    return '${base}Provider returned an unexpected response. '
        'Check that the URL, protocol, and model match the API '
        '(Claude-compatible endpoints must return Anthropic-shaped messages).';
  }

  return '${base}AI request failed. Check the URL, protocol and model.';
}

List<ChatMessage> _sanitizeMessagesForPrompt(List<ChatMessage> messages) {
  return messages.map((message) {
    if (message is AIChatMessage) {
      if (message.reasoningContent.isNotEmpty) {
        return AIChatMessage(
          content: message.content,
          toolCalls: message.toolCalls,
        );
      }
      final plainText = reasoningContentToPlainText(message.content);
      if (plainText == message.content) {
        return message;
      }
      return AIChatMessage(
        content: plainText,
        toolCalls: message.toolCalls,
      );
    }
    return message;
  }).toList(growable: false);
}

HumanChatMessage? _latestHumanMessage(List<ChatMessage> messages) {
  for (var i = messages.length - 1; i >= 0; i--) {
    final message = messages[i];
    if (message is HumanChatMessage) {
      return message;
    }
  }
  return null;
}
