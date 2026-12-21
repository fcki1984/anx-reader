import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/service/ai/chat_measurement.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:langchain_core/chat_models.dart';

class ReasoningEnvelope {
  const ReasoningEnvelope({
    required this.reasoningContent,
    required this.answerContent,
  });

  final String reasoningContent;
  final String answerContent;
}

class ParsedReasoning {
  const ParsedReasoning({
    required this.timeline,
    this.followUpSuggestions = const [],
  });

  final List<ParsedReasoningEntry> timeline;
  final List<String> followUpSuggestions;

  List<ParsedReasoningEntry> get reasoningTimeline => timeline
      .where((entry) => entry.section == ParsedReasoningSection.reasoning)
      .toList(growable: false);

  List<ParsedReasoningEntry> get answerTimeline => timeline
      .where((entry) => entry.section == ParsedReasoningSection.answer)
      .toList(growable: false);

  bool get hasReplies =>
      timeline.any((entry) => entry.type == ParsedReasoningEntryType.reply);

  bool get hasToolSteps =>
      timeline.any((entry) => entry.type == ParsedReasoningEntryType.tool);

  List<ParsedToolStep> get toolSteps => timeline
      .where((entry) => entry.type == ParsedReasoningEntryType.tool)
      .map((entry) => entry.toolStep!)
      .toList(growable: false);
}

enum ParsedReasoningEntryType { reply, tool }

enum ParsedReasoningSection { reasoning, answer }

class ParsedReasoningEntry {
  const ParsedReasoningEntry.reply(this.text, {required this.section})
      : toolStep = null,
        type = ParsedReasoningEntryType.reply;

  const ParsedReasoningEntry.tool(this.toolStep, {required this.section})
      : text = null,
        type = ParsedReasoningEntryType.tool;

  final String? text;
  final ParsedToolStep? toolStep;
  final ParsedReasoningEntryType type;
  final ParsedReasoningSection section;
}

class ParsedToolStep {
  const ParsedToolStep({
    required this.name,
    required this.status,
    this.input,
    this.output,
    this.error,
  });

  final String name;
  final String status;
  final String? input;
  final String? output;
  final String? error;
}

ParsedReasoning parseReasoningContent(String content) {
  final timeline = <ParsedReasoningEntry>[];
  final thinkRegex = RegExp(r'<think>([\s\S]*?)<\/think>');
  var remaining = content;

  final matches = thinkRegex.allMatches(content).toList(growable: false);
  if (matches.isNotEmpty) {
    for (final match in matches) {
      final inner = match.group(1);
      if (inner != null && inner.isNotEmpty) {
        _parseTimeline(
          inner,
          timeline,
          section: ParsedReasoningSection.reasoning,
        );
      }
    }
    remaining = content.replaceAll(thinkRegex, '');
  }

  if (remaining.isNotEmpty) {
    _parseTimeline(
      remaining,
      timeline,
      section: ParsedReasoningSection.answer,
    );
  }

  // Extract optional trailing `<followups>...</followups>` suggestions from
  // answer reply entries while stripping incomplete trailing tags mid-stream.
  final followUps = <String>[];
  final cleanedTimeline = <ParsedReasoningEntry>[];
  for (final entry in timeline) {
    if (entry.type == ParsedReasoningEntryType.reply &&
        entry.section == ParsedReasoningSection.answer &&
        entry.text != null) {
      final extracted = extractFollowUpSuggestions(entry.text!);
      if (extracted.suggestions.isNotEmpty) {
        followUps.addAll(extracted.suggestions);
      }
      if (extracted.cleanedContent.isNotEmpty) {
        cleanedTimeline.add(
          ParsedReasoningEntry.reply(
            extracted.cleanedContent,
            section: entry.section,
          ),
        );
      }
    } else {
      cleanedTimeline.add(entry);
    }
  }

  return ParsedReasoning(
    timeline: cleanedTimeline,
    followUpSuggestions: followUps.take(4).toList(growable: false),
  );
}

/// Parses optional `<followups>...</followups>` blocks from an AI reply,
/// returning clean prose without raw XML tags plus up to 4 deduplicated
/// follow-up reading questions. Also strips incomplete opening `<followups`
/// fragments so users never see raw tags flicker during token streaming.
({String cleanedContent, List<String> suggestions}) extractFollowUpSuggestions(
  String rawText,
) {
  if (!rawText.contains('<followup')) {
    return (cleanedContent: rawText, suggestions: const []);
  }

  final suggestions = <String>[];
  final seen = <String>{};

  void addCandidate(String raw) {
    var cleaned = raw.trim();
    cleaned = cleaned.replaceFirst(RegExp(r'^[-*•\d.)\s]+'), '').trim();
    if (cleaned.startsWith('"') &&
        cleaned.endsWith('"') &&
        cleaned.length > 2) {
      cleaned = cleaned.substring(1, cleaned.length - 1).trim();
    }
    if (cleaned.length >= 2 && cleaned.length <= 120 && seen.add(cleaned)) {
      suggestions.add(cleaned);
    }
  }

  final completeRegex = RegExp(
    r'<followups?>([\s\S]*?)<\/followups?>',
    caseSensitive: false,
  );
  var working = rawText.replaceAllMapped(completeRegex, (match) {
    final inner = (match.group(1) ?? '').trim();
    if (inner.startsWith('[')) {
      try {
        final decoded = jsonDecode(inner);
        if (decoded is List) {
          for (final item in decoded) {
            addCandidate(item.toString());
          }
          return '';
        }
      } catch (_) {}
    }
    for (final line in inner.split(RegExp(r'\r?\n'))) {
      if (line.trim().isNotEmpty) {
        addCandidate(line);
      }
    }
    return '';
  });

  // Hide partial trailing `<followups...` while streaming.
  final partialIndex = working.toLowerCase().lastIndexOf('<followup');
  if (partialIndex >= 0) {
    working = working.substring(0, partialIndex);
  }

  return (
    cleanedContent: working.trimRight(),
    suggestions: suggestions.take(4).toList(growable: false),
  );
}

ReasoningEnvelope splitReasoningEnvelope(String content) {
  final thinkRegex = RegExp(r'<think>([\s\S]*?)<\/think>');
  final matches = thinkRegex.allMatches(content).toList(growable: false);
  if (matches.isEmpty) {
    return ReasoningEnvelope(reasoningContent: '', answerContent: content);
  }

  final reasoning = matches
      .map((match) => match.group(1) ?? '')
      .where((part) => part.isNotEmpty)
      .join('\n');
  var answer = content.replaceAll(thinkRegex, '');
  answer = answer.replaceFirst(RegExp(r'^\r?\n'), '');

  return ReasoningEnvelope(
    reasoningContent: reasoning,
    answerContent: answer,
  );
}

String composeReasoningEnvelope({
  required String answerContent,
  required String reasoningContent,
}) {
  if (reasoningContent.isEmpty) {
    return answerContent;
  }
  if (answerContent.isEmpty) {
    return '<think>$reasoningContent</think>';
  }
  return '<think>$reasoningContent</think>\n$answerContent';
}

// Sync v2 writes a separate text part in place of each withheld image.
// Keep compatibility with existing snapshots, including image-only turns.
const chatImagePlaceholder = '[Image attachment kept on origin device]';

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

Map<String, String> _parseAttributes(String raw) {
  final attrs = <String, String>{};
  final attrRegex = RegExp(r"(\w+)='([^']*)'");
  for (final match in attrRegex.allMatches(raw)) {
    attrs[match.group(1)!] = match.group(2)!;
  }
  return attrs;
}

String? _decodeAttrValue(Map<String, String> attrs, String key) {
  final direct = attrs[key];
  if (direct != null) {
    return _unescapeAttr(direct);
  }
  final encoded = attrs['${key}_b64'];
  if (encoded != null) {
    try {
      return utf8.decode(base64Decode(_unescapeAttr(encoded)));
    } on FormatException {
      // A broken tool receipt in a restored chat must not hide the rest.
      return null;
    }
  }
  return null;
}

String _unescapeAttr(String value) {
  try {
    return Uri.decodeComponent(value);
  } on ArgumentError {
    return '';
  } on FormatException {
    return '';
  }
}

void _parseTimeline(
  String source,
  List<ParsedReasoningEntry> timeline, {
  required ParsedReasoningSection section,
}) {
  if (source.isEmpty) {
    return;
  }

  final tagRegex = RegExp(r'<(tool-step|reply|think-block)\s+([^/>]+?)\s*/>');
  var currentIndex = 0;
  var buffer = StringBuffer();

  void flushBuffer() {
    final chunk = buffer.toString();
    buffer = StringBuffer();
    if (chunk.isEmpty) {
      return;
    }
    timeline.add(ParsedReasoningEntry.reply(chunk, section: section));
  }

  for (final match in tagRegex.allMatches(source)) {
    final preceding = source.substring(currentIndex, match.start);
    if (preceding.isNotEmpty) {
      buffer.write(preceding);
    }

    final tagName = match.group(1)!;
    final attrs = _parseAttributes(match.group(2)!);

    if (tagName == 'tool-step') {
      flushBuffer();
      timeline.add(
        ParsedReasoningEntry.tool(
          ParsedToolStep(
            name: _unescapeAttr(attrs['name'] ?? ''),
            status: (attrs['status'] ?? 'pending').toLowerCase(),
            input: _decodeAttrValue(attrs, 'input'),
            output: _decodeAttrValue(attrs, 'output'),
            error: _decodeAttrValue(attrs, 'error'),
          ),
          section: section,
        ),
      );
    } else {
      final decoded = _decodeAttrValue(attrs, 'text');
      final text = decoded ?? _unescapeAttr(attrs['text'] ?? '');
      if (text.isNotEmpty) {
        flushBuffer();
        timeline.add(
          ParsedReasoningEntry.reply(
            text,
            section: tagName == 'think-block'
                ? ParsedReasoningSection.reasoning
                : section,
          ),
        );
      }
    }

    currentIndex = match.end;
  }

  final trailing = source.substring(currentIndex);
  if (trailing.isNotEmpty) {
    buffer.write(trailing);
  }
  flushBuffer();
}

/// Previous tool calls and private reasoning are not reusable instructions.
/// Keep only the answer the reader saw, including interactive Markdown.
String chatAnswerForContext(String content) {
  if (!content.contains('<')) return content;
  return parseReasoningContent(content)
      .answerTimeline
      .map((entry) => entry.text)
      .whereType<String>()
      .join('\n\n')
      .trim();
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
