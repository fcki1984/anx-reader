import 'dart:convert';

import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/tool_tile_base.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';

class CreateBookNoteStepTile extends StatefulWidget {
  const CreateBookNoteStepTile({super.key, required this.step});

  final ParsedToolStep step;

  @override
  State<CreateBookNoteStepTile> createState() => _CreateBookNoteStepTileState();
}

class _CreateBookNoteStepTileState extends State<CreateBookNoteStepTile> {
  Map<String, dynamic>? _draft;
  String? _error;
  bool _saving = false;
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    _syncFromStep();
  }

  @override
  void didUpdateWidget(covariant CreateBookNoteStepTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.step.output != oldWidget.step.output) {
      _syncFromStep();
    }
  }

  void _syncFromStep() {
    final output = widget.step.output;
    if (output == null || output.trim().isEmpty) {
      setState(() {
        _draft = null;
        _error = null;
      });
      return;
    }

    try {
      final decoded = jsonDecode(output);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Unexpected tool payload');
      }
      final data = decoded['data'];
      if (data is! Map<String, dynamic> || data['draft'] is! Map) {
        throw const FormatException('Missing draft note payload');
      }
      setState(() {
        _draft = Map<String, dynamic>.from(data['draft'] as Map);
        _error = null;
        _saved = false;
        _saving = false;
      });
    } catch (e) {
      setState(() {
        _draft = null;
        _error = e.toString();
      });
    }
  }

  Future<void> _saveDraft() async {
    final draft = _draft;
    if (draft == null || _saving || _saved) return;
    final bookId = (draft['bookId'] as num?)?.toInt();
    if (bookId == null || bookId <= 0) return;

    setState(() => _saving = true);
    try {
      final now = DateTime.now();
      final color = (draft['color']?.toString() ?? notesColors.first);
      final note = BookNote(
        bookId: bookId,
        content: (draft['excerpt']?.toString() ?? '').trim(),
        cfi: (draft['cfi']?.toString() ??
            'ai-note:${now.millisecondsSinceEpoch}'),
        chapter: (draft['chapter']?.toString() ?? '').trim(),
        type: 'highlight',
        color: notesColors.contains(color) ? color : notesColors.first,
        readerNote: (draft['readerNote']?.toString() ?? '').trim(),
        createTime: now,
        updateTime: now,
      );
      await bookNoteDao.save(note);
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saved = true;
      });
      AnxToast.show(L10n.of(context).aiSavedToNote);
    } catch (e) {
      if (!mounted) return;
      setState(() => _saving = false);
      AnxToast.show('${L10n.of(context).commonFailed}: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final statusColor = ToolTileBase.statusColorFor(widget.step.status);

    return ToolTileBase(
      title: l10n.aiToolCreateBookNoteName,
      leadingIcon: Icons.note_add_outlined,
      statusColor: statusColor,
      initiallyExpanded: true,
      contentBuilder: (context) => _buildContent(context),
    );
  }

  Widget _buildContent(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = L10n.of(context);
    if (_error != null) {
      return Text(_error!, style: theme.textTheme.bodySmall);
    }
    final draft = _draft;
    if (draft == null) {
      return const LinearProgressIndicator();
    }

    final excerpt = (draft['excerpt']?.toString() ?? '').trim();
    final readerNote = (draft['readerNote']?.toString() ?? '').trim();
    final chapter = (draft['chapter']?.toString() ?? '').trim();
    final bookTitle = (draft['bookTitle']?.toString() ?? '').trim();
    final hex = (draft['color']?.toString() ?? notesColors.first);
    final accentColor = Color(
      int.tryParse('0xFF$hex') ?? 0xFF66CCFF,
    );

    return FilledContainer(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      radius: 10,
      color: theme.colorScheme.surfaceContainer,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (bookTitle.isNotEmpty || chapter.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(
                [
                  if (bookTitle.isNotEmpty) bookTitle,
                  if (chapter.isNotEmpty) chapter,
                ].join(' · '),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          if (excerpt.isNotEmpty)
            Container(
              padding: const EdgeInsets.only(left: 8, top: 2, bottom: 2),
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(color: accentColor, width: 3),
                ),
              ),
              child: Text(
                excerpt,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontStyle: FontStyle.italic,
                ),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          if (readerNote.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(readerNote, style: theme.textTheme.bodyMedium),
          ],
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: (_saving || _saved) ? null : _saveDraft,
              icon: _saving
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      _saved ? Icons.check : Icons.bookmark_add_outlined,
                      size: 16,
                    ),
              label: Text(_saved ? l10n.aiSavedToNote : l10n.aiSaveToNote),
            ),
          ),
        ],
      ),
    );
  }
}
