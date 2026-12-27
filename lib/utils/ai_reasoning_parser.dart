import 'package:anx_sync_core/chat_transcript.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:langchain_core/chat_models.dart';

export 'package:anx_sync_core/chat_transcript.dart';

bool hasMissingChatImage(HumanChatMessage message, List<Uint8List> images) {
  bool missing(ChatMessageContent part) =>
      part is ChatMessageContentText && part.text == chatImagePlaceholder;
  return switch (message.content) {
    ChatMessageContentMultiModal(:final parts) => parts.any(missing) ||
        parts.whereType<ChatMessageContentImage>().length != images.length,
    ChatMessageContentImage() => images.isEmpty,
    final ChatMessageContentText text => missing(text),
  };
}

String chatMessageDisplayContent(ChatMessage message,
    {bool hideImagePlaceholder = false}) {
  if (message is AIChatMessage && message.reasoningContent.isNotEmpty) {
    return composeReasoningEnvelope(
      answerContent: message.content,
      reasoningContent: message.reasoningContent,
    );
  }
  if (message is HumanChatMessage) {
    return switch (message.content) {
      final ChatMessageContentText t =>
        hideImagePlaceholder && t.text == chatImagePlaceholder ? '' : t.text,
      ChatMessageContentImage() => '',
      final ChatMessageContentMultiModal mm => mm.parts
          .whereType<ChatMessageContentText>()
          .map((part) => part.text)
          .where((text) =>
              text.isNotEmpty &&
              (!hideImagePlaceholder || text != chatImagePlaceholder))
          .join('\n'),
    };
  }
  return message.contentAsString;
}

/// Returns true if [message] contains at least one image part (inline base64,
/// URL, or external `anx-img-cache://` reference).
bool hasChatMessageImages(ChatMessage message) {
  if (message is! HumanChatMessage) return false;
  return switch (message.content) {
    ChatMessageContentImage() => true,
    final ChatMessageContentMultiModal mm =>
      mm.parts.any((part) => part is ChatMessageContentImage),
    ChatMessageContentText() => false,
  };
}

List<ChatMessageContentImage> chatImageParts(ChatMessage message) {
  if (message is! HumanChatMessage) return const [];
  return switch (message.content) {
    final ChatMessageContentImage img => [img],
    final ChatMessageContentMultiModal mm =>
      mm.parts.whereType<ChatMessageContentImage>().toList(growable: false),
    ChatMessageContentText() => const <ChatMessageContentImage>[],
  };
}

/// Extracts decoded raw image bytes from any inline base64
/// [ChatMessageContentImage] parts inside a [HumanChatMessage] without throwing
/// on URL or external cache-reference payloads.
List<Uint8List> extractChatMessageImageBytes(ChatMessage message) {
  ChatMeasurement.record?.call('extract');
  final imageParts = chatImageParts(message);
  final result = <Uint8List>[];
  for (final img in imageParts) {
    final raw = img.data.trim();
    if (raw.isEmpty ||
        raw.startsWith('http') ||
        raw.startsWith('anx-img-cache://')) {
      continue;
    }
    try {
      final normalized = raw.contains(',') && raw.startsWith('data:')
          ? raw.split(',').last
          : raw;
      final timer = ChatMeasurement.start();
      final decoded = base64Decode(normalized);
      ChatMeasurement.record?.call('bubbleBase64',
          micros: timer?.elapsedMicroseconds, bytes: decoded.length);
      if (decoded.isNotEmpty) result.add(decoded);
    } catch (_) {}
  }
  return result;
}

AIChatMessage assistantMessageFromDisplayContent(
  String content, {
  List<AIChatMessageToolCall> toolCalls = const [],
}) {
  final envelope = splitReasoningEnvelope(content);
  return AIChatMessage(
    content: envelope.answerContent,
    reasoningContent: envelope.reasoningContent,
    toolCalls: toolCalls,
  );
}

String reasoningContentToPlainText(String content) {
  final parsed = parseReasoningContent(content);
  if (parsed.timeline.isEmpty) {
    return content;
  }

  final sections = <String>[];

  for (final entry in parsed.timeline) {
    switch (entry.type) {
      case ParsedReasoningEntryType.reply:
        final text = entry.text;
        if (text != null && text.isNotEmpty) {
          sections.add(text);
        }
        break;
      case ParsedReasoningEntryType.tool:
        final step = entry.toolStep;
        if (step != null) {
          final toolName = AiToolRegistry.displayNameForId(step.name);
          if (step.name == 'render_visualization') {
            final title = visualizationTitle(step);
            sections.add(title ?? '[Tool $toolName ${step.status}]');
            break;
          }
          final lines = <String>['[Tool $toolName ${step.status}]'];
          final output = step.output?.trim();
          if (output != null && output.isNotEmpty) {
            lines.add(output);
          }
          final error = step.error?.trim();
          if (error != null && error.isNotEmpty) {
            lines.add('Error: $error');
          }
          final input = step.input?.trim();
          if (input != null && input.isNotEmpty) {
            lines.add('Input: $input');
          }
          final section = lines.join('\n').trim();
          if (section.isNotEmpty) {
            sections.add(section);
          }
        }
        break;
    }
  }

  final result = sections.join('\n\n').trim();
  return result.isEmpty ? content : result;
}

String? visualizationTitle(ParsedToolStep step) {
  try {
    if (jsonDecode(step.input ?? '') case {'title': String title}) {
      if (title.length <= 160) return title;
    }
  } on FormatException {
    return null;
  }
  return null;
}
