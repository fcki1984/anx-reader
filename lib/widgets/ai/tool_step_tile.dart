import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/ai_tool_registry.dart';
import 'package:anx_reader/service/ai/tools/tavily_search_tool.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/search_step_tile.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/tool_tile_base.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/notes_coverage.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

String? toolResultSubtitle(ParsedToolStep step, L10n l) {
  if (step.name == 'notes_search') return notesCoverage(step, l);
  if (step.status != 'success' || step.output == null) return null;
  if (!const {
    'chapter_rule',
    'cleanup_rule',
    'personal_memory',
    'companion_catalog',
    'manage_chats',
    'current_reading_metadata',
    'read_chapter',
    'reading_history'
  }.contains(step.name)) return null;
  try {
    final envelope = jsonDecode(step.output!);
    if (envelope is! Map ||
        envelope['name'] != step.name ||
        envelope['status'] != 'ok' ||
        envelope['data'] is! Map) return null;
    final data = envelope['data'] as Map;
    if (step.name == 'reading_history')
      return l.aiToolReadingHistoryDescription;
    if (step.name == 'current_reading_metadata') {
      if (data['book'] case {'title': String title, 'id': int id})
        return '$title (#$id)';
    }
    if (step.name == 'read_chapter') {
      return [data['title'], data['href']].whereType<String>().join(' · ');
    }
    if (data['cancelled'] == true ||
        data['applied'] == false ||
        data['applied'] == 0) {
      return l.toolNotApplied;
    }
    if (data['applied'] == true ||
        (data['applied'] is int && data['applied'] > 0) ||
        const {'create', 'update', 'delete', 'apply'}
            .contains(data['action'])) {
      return l.toolApplied;
    }
  } on FormatException {
    return null;
  }
  return null;
}

class ToolStepTile extends StatefulWidget {
  const ToolStepTile({
    super.key,
    required this.step,
  });

  final ParsedToolStep step;

  @override
  State<ToolStepTile> createState() => _ToolStepTileState();
}

class _ToolStepTileState extends State<ToolStepTile> {
  @override
  Widget build(BuildContext context) {
    if (widget.step.name == TavilySearchTool.id ||
        widget.step.name == 'book_content_search') {
      return SearchStepTile(step: widget.step);
    }
    final statusColor =
        ToolTileBase.statusColorFor(context, widget.step.status);
    final toolName = AiToolRegistry.displayNameForId(
      widget.step.name,
      l10n: L10n.of(context),
    );

    return ToolTileBase(
      title: toolName,
      subtitle: toolResultSubtitle(widget.step, L10n.of(context)),
      leadingIcon: Icons.build,
      statusColor: statusColor,
      contentBuilder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.step.input != null)
            _ExpandableField(
              label: 'Input',
              value: widget.step.input!,
            ),
          if (widget.step.output != null && widget.step.name != 'notes_search')
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _ExpandableField(
                label: 'Output',
                value: widget.step.output!,
              ),
            ),
          if (widget.step.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: _ExpandableField(
                label: 'Error',
                value: widget.step.error!,
              ),
            ),
        ],
      ),
    );
  }
}

class _ExpandableField extends StatelessWidget {
  const _ExpandableField({
    required this.label,
    required this.value,
  });

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(child: Text(label, style: theme.textTheme.labelMedium)),
            IconButton(
              tooltip: 'Copy',
              icon: const Icon(Icons.copy, size: 12),
              onPressed: () => Clipboard.setData(ClipboardData(text: value)),
            ),
          ],
        ),
        FilledContainer(
          color: theme.colorScheme.primaryContainer,
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          radius: 6,
          child: Container(
            constraints: const BoxConstraints(maxHeight: 200),
            child: SelectableText(
              value,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        ),
      ],
    );
  }
}
