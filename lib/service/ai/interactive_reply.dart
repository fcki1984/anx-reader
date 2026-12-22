enum ReplyBlockKind { markdown, text, pick, compare, mindmap, cards }

class ReplyItem {
  const ReplyItem(this.label, {this.depth = 0, this.answer});

  final String label;
  final int depth;
  final String? answer;
}

class ReplyBlock {
  const ReplyBlock(this.kind, this.body, {this.title, this.items = const []});

  final ReplyBlockKind kind;
  final String body;
  final String? title;
  final List<ReplyItem> items;
}

final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
final _listItem = RegExp(r'^( *)- +(.+)$');
final _citation = RegExp(
  r'(?<![!\\])\[\s*(?:(sources?|来源|來源|出处|出處)(?:\s*[:：]\s*|\s+))?'
  r'([1-9][^\[\]\n]*)\](?!\(|:)',
  caseSensitive: false,
);
final _citationTitle = RegExp(r'[（(][^()（）]{1,128}[）)]');
final _citationList = RegExp(r'^[1-9]\d{0,5}(?:\s*[,，、]\s*[1-9]\d{0,5})*$');
final _citationSeparator = RegExp(r'\s*[,，、]\s*');
final _inlineCode = RegExp(r'(`+)[^`]*?\1');

/// Grouped citations are common in prose. Do not treat Markdown links,
/// examples or code as proof a passage was cited.
Set<int> replyCitationNumbers(String text) {
  final numbers = <int>{};
  if (!text.contains('[')) return numbers;
  String? fence;
  var interactive = false;
  for (final line in text.split('\n')) {
    final marker = _fence.firstMatch(line);
    if (fence != null) {
      if (marker != null &&
          marker[1]!.startsWith(fence) &&
          marker[2]!.trim().isEmpty) {
        fence = null;
        continue;
      }
      if (!interactive) continue;
    } else if (marker != null) {
      fence = marker[1]!;
      interactive = fence == '```' &&
          const {'pick', 'compare', 'mindmap', 'cards'}
              .contains(marker[2]!.trim());
      continue;
    }
    for (final match
        in _citation.allMatches(line.replaceAll(_inlineCode, ' '))) {
      // Some models append chapter titles, which may contain commas or
      // numbers. Only accept those with an explicit source label.
      final body = match[2]!;
      final ids =
          (match[1] == null ? body : body.replaceAll(_citationTitle, ' '))
              .trim();
      if (_citationList.hasMatch(ids)) {
        numbers.addAll(ids.split(_citationSeparator).map(int.parse));
      }
    }
  }
  return numbers;
}

/// Skip ordinary fenced code as a unit, including examples inside longer fences.
/// Malformed blocks remain readable, and never yield a partial set of actions.
List<ReplyBlock> parseInteractiveReply(String data,
    {bool isStreaming = false}) {
  if (!data.contains('```')) return [ReplyBlock(ReplyBlockKind.markdown, data)];
  final lines = data.replaceAll('\r\n', '\n').split('\n');
  final blocks = <ReplyBlock>[];
  var start = 0;
  void markdownUntil(int end) {
    if (end <= start) return;
    final text = lines.sublist(start, end).join('\n');
    if (text.trim().isNotEmpty) {
      blocks.add(ReplyBlock(ReplyBlockKind.markdown, text));
    }
  }

  for (var i = 0; i < lines.length; i++) {
    final opening = _fence.firstMatch(lines[i]);
    if (opening == null) continue;
    final marker = opening[1]!;
    final kind = marker == '```'
        ? switch (opening[2]!.trim()) {
            'pick' => ReplyBlockKind.pick,
            'compare' => ReplyBlockKind.compare,
            'mindmap' => ReplyBlockKind.mindmap,
            'cards' => ReplyBlockKind.cards,
            _ => null,
          }
        : null;
    final begin = i;
    for (i++; i < lines.length; i++) {
      final close = _fence.firstMatch(lines[i]);
      if (close != null &&
          close[1]!.startsWith(marker) &&
          close[2]!.trim().isEmpty) {
        break;
      }
    }
    if (kind == null) continue;
    markdownUntil(begin);
    final body = lines.sublist(begin + 1, i).join('\n');
    final parsed =
        isStreaming || i == lines.length ? null : _parseList(kind, body);
    if (parsed != null) {
      blocks.add(parsed);
    } else if (body.trim().isNotEmpty) {
      blocks.add(ReplyBlock(ReplyBlockKind.text, body));
    }
    start = i + 1;
  }
  markdownUntil(lines.length);
  return blocks.isEmpty ? [ReplyBlock(ReplyBlockKind.text, data)] : blocks;
}

ReplyBlock? _parseList(ReplyBlockKind kind, String body) {
  // Limit work from model-generated input, especially graph layout and chips.
  if (body.length > 32768) return null;
  final items = <ReplyItem>[];
  String? title;
  for (final raw in body.split('\n')) {
    final line = raw.trimRight();
    if (line.isEmpty) continue;
    if (items.isEmpty && title == null && line.startsWith('# ')) {
      title = line.substring(2).trim();
      continue;
    }
    final item = _listItem.firstMatch(line);
    if (item == null || items.length >= 64) return null;
    final indent = item[1]!.length;
    final depth = indent ~/ 2;
    if (indent.isOdd ||
        depth > 6 ||
        depth > (items.isEmpty ? 0 : items.last.depth + 1) ||
        (depth > 0 && kind != ReplyBlockKind.mindmap)) {
      return null;
    }
    final label = item[2]!.trim();
    final numbers = replyCitationNumbers(label);
    // A missing citation applies to this row, not to the entire comparison.
    if (numbers.length > 8) return null;
    if (kind == ReplyBlockKind.cards) {
      final split = label.indexOf('=>');
      if (split < 1) return null;
      final question = label.substring(0, split).trim();
      final answer = label.substring(split + 2).trim();
      if (question.isEmpty || answer.isEmpty) return null;
      items.add(ReplyItem(question, answer: answer));
    } else {
      items.add(ReplyItem(label, depth: depth));
    }
  }
  return items.isEmpty
      ? null
      : ReplyBlock(kind, body, title: title, items: items);
}
