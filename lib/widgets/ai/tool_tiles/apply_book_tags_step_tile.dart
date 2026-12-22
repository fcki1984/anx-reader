import 'dart:convert';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/tools/tool_proposal.dart';
import 'package:anx_reader/service/ai/tools/repository/tag_proposal.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/color/hash_color.dart';
import 'package:anx_reader/utils/color/rgb.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/tool_tile_base.dart';
import 'proposal_review.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/tag_chip.dart';
import 'package:flutter/material.dart';

class ApplyBookTagsStepTile extends StatefulWidget {
  const ApplyBookTagsStepTile({super.key, required this.step, this.sessionId});

  final ParsedToolStep step;
  final String? sessionId;

  @override
  State<ApplyBookTagsStepTile> createState() => _ApplyBookTagsStepTileState();
}

class _ApplyBookTagsStepTileState extends State<ApplyBookTagsStepTile> {
  Map<String, dynamic>? _plan;
  List<Map<String, dynamic>> _books = [];
  List<Map<String, dynamic>> _conflicts = [];
  bool _requiresConfirmation = false;
  String? _parseError;
  bool _isApplying = false;
  bool _applied = false;
  ToolProposal? _proposal;

  @override
  void initState() {
    super.initState();
    _syncFromStep();
  }

  @override
  void didUpdateWidget(covariant ApplyBookTagsStepTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.step.output != oldWidget.step.output) {
      _syncFromStep();
    }
  }

  void _syncFromStep() {
    final output = widget.step.output;
    Map<String, dynamic>? plan;
    List<Map<String, dynamic>> books = [];
    List<Map<String, dynamic>> conflicts = [];
    bool requires = false;
    String? parseError;

    if (output == null || output.trim().isEmpty) {
      parseError = 'Waiting for tool output';
    } else {
      try {
        final decoded = jsonDecode(output);
        if (decoded is Map<String, dynamic>) {
          final data = decoded['data'];
          if (data is Map<String, dynamic>) {
            requires = data['requiresConfirmation'] == true ||
                data['requires_confirmation'] == true;
            plan = Map<String, dynamic>.from(data['plan'] ?? {});
            books = (plan['books'] as List?)
                    ?.map((e) => Map<String, dynamic>.from(e))
                    .toList() ??
                const [];
            conflicts = (data['conflicts'] as List?)
                    ?.map((e) => Map<String, dynamic>.from(e))
                    .toList() ??
                const [];
            parseError = null;
          } else {
            parseError = 'Unexpected data payload';
          }
        } else {
          parseError = 'Unexpected output format';
        }
      } catch (e) {
        parseError = 'Failed to parse output: $e';
      }
    }

    setState(() {
      _plan = plan;
      _books = books;
      _conflicts = conflicts;
      _requiresConfirmation = requires;
      _parseError = parseError;
      _proposal = plan == null ? null : ToolProposal('apply_book_tags', plan);
      _applied = _proposal?.applied == true;
      _isApplying = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final statusColor =
        ToolTileBase.statusColorFor(context, widget.step.status);
    return ToolTileBase(
      title: L10n.of(context).aiToolApplyBookTagsName,
      subtitle: _conflicts.isNotEmpty
          ? L10n.of(context).toolTagConflicts
          : proposalStatus(L10n.of(context), _proposal, widget.sessionId),
      leadingIcon: Icons.label_important,
      statusColor: statusColor,
      initiallyExpanded: true,
      contentBuilder: (_) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final theme = Theme.of(context);
    if (_parseError != null) {
      return Text(_parseError!, style: theme.textTheme.bodyMedium);
    }
    if (_plan == null) {
      return Text('No plan found', style: theme.textTheme.bodyMedium);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_conflicts.isNotEmpty) _buildConflicts(theme),
        if (['createTags', 'updateTags', 'mergeTags']
            .any((k) => (_plan![k] as List?)?.isNotEmpty == true))
          Text(L10n.of(context).toolTagChanges,
              style: theme.textTheme.titleSmall),
        for (final merge in _plan!['mergeTags'] ?? [])
          Text(
              '${L10n.of(context).toolTagMerge} · ${merge['source'] ?? merge['sourceId']} → ${merge['target'] ?? merge['targetId']}'),
        for (final tag in _plan!['updateTags'] ?? [])
          Text(
              '${tag['previousName'] ?? tag['id']} → ${tag['name'] ?? tag['previousName'] ?? ''} ${tag['rgb'] ?? ''}'),
        for (final tag in _plan!['createTags'] ?? [])
          Text('+ ${tag['name']} ${tag['rgb'] ?? ''}'),
        if (_books.isNotEmpty) _buildBooks(theme),
        if (_conflicts.isEmpty && _requiresConfirmation)
          ProposalReviewButton(
              proposal: _proposal!,
              sessionId: widget.sessionId,
              onReviewed: () => setState(() {})),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            FilledButton(
              onPressed: (_requiresConfirmation &&
                      _conflicts.isEmpty &&
                      !_isApplying &&
                      !_applied &&
                      _proposal!.pendingHere(widget.sessionId))
                  ? _applyPlan
                  : null,
              child: _isApplying
                  ? const SizedBox(
                      height: 16,
                      width: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(_applied
                      ? L10n.of(context).toolApplied
                      : L10n.of(context).commonApply),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBooks(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: _books
          .map(
            (book) => Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: FilledContainer(
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                radius: 10,
                color: theme.colorScheme.surfaceContainer,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      book['bookTitle']?.toString() ?? '',
                      style: theme.textTheme.titleMedium,
                    ),
                    if ((book['removed'] as List?)?.isNotEmpty == true)
                      Text(
                          '${L10n.of(context).toolTagRemoved} · ${book['removed'].join(', ')}'),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: (book['finalTags'] as List? ?? [])
                          .map((tag) {
                            final name = tag['name']?.toString() ?? '';
                            final rgb = parseRgb(tag['rgb']) ??
                                rgbFromColor(hashColor(name));
                            return TagChip(
                              label: name,
                              color: colorFromRgb(rgb),
                              dense: true,
                              selected: true,
                            );
                          })
                          .whereType<TagChip>()
                          .toList(),
                    ),
                  ],
                ),
              ),
            ),
          )
          .toList(),
    );
  }

  Widget _buildConflicts(ThemeData theme) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(L10n.of(context).toolTagConflicts,
              style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          ..._conflicts.map(
            (c) => Text(
              c.toString(),
              style: theme.textTheme.bodySmall,
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Future<void> _applyPlan() async {
    if (_plan == null) return;
    setState(() {
      _isApplying = true;
    });

    try {
      final proposal = _proposal!;
      await applyTagProposal(proposal);
      if (_proposal != proposal) return;
      if (!mounted) return;
      setState(() {
        _isApplying = false;
        _applied = true;
      });
      AnxToast.show(L10n.of(context).toolApplied);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isApplying = false;
      });
      AnxToast.show(e is StateError
          ? L10n.of(context).toolStale
          : L10n.of(context).commonFailed);
    }
  }
}
