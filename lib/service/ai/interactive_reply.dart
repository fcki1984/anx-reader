/// The reply itself remains usable Markdown for copy, history and older clients.
const String interactiveReplyPrompt = r'''
Use ordinary Markdown by default. When useful, mix prose with any of these fenced lists. Use the reader's language, an optional # title and one plain-text item per line. Only cite actual source numbers supplied for this answer, e.g. [1]. No HTML, scripts or JSON.
For selecting items to put in the next question:
```pick
# Choose topics
- Topic A
- Topic B
```
For comparing evidence (each line needs a citation):
```compare
- Passage: claim [1]
- My note: interpretation [2]
```
For an expandable mind map (two spaces per child level):
```mindmap
# Central idea
- Branch
  - Detail [1]
```
For flashcards or a quiz (question => answer):
```cards
- Question? => Answer [1]
```
These are local display formats. Do not call a tool to render them or claim that a selection was sent or saved.
''';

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
final _citation = RegExp(r'\[([1-9]\d{0,5})\](?!\()');

Iterable<int> replyCitationNumbers(String text) =>
    _citation.allMatches(text).map((match) => int.parse(match[1]!)).toSet();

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
    if (numbers.length > 8 ||
        (kind == ReplyBlockKind.compare && numbers.isEmpty)) {
      return null;
    }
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
