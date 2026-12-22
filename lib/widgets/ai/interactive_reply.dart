import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_study_card.dart';
import 'package:anx_reader/service/ai/interactive_reply.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/mindmap_step_tile.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/study_cards_step_tile.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:flutter/material.dart';

/// Only [citationNumbers] from the current answer can open a source. The model
/// supplies labels, never an action, location, or message to send automatically.
class InteractiveReply extends StatelessWidget {
  const InteractiveReply({
    super.key,
    required this.data,
    required this.fontSize,
    this.isStreaming = false,
    this.onPick,
    this.onCite,
    this.citationNumbers = const {},
  });

  final String data;
  final double fontSize;
  final bool isStreaming;
  final ValueChanged<String>? onPick;
  final ValueChanged<int>? onCite;
  final Set<int> citationNumbers;

  @override
  Widget build(BuildContext context) {
    final parts = parseInteractiveReply(data, isStreaming: isStreaming);
    if (parts.length == 1 && parts.first.kind == ReplyBlockKind.markdown) {
      return StyledMarkdown(
          data: data, fontSize: fontSize, allowRemoteImages: false);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, block) in parts.indexed) ...[
          if (index > 0) const SizedBox(height: 10),
          switch (block.kind) {
            ReplyBlockKind.markdown => StyledMarkdown(
                data: block.body, fontSize: fontSize, allowRemoteImages: false),
            ReplyBlockKind.text =>
              SelectableText(block.body, style: TextStyle(fontSize: fontSize)),
            _ => _ListBlock(
                key: ValueKey((index, block.kind, block.body)),
                block: block,
                reply: this,
              ),
          },
        ],
      ],
    );
  }
}

class _ListBlock extends StatefulWidget {
  const _ListBlock({super.key, required this.block, required this.reply});

  final ReplyBlock block;
  final InteractiveReply reply;

  @override
  State<_ListBlock> createState() => _ListBlockState();
}

class _ListBlockState extends State<_ListBlock> {
  final _selected = <int>{};
  final _collapsed = <int>{};

  List<ReplyItem> get items => widget.block.items;
  InteractiveReply get reply => widget.reply;

  Widget _sources(String text) => _sourceLinks(replyCitationNumbers(text));

  Widget _sourceLinks(Set<int> numbers) {
    if (numbers.isEmpty) {
      return widget.block.kind == ReplyBlockKind.compare
          ? Text(L10n.of(context).aiReplyUncited,
              style: Theme.of(context).textTheme.bodySmall)
          : const SizedBox.shrink();
    }
    return Wrap(
      spacing: 6,
      children: [
        for (final number in numbers)
          if (reply.citationNumbers.contains(number) && reply.onCite != null)
            TextButton.icon(
              onPressed: () => reply.onCite!(number),
              icon: const Icon(Icons.menu_book_outlined, size: 16),
              label: Text('[$number]'),
            )
          else
            Text('[$number] ${L10n.of(context).aiReplySourceMissing}',
                style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }

  Widget _label(String text, {Set<int>? citations}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: TextStyle(fontSize: reply.fontSize)),
          _sourceLinks(citations ?? replyCitationNumbers(text)),
        ],
      );

  Widget _comparison(String text) {
    final numbers = replyCitationNumbers(text);
    final number = numbers.length == 1 ? numbers.single : null;
    return InkWell(
      onTap: number != null &&
              reply.citationNumbers.contains(number) &&
              reply.onCite != null
          ? () => reply.onCite!(number)
          : null,
      child: _label(text, citations: numbers),
    );
  }

  void _toggle(Set<int> indices, int index) => setState(() {
        if (!indices.add(index)) indices.remove(index);
      });

  Iterable<Widget> _choices() sync* {
    final onPick = reply.onPick;
    for (final (i, item) in items.indexed) {
      yield InkWell(
        onTap: onPick == null ? null : () => _toggle(_selected, i),
        child: Row(children: [
          Checkbox(
              value: _selected.contains(i),
              onChanged: onPick == null ? null : (_) => _toggle(_selected, i)),
          Expanded(child: _label(item.label)),
        ]),
      );
    }
    yield Align(
      alignment: AlignmentDirectional.centerEnd,
      child: FilledButton.tonalIcon(
        onPressed: onPick == null || _selected.isEmpty
            ? null
            : () {
                final chosen = [
                  for (final (i, item) in items.indexed)
                    if (_selected.contains(i)) item.label,
                ];
                onPick(chosen.join('\n'));
              },
        icon: const Icon(Icons.add_comment_outlined, size: 18),
        label: Text(L10n.of(context).aiReplyPick),
      ),
    );
  }

  Iterable<Widget> _mindmap(String title) sync* {
    final root = MindmapNodeData(id: 'root', label: title, children: []);
    final path = [root];
    int? collapsedDepth;
    for (final (i, item) in items.indexed) {
      // Keep every descendant in the exported outline and full graph.
      path.length = item.depth + 1;
      final node = MindmapNodeData(id: '$i', label: item.label, children: []);
      path.last.children.add(node);
      path.add(node);
      if (collapsedDepth != null && item.depth > collapsedDepth) continue;
      final branch = i + 1 < items.length && items[i + 1].depth > item.depth;
      final closed = _collapsed.contains(i);
      collapsedDepth = closed ? item.depth : null;
      yield Padding(
        padding: EdgeInsetsDirectional.only(start: 12.0 * item.depth),
        child: InkWell(
          onTap: branch ? () => _toggle(_collapsed, i) : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(children: [
              SizedBox(
                  width: 28,
                  child: Icon(
                      branch
                          ? (closed ? Icons.chevron_right : Icons.expand_more)
                          : Icons.circle,
                      size: branch ? 22 : 6,
                      color: Theme.of(context).colorScheme.primary)),
              Expanded(child: _label(item.label)),
            ]),
          ),
        ),
      );
    }
    yield MindmapActions(
        payload: MindmapPayload(
      title: title,
      root: root,
      outline:
          items.map((item) => '${'  ' * item.depth}- ${item.label}').join('\n'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    final kind = widget.block.kind;
    final title = widget.block.title ??
        switch (kind) {
          ReplyBlockKind.pick => l10n.aiReplySelection,
          ReplyBlockKind.compare => l10n.aiReplyCompare,
          ReplyBlockKind.mindmap => l10n.mindmapDefaultTitle,
          ReplyBlockKind.cards => l10n.aiToolStudyCardsName,
          _ => throw StateError('Expected a list'),
        };
    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title,
                style: theme.textTheme.titleSmall?.copyWith(
                    fontSize: reply.fontSize, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            if (kind == ReplyBlockKind.pick) ..._choices(),
            if (kind == ReplyBlockKind.compare)
              for (final (i, item) in items.indexed) ...[
                if (i > 0) const Divider(),
                _comparison(item.label),
              ],
            if (kind == ReplyBlockKind.mindmap) ..._mindmap(title),
            if (kind == ReplyBlockKind.cards)
              StudyCardDeck(
                deck: AiStudyDeck(title: title, cards: [
                  for (final item in items)
                    AiStudyCard(question: item.label, answer: item.answer!),
                ]),
                sources: _sources,
                fontSize: reply.fontSize,
              ),
          ],
        ),
      ),
    );
  }
}
