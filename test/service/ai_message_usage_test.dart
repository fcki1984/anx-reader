import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langchain_core/chat_models.dart';

void main() {
  test(
      'usage is retained by assistant message index and absent values stay null',
      () {
    final entry = AiChatHistoryEntry(
      id: 'session',
      serviceId: 'provider',
      model: 'model',
      createdAt: 1,
      updatedAt: 2,
      completed: true,
      messages: [ChatMessage.humanText('Question'), ChatMessage.ai('Answer')],
      usage: const {1: AiMessageUsage(inputTokens: 12, outputTokens: 5)},
    );

    final restored = AiChatHistoryEntry.fromJson(entry.toJson());
    expect(restored.usageForMessage(0), isNull);
    expect(restored.usageForMessage(1)?.inputTokens, 12);
    expect(restored.usageForMessage(1)?.outputTokens, 5);
    expect(restored.usageForMessage(1)?.cacheReadTokens, isNull);
  });
}
