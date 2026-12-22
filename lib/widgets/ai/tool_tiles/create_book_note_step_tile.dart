import 'dart:convert';

import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/tools/tool_proposal.dart';
import 'package:anx_reader/service/sync/v2/sync_dirty_tracker.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/tool_tiles/tool_tile_base.dart';
import 'proposal_review.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:flutter/material.dart';

Future<bool> saveConfirmedBookNote(Map<String, dynamic> draft) async {
  final proposal = ToolProposal('create_book_note', draft);
  if (!proposal.pending) return false;
  final bookId = draft['bookId'];
  final title = draft['bookTitle'];
  final text = (draft['readerNote']?.toString() ?? '').trim();
  final cfi = (draft['cfi']?.toString() ?? '').trim();
  if (bookId is! int ||
      bookId <= 0 ||
      title is! String ||
      text.isEmpty ||
      cfi.isEmpty) {
    return false;
  }
  // Drafts can outlive their book, or be opened on a different device.
  final saved = await bookNoteDao.transaction((txn) async {
    try {
      await proposal.check(txn);
    } on StateError {
      return false;
    }
    final books = await txn.query(BookDao.table,
        columns: ['id'],
        where: 'id = ? AND title = ? AND is_deleted = 0',
        whereArgs: [bookId, title]);
    if (books.isEmpty) return false;
    final now = DateTime.now();
    final existing = await txn.query(BookNoteDao.table,
        columns: ['id', 'reader_note'],
        where:
            "book_id = ? AND cfi = ? AND type IN ('highlight', 'underline', 'bookmark')",
        whereArgs: [bookId, cfi],
        orderBy: 'update_time DESC, id DESC',
        limit: 1);
    if (existing.isNotEmpty) {
      final previous = existing.first['reader_note'] as String? ?? '';
      await txn.update(
          BookNoteDao.table,
          {
            'reader_note':
                previous.trim().isEmpty ? text : '$previous\n\n---\n$text',
            'update_time': now.toIso8601String(),
          },
          where: 'id = ?',
          whereArgs: [existing.first['id']]);
    } else {
      final color = draft['color']?.toString() ?? notesColors.first;
      final note = BookNote(
        bookId: bookId,
        content: (draft['excerpt']?.toString() ?? '').trim(),
        cfi: cfi,
        chapter: (draft['chapter']?.toString() ?? '').trim(),
        type: 'highlight',
        color: notesColors.contains(color) ? color : notesColors.first,
        readerNote: text,
        createTime: now,
        updateTime: now,
      );
      await txn.insert(BookNoteDao.table, note.toMap());
    }
    return true;
  });
  if (saved) {
    SyncDirtyTracker.instance.markCoreDirty();
    await proposal.markApplied();
  }
  return saved;
}

class CreateBookNoteStepTile extends StatefulWidget {
  const CreateBookNoteStepTile({super.key, required this.step, this.sessionId});

  final ParsedToolStep step;
  final String? sessionId;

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
    if (widget.step.output != oldWidget.step.output ||
        widget.step.status != oldWidget.step.status) {
      _syncFromStep();
    }
  }

  void _syncFromStep() {
    final output = widget.step.output;
    if (output == null || output.trim().isEmpty) {
      setState(() {
        _draft = null;
        _error = widget.step.error;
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
        _saved = ToolProposal('create_book_note', _draft!).applied;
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
    setState(() => _saving = true);
    try {
      final saved = await saveConfirmedBookNote(draft);
      if (!mounted || draft != _draft) return;
      setState(() {
        _saving = false;
        _saved = saved;
      });
      final l10n = L10n.of(context);
      AnxToast.show(saved ? l10n.aiSavedToNote : l10n.toolStale);
    } catch (_) {
      if (!mounted || draft != _draft) return;
      setState(() => _saving = false);
      AnxToast.show(L10n.of(context).commonFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = L10n.of(context);
    final statusColor =
        ToolTileBase.statusColorFor(context, widget.step.status);

    final proposal =
        _draft == null ? null : ToolProposal('create_book_note', _draft!);
    return ToolTileBase(
      subtitle: proposalStatus(l10n, proposal, widget.sessionId),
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
          ProposalReviewButton(
              proposal: ToolProposal('create_book_note', draft),
              sessionId: widget.sessionId,
              onReviewed: () => setState(() {})),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
              onPressed: (_saving ||
                      _saved ||
                      !ToolProposal('create_book_note', draft)
                          .pendingHere(widget.sessionId))
                  ? null
                  : _saveDraft,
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
