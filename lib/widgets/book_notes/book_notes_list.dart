import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/models/thought_thread.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/pdf_region_note_thumbnail.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/delete_confirm.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:anx_reader/widgets/tips/notes_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:sticky_headers/sticky_headers.dart';

class BookNotesList extends ConsumerWidget {
  const BookNotesList({
    super.key,
    required this.book,
    required this.reading,
    this.exportNotes,
  });

  final Book book;
  final bool reading;
  final void Function(BuildContext context, Book book, {List<BookNote>? notes})?
      exportNotes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notesAsync = ref.watch(bookNotesControllerProvider(book));
    return notesAsync.when(
      data: (state) => _buildContent(context, ref, state),
      loading: () => const Padding(
        padding: EdgeInsets.symmetric(vertical: 40),
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (error, stack) => Padding(
        padding: const EdgeInsets.all(16),
        child: Text('Error: $error'),
      ),
    );
  }

  Widget _buildContent(
      BuildContext context, WidgetRef ref, BookNotesState state) {
    return Column(
      children: [
        StickyHeader(
          header: _header(context, ref, state),
          content: state.visibleNotes.isEmpty
              ? const Column(
                  children: [
                    Divider(),
                    NotesTips(),
                  ],
                )
              : Column(
                  children: [
                    HintBanner(
                      icon: const Icon(Icons.info_outline),
                      hintKey: HintKey.bookNotesOperations,
                      margin: const EdgeInsets.only(bottom: 10),
                      child: Text(L10n.of(context).bookNotesOperationsHint),
                    ),
                    ...state.visibleNotes.map(
                      (bookNote) => _slidableNote(
                        context,
                        ref,
                        bookNote,
                        _bookNoteItem(context, ref, state, bookNote),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _header(BuildContext context, WidgetRef ref, BookNotesState state) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    final buttonColor = Theme.of(context).colorScheme.primary;
    if (state.isSelecting) {
      final allSelected =
          state.selectedNoteIds.length == state.visibleNotes.length &&
              state.visibleNotes.isNotEmpty;
      return Row(
        children: [
          IconButton(
            onPressed: () {
              if (allSelected) {
                notifier.clearSelection();
              } else {
                notifier.selectAllVisible();
              }
            },
            icon: Icon(
              allSelected ? EvaIcons.checkmark_circle : Icons.circle_outlined,
              color: buttonColor,
            ),
          ),
          const Spacer(),
          DeleteConfirm(
            delete: () async {
              final notesToDelete = List<BookNote>.from(state.selectedNotes);
              try {
                await notifier.deleteNotes(notesToDelete);
              } catch (e) {
                if (context.mounted) {
                  final t = L10n.of(context);
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                      content: Text(e is PendingThoughtReview
                          ? t.thoughtReviewFirst
                          : t.inlineCompanionSaveFailed)));
                }
                return;
              }
              if (reading) {
                final activeReader = ActiveReaderRegistry.current;
                final player = epubPlayerKey.currentState;
                for (final note in notesToDelete) {
                  if (note.cfi.isNotEmpty && !note.isThought) {
                    if (activeReader != null) {
                      activeReader.removeAnnotation(note.cfi);
                    } else {
                      player?.removeAnnotation(note.cfi);
                    }
                  }
                }
              }
            },
            deleteIcon: Icon(EvaIcons.trash_2, color: buttonColor),
            confirmIcon: const Icon(EvaIcons.close_circle, color: Colors.red),
          ),
          if (!reading && exportNotes != null)
            IconButton(
              onPressed: () {
                final selected = notifier.notesForExport(selectedOnly: true);
                exportNotes!.call(context, book, notes: selected);
              },
              icon: Icon(Icons.ios_share, color: buttonColor),
            ),
        ],
      );
    }

    final controller = ref.read(bookNotesControllerProvider(book).notifier);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: SegmentedButton<NotesContentFilter>(
            segments: [
              ButtonSegment(
                  value: NotesContentFilter.all,
                  label: Text(L10n.of(context).notesFilterAll)),
              ButtonSegment(
                  value: NotesContentFilter.comments,
                  label: Text(L10n.of(context).notesFilterComments)),
              ButtonSegment(
                  value: NotesContentFilter.annotations,
                  label: Text(L10n.of(context).notesFilterAnnotations)),
            ],
            selected: {controller.contentFilter},
            onSelectionChanged: (selection) =>
                controller.setContentFilter(selection.first),
            showSelectedIcon: false,
          ),
        ),
        Row(
          children: [
            const Spacer(),
            IconButton(
              onPressed: () => _showFilterSheet(context, ref),
              icon: Icon(
                controller.hasActiveFilters
                    ? EvaIcons.funnel
                    : EvaIcons.funnel_outline,
              ),
            ),
          ],
        ),
      ],
    );
  }

  void _showFilterSheet(BuildContext context, WidgetRef ref) {
    showModalBottomSheet(
      context: context,
      builder: (context) {
        return Consumer(
          builder: (context, ref, _) {
            final asyncState = ref.watch(bookNotesControllerProvider(book));
            return asyncState.when(
              data: (state) => Padding(
                padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        _sortButton(
                          context: context,
                          label: L10n.of(context).notesPageSortTime,
                          field: NotesSortField.createdTime,
                          current: state.viewSortMode,
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .toggleViewSort(NotesSortField.createdTime),
                        ),
                        _sortButton(
                          context: context,
                          label: L10n.of(context).notesPageSortChapter,
                          field: NotesSortField.cfi,
                          current: state.viewSortMode,
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .toggleViewSort(NotesSortField.cfi),
                        ),
                        const Spacer(),
                      ],
                    ),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: () => ref
                                .read(
                                  bookNotesControllerProvider(book).notifier,
                                )
                                .toggleShowBookmarks(),
                            icon: Icon(
                              state.showBookmarks
                                  ? EvaIcons.bookmark
                                  : EvaIcons.bookmark_outline,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                            label: Text(L10n.of(context).noteListShowBookmark),
                          ),
                        ),
                      ],
                    ),
                    if (ref
                            .read(bookNotesControllerProvider(book).notifier)
                            .contentFilter !=
                        NotesContentFilter.comments)
                      for (final type in notesType)
                        _filterRow(context, ref, state, type),
                    const Divider(),
                    Row(
                      children: [
                        ElevatedButton(
                          onPressed: () => ref
                              .read(bookNotesControllerProvider(book).notifier)
                              .resetFilters(),
                          child: Text(L10n.of(context).notesPageFilterReset),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor:
                                  Theme.of(context).colorScheme.primary,
                              foregroundColor:
                                  Theme.of(context).colorScheme.onPrimary,
                            ),
                            onPressed: Navigator.of(context).pop,
                            child: Text(L10n.of(context).notesPageViewAllNNotes(
                                state.visibleNotes.length)),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              loading: () => const SizedBox(
                height: 160,
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (error, stack) => Padding(
                padding: const EdgeInsets.all(16),
                child: Text('Error: $error'),
              ),
            );
          },
        );
      },
    );
  }

  Widget _sortButton({
    required BuildContext context,
    required String label,
    required NotesSortField field,
    required NotesSortMode current,
    required VoidCallback onPressed,
  }) {
    final isActive = current.field == field;

    final buttonChild = Row(
      children: [
        Text(label),
        if (isActive)
          Icon(
            current.direction == SortDirection.asc
                ? EvaIcons.arrow_up
                : EvaIcons.arrow_down,
          ),
      ],
    );

    return Padding(
      padding: const EdgeInsets.all(8.0),
      child: isActive
          ? FilledButton(onPressed: onPressed, child: buttonChild)
          : OutlinedButton(onPressed: onPressed, child: buttonChild),
    );
  }

  Widget _filterRow(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state,
    NoteTypeOption type,
  ) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);

    Widget colorButton(String color) {
      final key = '${type.type}#$color';
      final selected = state.enabledTypeColors.contains(key);
      return IconButton(
        onPressed: () => notifier.toggleTypeColor(type.type, color),
        icon: Icon(
          selected ? EvaIcons.checkmark_circle_2 : Icons.circle,
          color: Color(int.parse('0x99$color')),
        ),
        iconSize: 35,
      );
    }

    return Padding(
      padding: const EdgeInsets.all(8.0),
      child: Row(
        children: [
          IconButton(
            onPressed: () => notifier.toggleTypeColors(type.type),
            icon: Icon(type.icon),
          ),
          const Spacer(),
          for (final color in notesColors) colorButton(color),
        ],
      ),
    );
  }

  Widget _bookNoteItem(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state,
    BookNote bookNote,
  ) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    final regionAnchor =
        book.isPdf ? PdfLocator.decodeRegionAnchor(bookNote.cfi) : null;
    final accentColor =
        Color(int.tryParse('0xFF${bookNote.color}') ?? 0xFF66CCFF);
    if (bookNote.isThought) {
      return _thoughtCard(context, ref, state, bookNote);
    }
    return BookNoteTile(
      note: bookNote,
      preview: regionAnchor != null
          ? PdfRegionNoteThumbnail(
              book: book,
              region: regionAnchor,
              accentColor: accentColor,
            )
          : null,
      onTap: () {
        if (state.isSelecting) {
          notifier.toggleSelection(bookNote);
        } else {
          if (reading) {
            final activeReader = ActiveReaderRegistry.current;
            if (activeReader != null) {
              activeReader.goToLocation(bookNote.cfi);
            } else {
              epubPlayerKey.currentState?.goToCfi(bookNote.cfi);
            }
          } else {
            pushToReadingPage(ref, context, book, cfi: bookNote.cfi);
          }
        }
      },
      onLongPress: () {
        notifier.toggleSelection(bookNote);
      },
      trailing: state.isSelecting
          ? IconButton(
              onPressed: () => notifier.toggleSelection(bookNote),
              icon: Icon(
                state.selectedNoteIds.contains(bookNote.id)
                    ? EvaIcons.checkmark_circle
                    : Icons.circle_outlined,
                color: Theme.of(context).colorScheme.primary,
              ),
            )
          : null,
    );
  }

  Widget _thoughtCard(BuildContext context, WidgetRef ref, BookNotesState state,
      BookNote note) {
    final allThoughts = state.allNotes.where((n) => n.isThought).toList();
    final thread = ThoughtThread(allThoughts);
    final replies = thread.branch(note).length - 1;
    final colors = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: () {
        if (state.isSelecting) {
          ref
              .read(bookNotesControllerProvider(book).notifier)
              .toggleSelection(note);
        } else if (reading) {
          final reader = ActiveReaderRegistry.current;
          if (reader != null) {
            reader.goToLocation(note.cfi);
          } else {
            epubPlayerKey.currentState?.goToCfi(note.cfi);
          }
        } else {
          pushToReadingPage(ref, context, book, cfi: note.cfi);
        }
      },
      onLongPress: () => ref
          .read(bookNotesControllerProvider(book).notifier)
          .toggleSelection(note),
      child: Card(
        margin: const EdgeInsets.only(bottom: 8),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 8, 10),
          child:
              Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Icon(Icons.chat_bubble_outline, size: 18, color: colors.primary),
              const SizedBox(width: 8),
              Expanded(
                  child: Text(L10n.of(context).readerSelf,
                      style: Theme.of(context).textTheme.labelMedium)),
              if (state.isSelecting)
                IconButton(
                  visualDensity: VisualDensity.compact,
                  onPressed: () => ref
                      .read(bookNotesControllerProvider(book).notifier)
                      .toggleSelection(note),
                  icon: Icon(state.selectedNoteIds.contains(note.id)
                      ? EvaIcons.checkmark_circle
                      : Icons.circle_outlined),
                ),
            ]),
            Text(note.readerNote ?? '',
                style: Theme.of(context)
                    .textTheme
                    .bodyLarge
                    ?.copyWith(fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsetsDirectional.only(start: 10),
              decoration: BoxDecoration(
                  border: BorderDirectional(
                      start: BorderSide(color: colors.primary, width: 2))),
              child: Text(note.content,
                  style: Theme.of(context)
                      .textTheme
                      .bodyMedium
                      ?.copyWith(color: colors.onSurfaceVariant)),
            ),
            const SizedBox(height: 8),
            Row(children: [
              Expanded(
                  child: Text(note.chapter,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: colors.onSurfaceVariant))),
              TextButton.icon(
                onPressed: () => showThoughts(
                        context,
                        book,
                        AiReadingQuoteContext(
                          selectedText: note.content,
                          bookTitle: book.title,
                          bookId: book.id,
                          chapterTitle: note.chapter,
                          cfi: note.cfi,
                        ),
                        allowAI: true)
                    .then((_) {
                  if (context.mounted)
                    ref.invalidate(bookNotesControllerProvider(book));
                }),
                icon: const Icon(Icons.forum_outlined, size: 17),
                label: Text(L10n.of(context).thoughtReplyCount(replies)),
              ),
            ]),
          ]),
        ),
      ),
    );
  }

  Widget _slidableNote(
    BuildContext context,
    WidgetRef ref,
    BookNote bookNote,
    Widget child,
  ) {
    return Slidable(
      key: ValueKey(bookNote.id),
      startActionPane: _actionPane(context, ref, bookNote),
      endActionPane: _actionPane(context, ref, bookNote),
      child: child,
    );
  }

  ActionPane _actionPane(
      BuildContext context, WidgetRef ref, BookNote bookNote) {
    return ActionPane(
      motion: const StretchMotion(),
      children: [
        SlidableAction(
          onPressed: (context) {
            ExcerptShareService.showShareExcerpt(
              context: context,
              bookTitle: book.title,
              author: book.author,
              excerpt: bookNote.content,
              chapter: bookNote.chapter,
            );
          },
          icon: Icons.share,
          label: L10n.of(context).readingPageShareShare,
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        ),
        SlidableAction(
          onPressed: (context) => _editBookNote(context, ref, bookNote),
          icon: Icons.edit,
          label: L10n.of(context).commonEdit,
          backgroundColor: Theme.of(context).scaffoldBackgroundColor,
        ),
      ],
    );
  }

  void _editBookNote(BuildContext context, WidgetRef ref, BookNote bookNote) {
    if (bookNote.isThought) {
      showThoughts(
              context,
              book,
              AiReadingQuoteContext(
                selectedText: bookNote.content,
                bookTitle: book.title,
                bookId: book.id,
                chapterTitle: bookNote.chapter,
                cfi: bookNote.cfi,
              ),
              allowAI: true,
              edit: bookNote.isAiThought ? null : bookNote)
          .then((_) {
        if (context.mounted) ref.invalidate(bookNotesControllerProvider(book));
      });
      return;
    }
    String currentType = bookNote.type;
    String currentColor = bookNote.color;
    String? currentNote = bookNote.readerNote;
    String currentContent = bookNote.content;
    bool isEditingContent = false;

    final noteController = TextEditingController(text: currentNote);
    final contentController = TextEditingController(text: currentContent);

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setState) {
            return AlertDialog(
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 8, bottom: 16),
                      child: isEditingContent
                          ? TextField(
                              controller: contentController,
                              decoration: InputDecoration(
                                border: const OutlineInputBorder(),
                                hintText:
                                    L10n.of(context).contextMenuAddNoteTips,
                              ),
                              maxLines: 3,
                            )
                          : GestureDetector(
                              onTap: () {
                                setState(() {
                                  isEditingContent = true;
                                });
                              },
                              child: Text(
                                bookNote.content,
                                style: const TextStyle(
                                  fontSize: 16,
                                ),
                              ),
                            ),
                    ),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          Row(
                            children: notesType.map((type) {
                              return IconButton(
                                icon: Icon(
                                  type.icon,
                                  color: currentType == type.type
                                      ? Theme.of(context).colorScheme.primary
                                      : Colors.grey,
                                ),
                                onPressed: () {
                                  setState(() {
                                    currentType = type.type;
                                  });
                                },
                              );
                            }).toList(),
                          ),
                          Row(
                            children: notesColors.map((color) {
                              return IconButton(
                                icon: Icon(
                                  currentColor == color
                                      ? EvaIcons.checkmark_circle_2
                                      : Icons.circle,
                                  color: Color(int.parse('0x99$color')),
                                  size: 30,
                                ),
                                onPressed: () {
                                  setState(() {
                                    currentColor = color;
                                  });
                                },
                              );
                            }).toList(),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: TextField(
                        controller: noteController,
                        decoration: InputDecoration(
                          border: const OutlineInputBorder(),
                          hintText: L10n.of(context).contextMenuAddNoteTips,
                        ),
                        maxLines: 3,
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: Text(L10n.of(context).commonCancel),
                ),
                TextButton(
                  onPressed: () async {
                    final updatedNote = BookNote(
                      id: bookNote.id,
                      bookId: bookNote.bookId,
                      content: contentController.text.trim(),
                      cfi: bookNote.cfi,
                      chapter: bookNote.chapter,
                      type: currentType,
                      color: currentColor,
                      readerNote: noteController.text.trim(),
                      createTime: bookNote.createTime,
                      updateTime: DateTime.now(),
                    );
                    Navigator.of(context).pop();
                    await ref
                        .read(bookNotesControllerProvider(book).notifier)
                        .updateNote(updatedNote);
                  },
                  child: Text(L10n.of(context).commonSave),
                ),
              ],
            );
          },
        );
      },
    );
  }
}
