import 'dart:convert';
import 'dart:math' as math;

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_sync_core/model_generation.dart';
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';
import 'package:langchain_core/tools.dart';

import 'cloud_ai.dart';

enum AiContextPart { images, pins, input, tools }

class AiContextTooLong implements Exception {
  const AiContextTooLong([this.largest, this.tokens = 0]);

  final AiContextPart? largest;
  final int tokens;

  String message(L10n l) => switch (largest) {
        AiContextPart.images => l.aiWindowImage(tokens),
        AiContextPart.pins => l.aiWindowPins(tokens),
        AiContextPart.input => l.aiWindowInput(tokens),
        AiContextPart.tools => l.aiWindowTools(tokens),
        null => l.aiContextTooLong,
      };
}

/// The estimate is shared by the compaction preview and every outgoing call.
/// Never rewrite a saved message or an agent's original tool observation.
class AiContextWindow {
  const AiContextWindow([this.limit = defaultLimit, this._output]);

  factory AiContextWindow.forProvider(AiProvider provider,
      {bool useProviderOutput = true}) {
    final value = (CloudAi.isVirtual(provider)
            ? null
            : localLimit(provider.id, provider.model)) ??
        provider.modelContextLimits[provider.model] ??
        Prefs().prefs.getInt('$localChatBudgetPrefix${target(provider)}');
    return AiContextWindow(
        value != null && isValidContextLimit(value) ? value : defaultLimit,
        useProviderOutput ? CloudAi.generation(provider).output : null);
  }

  // A local edit has priority over a later provider catalog import.
  // Protocol changes do not change the identity of the model in a catalog.
  static String _limitKey(String id, String model) =>
      '${localChatBudgetPrefix}model.${jsonEncode([id, model])}';

  static int? localLimit(String id, String model) =>
      Prefs().prefs.getInt(_limitKey(id, model));

  static void saveLocalLimit(String id, String model, int? limit) {
    final key = _limitKey(id, model);
    if (limit == null) {
      Prefs().prefs.remove(key);
    } else {
      Prefs().prefs.setInt(key, limit);
    }
  }

  // Keep the original key for local summaries and legacy compaction budgets.
  static String target(AiProvider provider) => sha256
      .convert(utf8.encode(jsonEncode(
          [provider.id, provider.url, provider.protocol.name, provider.model])))
      .toString();

  static const defaultLimit = 256000;
  final int limit;
  final int? _output;
  int get replyTokens => modelReplyTokens(limit, _output, automatic: 8192);
  int get inputTokens => limit - replyTokens;

  static int estimate(String text) => estimateChatTokens(text);

  static int imageCost(ChatMessage message) =>
      1024 * chatImageParts(message).length;

  static int messageCost(ChatMessage message) {
    var cost = 8; // Message framing and role.
    if (message is HumanChatMessage) {
      // Count images as image inputs, never as the bytes of a base64 string.
      cost += imageCost(message);
    } else if (message is AIChatMessage) {
      for (final call in message.toolCalls) {
        final args = call.argumentsRaw.isNotEmpty
            ? call.argumentsRaw
            : jsonEncode(call.arguments);
        cost += 16 + estimate(call.id) + estimate(call.name) + estimate(args);
      }
    } else if (message is ToolChatMessage) {
      cost += estimate(message.toolCallId);
    }
    return cost + estimate(chatMessageDisplayContent(message));
  }

  static int toolCost(Iterable<ToolSpec> tools) => tools.fold(
      0,
      (cost, tool) =>
          cost +
          estimate(jsonEncode({
            'type': 'function',
            'function': {
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputJsonSchema,
              'strict': tool.strict,
            }
          })));

  /// Remove oldest complete turns before shortening any current tool result.
  /// System instructions, current question (including quotes) and call IDs
  /// stay intact. If those alone don't fit, fail before sending the request.
  List<ChatMessage> fit(List<ChatMessage> messages,
      {int tools = 0, int pinnedTokens = 0}) {
    final costs = messages.map(messageCost).toList(growable: false);
    var excess =
        tools + costs.fold<int>(0, (sum, cost) => sum + cost) - inputTokens;
    if (excess <= 0) return messages;

    final current = messages.lastIndexWhere((m) => m is HumanChatMessage);
    var start = 0;
    while (excess > 0 && start < current) {
      do {
        if (messages[start] is! SystemChatMessage) excess -= costs[start];
        start++;
      } while (start < current && messages[start] is! HumanChatMessage);
    }
    final result = [
      ...messages.take(start).whereType<SystemChatMessage>(),
      ...messages.skip(start),
    ];
    for (var i = 0; excess > 0 && i < result.length; i++) {
      final original = result[i];
      if (original is! ToolChatMessage) continue;
      const suffix = '\n[tool result truncated]';
      final oldCost = estimate(original.content);
      final available = math.max(0, oldCost - excess - estimate(suffix));
      var units = 0;
      var end = 0;
      for (final rune in original.content.runes) {
        units += chatRuneUnits(rune);
        if (units > available * 3) break;
        end += rune > 65535 ? 2 : 1;
      }
      final clipped = original.content.substring(0, end) + suffix;
      final saved = oldCost - estimate(clipped);
      if (saved <= 0) continue;
      result[i] =
          ChatMessage.tool(toolCallId: original.toolCallId, content: clipped);
      excess -= saved;
    }
    if (excess > 0) {
      if (current < 0) throw const AiContextTooLong();
      final images = imageCost(messages[current]);
      final text = costs[current] - images - 8;
      final pins = math.min(text, pinnedTokens);
      final parts = {
        AiContextPart.images: images,
        AiContextPart.pins: pins,
        AiContextPart.input: text - pins,
        AiContextPart.tools: inputTokens + excess - costs[current],
      };
      final largest =
          parts.entries.reduce((a, b) => a.value >= b.value ? a : b);
      throw AiContextTooLong(largest.key, largest.value);
    }
    return result;
  }
}
