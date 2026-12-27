import 'dart:convert';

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

/// Keep multi-word tags intact and use the reader's first spelling for display.
List<String> normalizeChatTags(Iterable<String> values) {
  final tags = <String, String>{};
  for (final value in values) {
    for (final part in value.split(RegExp(r'[,，、;；\n]'))) {
      final tag = part
          .trim()
          .replaceFirst(RegExp(r'^[#＃]+'), '')
          .trim()
          .replaceAll(RegExp(r'\s+'), ' ');
      if (tag.isNotEmpty) tags.putIfAbsent(tag.toLowerCase(), () => tag);
    }
  }
  return tags.values.toList(growable: false);
}

/// Only send the path to the selected leaf. Keep other paths on disk.
List<int> activePath(int length, Map<int, int> parents, {int? tip}) {
  final path = <int>[];
  for (int i = tip ?? length - 1; i >= 0;) {
    if (i >= length) throw const FormatException('Unknown message');
    path.add(i);
    final parent = parents[i] ?? i - 1;
    if (parent >= i || parent < -1) throw const FormatException('Bad branch');
    i = parent;
  }
  return path.reversed.toList();
}

int chatRuneUnits(int rune) => rune < 128 ? 1 : (rune > 65535 ? 6 : 3);

int estimateChatTokens(String text) {
  var units = 0;
  for (final rune in text.runes) {
    units += chatRuneUnits(rune);
  }
  return (units + 2) ~/ 3;
}
