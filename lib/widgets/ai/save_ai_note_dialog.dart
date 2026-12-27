import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart'
    show showReaderSheet;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Opens a bottom sheet letting the reader save any AI reply directly into
/// the current book's notes — either appended to the active highlight's
/// handwritten idea or stored as a fresh reading note anchored to the current
/// reading location (zero SQLite schema changes; WebDAV compatible).
Future<bool> showSaveAiReplyToNoteSheet({
  required BuildContext context,
  required WidgetRef ref,
  required String aiReplyText,
  AiReadingQuoteContext? quoteContext,
}) async {
  final l10n = L10n.of(context);
  final readingState = ref.read(currentReadingProvider);
  final activeBook = readingState.isReading ? readingState.book : null;
  final targetBookId = quoteContext?.bookId ?? activeBook?.id;
  final targetBookTitle = quoteContext?.bookTitle ?? activeBook?.title ?? '';

  if (targetBookId == null || targetBookId <= 0) {
    AnxToast.show(l10n.aiNoActiveBookForNote);
    return false;
  }

  final cfi = quoteContext?.cfi?.trim();
  bool eligible(BookNote note) =>
      note.bookId == targetBookId &&
      (cfi == null || cfi.isEmpty || cfi == note.cfi) &&
      (note.type == 'highlight' || note.type == 'underline');
  BookNote? existingNote;
  if (quoteContext?.existingNoteId != null) {
    try {
      existingNote =
          await bookNoteDao.selectBookNoteById(quoteContext!.existingNoteId!);
      if (!eligible(existingNote)) existingNote = null;
    } catch (_) {}
  }
  if (existingNote == null &&
      quoteContext?.cfi != null &&
      quoteContext!.cfi!.trim().isNotEmpty) {
    try {
      final matches = await bookNoteDao.selectBookNoteByCfiAndBookId(
        quoteContext.cfi!.trim(),
        targetBookId,
      );
      existingNote = matches.where(eligible).lastOrNull;
    } catch (_) {}
  }

  if (!context.mounted) return false;

  final chapter = quoteContext?.chapterTitle?.trim().isNotEmpty == true
      ? quoteContext!.chapterTitle!.trim()
      : activeBook?.id == targetBookId
          ? readingState.chapterTitle?.trim() ?? ''
          : '';
  final defaultExcerpt = quoteContext?.selectedText?.trim().isNotEmpty == true
      ? quoteContext!.selectedText!.trim()
      : chapter.isNotEmpty
          ? chapter
          : targetBookTitle;

  final excerptController = TextEditingController(text: defaultExcerpt);
  final noteController = TextEditingController(text: aiReplyText.trim());
  String selectedColor = notesColors.contains(Prefs().annotationColor)
      ? Prefs().annotationColor
      : notesColors.first;
  bool appendToExisting = existingNote != null;
  bool saving = false;
  bool changed = false;

  try {
    final saved = await showReaderSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final bottomInset = MediaQuery.of(ctx).viewInsets.bottom;
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 16 + bottomInset),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.bookmark_add_outlined, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            targetBookTitle.isNotEmpty
                                ? '${l10n.aiSaveToNote} · $targetBookTitle'
                                : l10n.aiSaveToNote,
                            style: Theme.of(ctx).textTheme.titleMedium,
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(ctx).pop(false),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Text(
                        [
                          if (appendToExisting &&
                              existingNote != null &&
                              existingNote.chapter.isNotEmpty)
                            existingNote.chapter
                          else if (chapter.isNotEmpty)
                            chapter,
                          appendToExisting
                              ? l10n.aiNoteExisting
                              : l10n.aiNoteNew,
                        ].join(' · '),
                        style: Theme.of(ctx).textTheme.labelLarge),
                    if (appendToExisting &&
                        existingNote?.readerNote?.trim().isNotEmpty == true)
                      Text(existingNote!.readerNote!,
                          maxLines: 3, overflow: TextOverflow.ellipsis),
                    if (existingNote != null) ...[
                      const SizedBox(height: 8),
                      SegmentedButton<bool>(
                        segments: [
                          ButtonSegment<bool>(
                            value: true,
                            label: Text(l10n.aiAppendToHighlight),
                          ),
                          ButtonSegment<bool>(
                            value: false,
                            label: Text(l10n.aiSaveAsNewNote),
                          ),
                        ],
                        selected: {appendToExisting},
                        onSelectionChanged: (s) {
                          if (s.isNotEmpty) {
                            setSheetState(() => appendToExisting = s.first);
                          }
                        },
                      ),
                    ],
                    if (!appendToExisting) ...[
                      const SizedBox(height: 10),
                      Wrap(
                        runSpacing: 8,
                        children: [
                          for (final hex in notesColors)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: GestureDetector(
                                onTap: () =>
                                    setSheetState(() => selectedColor = hex),
                                child: Container(
                                  width: 26,
                                  height: 26,
                                  decoration: BoxDecoration(
                                    color: Color(int.parse('0xFF$hex')),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: selectedColor == hex
                                          ? Theme.of(ctx).colorScheme.onSurface
                                          : Colors.transparent,
                                      width: 2.2,
                                    ),
                                  ),
                                  child: selectedColor == hex
                                      ? const Icon(
                                          Icons.check,
                                          size: 14,
                                          color: Colors.black87,
                                        )
                                      : null,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        controller: excerptController,
                        maxLines: 2,
                        minLines: 1,
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: l10n.aiSelectExcerptLabel,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ],
                    const SizedBox(height: 10),
                    TextField(
                      controller: noteController,
                      maxLines: 8,
                      minLines: 3,
                      decoration: InputDecoration(
                        labelText: l10n.aiNoteBodyLabel,
                        alignLabelWithHint: true,
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    if (changed)
                      Text(l10n.aiNoteAppendChanged,
                          style: TextStyle(
                              color: Theme.of(ctx).colorScheme.error)),
                    const SizedBox(height: 12),
                    Wrap(
                      alignment: WrapAlignment.end,
                      children: [
                        TextButton(
                          onPressed: saving
                              ? null
                              : () => Navigator.of(ctx).pop(false),
                          child: Text(l10n.commonCancel),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          onPressed: saving || (changed && appendToExisting)
                              ? null
                              : () async {
                                  final noteBody = noteController.text.trim();
                                  if (noteBody.isEmpty) {
                                    AnxToast.show(
                                      l10n.commonInputCannotBeEmpty,
                                    );
                                    return;
                                  }
                                  setSheetState(() => saving = true);
                                  try {
                                    final now = DateTime.now();
                                    if (appendToExisting &&
                                        existingNote != null) {
                                      final prev =
                                          existingNote.readerNote?.trim() ?? '';
                                      final merged = prev.isEmpty
                                          ? noteBody
                                          : '$prev\n\n---\n$noteBody';
                                      final updated =
                                          BookNote.fromDb(existingNote.toMap())
                                            ..readerNote = merged
                                            ..updateTime = now;
                                      await bookNoteDao.updateBookNoteById(
                                          updated,
                                          expected: existingNote);
                                    } else {
                                      final excerpt =
                                          excerptController.text.trim();
                                      final anchor =
                                          'ai-note:${now.millisecondsSinceEpoch}';
                                      final newNote = BookNote(
                                        bookId: targetBookId,
                                        content: excerpt.isNotEmpty
                                            ? excerpt
                                            : targetBookTitle,
                                        cfi: anchor,
                                        chapter: chapter,
                                        type: 'highlight',
                                        color: selectedColor,
                                        readerNote: noteBody,
                                        createTime: now,
                                        updateTime: now,
                                      );
                                      await bookNoteDao.save(newNote);
                                    }
                                    if (ctx.mounted) {
                                      AnxToast.show(l10n.aiSavedToNote);
                                      Navigator.of(ctx).pop(true);
                                    }
                                  } catch (e) {
                                    if (!ctx.mounted) return;
                                    setSheetState(() {
                                      saving = false;
                                      changed =
                                          appendToExisting && e is StateError;
                                    });
                                    if (!changed)
                                      AnxToast.show(l10n.commonFailed);
                                  }
                                },
                          icon: saving
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Icon(Icons.check, size: 18),
                          label: Text(l10n.commonSave),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
    return saved == true;
  } finally {
    excerptController.dispose();
    noteController.dispose();
  }
}
