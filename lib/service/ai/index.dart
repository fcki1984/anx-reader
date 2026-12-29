import 'chat_turn.dart';
import 'tools/tool_selection.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'dart:async';
import 'ai_failure.dart';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_key_rotator.dart';
import 'package:anx_reader/service/ai/ai_request_queue.dart';
import 'package:anx_reader/widgets/ai/ai_queue_notice.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/service/ai/langchain_ai_config.dart';
import 'package:anx_reader/service/ai/langchain_registry.dart';
import 'package:anx_reader/service/ai/langchain_runner.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/prompts.dart';

final CancelableLangchainRunner _runner = CancelableLangchainRunner();

final _queue = AiRequestQueue(
  limit: () => Prefs().aiRpm,
  onWait: AiQueueNotice().update,
);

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
  ChatTurnScope? turnScope,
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
  final activeRunner = runner ?? _runner;
  final revision = activeRunner.cancelRevision;
  bool current() =>
      activeRunner.cancelRevision == revision && isCurrent?.call() != false;
  void checkEnabled() {
    if (checkScene && !isAiScenarioEnabled(scenario)) {
      final context = navigatorKey.currentContext;
      if (context == null) throw StateError('AI task disabled');
      final l = L10n.of(context);
      throw StateError('${aiScenarioLabel(l, scenario)} · ${l.aiSceneOff}');
    }
  }

  checkEnabled();
  final selection = route ??
      (identifier == null ? null : AiRoute(providerId: identifier, model: ''));
  // OCR images are confirmed for a specific model. Recheck that scene
  // before each page and after waiting, even for an already opened preview.
  AiProvider? resolve() =>
      explicitProvider != null && scenario != AiScenario.ocr
          ? explicitProvider
          : resolveAiProvider(loadAiProviders(), scenario, override: selection);
  final provider = explicitProvider ?? resolve();
  Never unavailable() {
    final context = navigatorKey.currentContext;
    if (context == null) throw StateError('AI service or model unavailable');
    final l = L10n.of(context);
    throw StateError(
        aiScenarioIssue(l, loadAiProviders(), scenario, route: selection) ??
            '${aiScenarioLabel(l, scenario)} · ${l.aiSceneUnavailable}');
  }

  if (provider == null ||
      !CloudAi.available(provider) ||
      provider.url.trim().isEmpty ||
      provider.model.trim().isEmpty) {
    unavailable();
  }
  if (!await _queue.enter(() {
    checkEnabled();
    if (!current()) return false;
    if (Prefs().aiRpm > 0 &&
        (!CloudAi.available(provider) ||
            !sameAiDestination(resolve(), provider))) {
      unavailable();
    }
    return true;
  })) {
    return;
  }
  checkEnabled();
  if (!current()) return;
  // Never redirect a queued question when the active default changes, or
  // send using a provider or key removed while the request was waiting.
  if (!CloudAi.available(provider) || !sameAiDestination(resolve(), provider)) {
    unavailable();
  }
  final window = AiContextWindow.forProvider(provider,
      useProviderOutput: maxOutputTokens == null);
  final output = (maxOutputTokens ?? window.replyTokens)
      .clamp(1, window.replyTokens)
      .toInt();
  final config = (CloudAi.isVirtual(provider)
          ? LangchainAiConfig.fromCloud(provider,
              sessionId: sessionId, taskOutput: maxOutputTokens != null)
          : LangchainAiConfig.fromProvider(
              providerId: provider.id,
              model: provider.model,
              apiKey: explicitProvider == null
                  ? AiKeyRotator.getNextKey(provider,
                      sessionId: useAgent ? sessionId : null)!
                  : provider.currentApiKey!,
              url: provider.url,
              reasoningEffort: provider.reasoningEffort,
            ))
      .copyWith(maxTokens: output, maxOutputTokens: output);
  final query =
      toolQuery ?? _latestHumanMessage(messages)?.contentAsString ?? '';
  final agent = useAgent && (discussion || scenario == AiScenario.chat);
  final registry = LangchainAiRegistry(ref,
      isCurrent: isCurrent,
      sources: sources,
      turnScope: turnScope,
      sessionId: sessionId,
      discussion: discussion,
      readerQuery: toolIntent(query));
  final available =
      registry.resolveByProtocol(provider.protocol, config, useAgent: agent);
  final status = agent && !discussion
      ? toolAvailabilityForTurn(query, available.tools, sessionId,
          allowedIds: turnScope?.tools)
      : null;
  var tools = available.tools;
  if (status != null) {
    tools = const [];
  } else if (agent && tools.isNotEmpty) {
    tools = await selectTurnTools(tools, query,
        offerWeb: !discussion, bookAttached: sources?.bookId != null);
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
  if (!current()) {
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
      if (!current()) {
        pipeline.model.close();
        return;
      }
      input.addAll(prepared);
    } catch (_) {
      pipeline.model.close();
      rethrow;
    }
  }
  if (checkScene && !isAiScenarioEnabled(scenario)) {
    pipeline.model.close();
    checkEnabled();
  }
  if (!CloudAi.available(provider) || !sameAiDestination(resolve(), provider)) {
    pipeline.model.close();
    unavailable();
  }
  if (status != null && input.isNotEmpty) {
    input.insert(input.length - 1, ChatMessage.system(status));
  }
  yield* _executeStream(
    window: window,
    runner: runner ?? _runner,
    model: pipeline.model,
    pipeline: pipeline,
    sanitizedMessages: sanitizeMessagesForPrompt(input),
    useAgent: agent,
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
    sanitizedMessages: sanitizeMessagesForPrompt(messages),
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
    throw AiFailure.classify(error);
  } finally {
    try {
      model.close();
    } catch (_) {}
  }
}

List<ChatMessage> sanitizeMessagesForPrompt(List<ChatMessage> messages) {
  return messages.map((message) {
    if (message is AIChatMessage) {
      final plainText = chatAnswerForContext(message.content);
      if (plainText == message.content && message.reasoningContent.isEmpty) {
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
