import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/service/ai/context_window.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:crypto/crypto.dart';
import 'package:langchain_core/chat_models.dart';

/// Quoted text lives in the original human message, so it travels with the
/// transcript, survives edits, and is visible to the reader and compactor.
class ChatCitation {
  const ChatCitation(this.label, this.text);
  final String label, text;

  String get block => '> 【${label.replaceAll(RegExp(r'[\r\n]+'), ' ')}】\n'
      '> ${text.trim().replaceAll(RegExp(r'\r\n?'), '\n').replaceAll('\n', '\n> ')}';
  String get id => sha256.convert(utf8.encode(block)).toString();

  static String attach(String message, Iterable<ChatCitation> items) =>
      [for (final item in items) item.block, message].join('\n\n');

  static Iterable<ChatCitation> parse(String message) sync* {
    if (!message.startsWith('> 【')) return;
    for (final section in message.split('\n\n')) {
      final lines = section.split('\n');
      final title = lines.first;
      if (!title.startsWith('> 【') ||
          !title.endsWith('】') ||
          lines.length < 2 ||
          !lines.skip(1).every((e) => e.startsWith('> '))) break;
      yield ChatCitation(title.substring(3, title.length - 1),
          lines.skip(1).map((e) => e.substring(2)).join('\n'));
    }
  }

  /// Quoted text must not select a tool or change permissions.
  static String instruction(String message) {
    if (!message.startsWith('> 【')) return message;
    for (final c in parse(message)) {
      if (!message.startsWith('${c.block}\n\n')) break;
      message = message.substring(c.block.length + 2);
    }
    return message;
  }

  static String answer(AIChatMessage m) => parseReasoningContent(m.content)
      .answerTimeline
      .map((e) => e.text ?? '')
      .join('\n')
      .trim();
}

/// Only pin fingerprints are retained on-device. A removed message, an edit,
/// a different chat or a different branch can never supply its old contents.
class ChatPins {
  const ChatPins(this.session);
  final String? session;
  static const prefix = 'localChatPins.';
  String get _key => '$prefix$session';
  Set<String> get ids => session == null
      ? <String>{}
      : (Prefs().prefs.getStringList(_key) ?? const <String>[]).toSet();
  Future<bool> update(Set<String> values) => values.isEmpty
      ? Prefs().prefs.remove(_key)
      : Prefs().prefs.setStringList(_key, values.toList());

  List<ChatCitation> resolve(Iterable<ChatMessage> messages) {
    final remaining = ids;
    if (remaining.isEmpty) return const [];
    final found = <ChatCitation>[];
    for (final m in messages.whereType<HumanChatMessage>()) {
      if (remaining.isEmpty) break;
      for (final item in ChatCitation.parse(chatMessageDisplayContent(m))) {
        if (remaining.remove(item.id)) found.add(item);
      }
    }
    return found;
  }

  /// Keep an unchanged prompt prefix while the original turn is present.
  /// If compression or the hard window removes a turn, recover its selected
  /// text as a quote in the outgoing question only. Never persist that copy.
  List<ChatMessage> protect(List<ChatMessage> history,
      List<ChatMessage> prepared, AiContextWindow window, int overhead) {
    final pins = resolve(history);
    if (pins.isEmpty || prepared.isEmpty || prepared.last is! HumanChatMessage)
      return prepared;
    final missing = <String, ChatCitation>{};
    final pinnedIds = pins.map((item) => item.id).toSet();
    var result = prepared;
    while (true) {
      // Only quotes in the current request count towards the hard minimum.
      // Older pins may be recovered below after their turns are evicted.
      final pinnedTokens =
          ChatCitation.parse(chatMessageDisplayContent(result.last))
              .where((item) => pinnedIds.contains(item.id))
              .fold<int>(0,
                  (cost, item) => cost + AiContextWindow.estimate(item.block));
      final List<ChatMessage> fit;
      try {
        fit = window.fit(result, tools: overhead, pinnedTokens: pinnedTokens);
      } on AiContextTooLong catch (error) {
        // A picture alone can overflow before we even reattach older pins.
        // Include all mandatory quotes when identifying the largest expense.
        final allPins = pins.fold<int>(
            0, (cost, item) => cost + AiContextWindow.estimate(item.block));
        if (allPins > error.tokens) {
          throw AiContextTooLong(AiContextPart.pins, allPins);
        }
        rethrow;
      }
      final present = <String>{
        for (final message in fit.whereType<HumanChatMessage>())
          for (final item
              in ChatCitation.parse(chatMessageDisplayContent(message)))
            item.id
      };
      final before = missing.length;
      for (final item in pins) {
        if (!present.contains(item.id)) missing[item.id] = item;
      }
      if (before == missing.length) return result;
      final original = prepared.last as HumanChatMessage;
      final text = ChatCitation.attach(
          chatMessageDisplayContent(original), missing.values);
      final pictures = switch (original.content) {
        ChatMessageContentImage image => [image],
        ChatMessageContentMultiModal(:final parts) =>
          parts.whereType<ChatMessageContentImage>().toList(),
        _ => const <ChatMessageContentImage>[],
      };
      result = [
        ...prepared.take(prepared.length - 1),
        if (pictures.isEmpty)
          ChatMessage.humanText(text)
        else
          ChatMessage.human(ChatMessageContent.multiModal(
              [ChatMessageContent.text(text), ...pictures])),
      ];
    }
  }
}
