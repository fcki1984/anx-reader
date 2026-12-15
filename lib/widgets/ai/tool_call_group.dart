import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:flutter/material.dart';

/// Interactive results and proposals stay visible in the conversation.
bool collapsibleTool(ParsedToolStep step) => !const {
      'create_book_note',
      'bookshelf_organize',
      'apply_book_tags',
      'study_cards',
      'mindmap_draw'
    }.contains(step.name);

class ToolCallGroup extends StatelessWidget {
  const ToolCallGroup(
      {super.key, required this.steps, required this.buildTile});
  final List<ParsedToolStep> steps;
  final Widget Function(ParsedToolStep) buildTile;
  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    final failed = steps.any((s) => s.status == 'failed');
    final pending = steps.any((s) => s.status == 'pending');
    final shape =
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(12));
    return ExpansionTile(
        shape: shape,
        collapsedShape: shape,
        tilePadding: const EdgeInsets.symmetric(horizontal: 10),
        childrenPadding: const EdgeInsets.symmetric(horizontal: 6),
        collapsedBackgroundColor: colors.surfaceContainerHigh,
        backgroundColor: colors.surfaceContainerHigh,
        leading: Icon(
            failed
                ? Icons.error_outline
                : pending
                    ? Icons.pending_outlined
                    : Icons.account_tree_outlined,
            color: failed ? colors.error : colors.primary,
            size: 19),
        title: Text(l.aiCallsGrouped(steps.length),
            style: Theme.of(context).textTheme.labelLarge),
        subtitle: failed
            ? Text(l.aiCallsFailed, style: TextStyle(color: colors.error))
            : null,
        children: [
          for (final step in steps)
            Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: buildTile(step))
        ]);
  }
}
