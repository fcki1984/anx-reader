import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/page/book_player/active_reader_bridge.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/widgets/book_notes/note_list_view.dart';
import 'package:anx_reader/widgets/book_notes/book_note_tile.dart';
import 'package:anx_reader/widgets/book_notes/pdf_region_note_thumbnail.dart';
import 'package:anx_reader/widgets/book_share/excerpt_share_service.dart';
import 'package:anx_reader/widgets/hint/hint_banner.dart';
import 'package:anx_reader/widgets/common/refresh_overlay.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:anx_reader/widgets/tips/notes_tips.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:iconsx_plus/iconsx_plus.dart';

class BookNotesList extends ConsumerWidget {
  const BookNotesList({
    super.key,
    required this.book,
    required this.reading,
    this.layout = NoteLayout.cards,
    this.exportNotes,
    this.onOpenSource,
  });

  final Book book;
  final NoteLayout layout;
  final bool reading;
  final ValueChanged<BookNote>? onOpenSource;
  final void Function(BuildContext context, Book book, {List<BookNote>? notes})?
      exportNotes;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = bookNotesControllerProvider(book);
    final notesAsync = ref.watch(provider);
    final state = notesAsync.valueOrNull;
    return RefreshOverlay(
      loading: notesAsync.isLoading,
      onRetry: notesAsync.hasError ? () => ref.invalidate(provider) : null,
      child: state == null
          ? const SizedBox(height: 100, width: double.infinity)
          : _buildContent(context, ref, state),
    );
  }

  Widget _buildContent(
      BuildContext context, WidgetRef ref, BookNotesState state) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    final discussions = <String, List<BookNote>>{};
    final latest = <String, DateTime>{};
    final previews = <String, BookNote>{};
    for (final n in state.allNotes) {
      if (!n.isThought || n.cfi.isEmpty) continue;
      final prev = previews[n.cfi];
      if (prev == null ||
          (prev.replyTo == null && n.replyTo != null) ||
          ((prev.replyTo == null) == (n.replyTo == null) &&
              (n.updateTime.isAfter(prev.updateTime) ||
                  (n.updateTime == prev.updateTime &&
                      (n.id ?? 0) > (prev.id ?? 0))))) {
        previews[n.cfi] = n;
      }
      (discussions[n.cfi] ??= []).add(n);
      if (latest[n.cfi]?.isAfter(n.updateTime) != true) {
        latest[n.cfi] = n.updateTime;
      }
    }
    DateTime activity(BookNote note) =>
        (note.isThought ? latest[note.cfi] : null) ?? note.updateTime;
    late final indices = {
      for (final (index, note) in state.visibleNotes.indexed)
        ValueKey(note.id): index + 1,
    };
    return Column(children: [
      _header(context, ref, state),
      if (notifier.hasActiveFilters &&
          notifier.contentFilter != NotesContentFilter.comments)
        _activeFilters(context, ref, state),
      Expanded(
          child: NoteListView.builder(
        findChildIndexCallback: (key) => indices[key],
        key: PageStorageKey(
            (book.id, layout, state.viewSortMode, notifier.contentFilter)),
        padding: const EdgeInsets.only(bottom: 100),
        itemCount: state.visibleNotes.length + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            if (state.allNotes.isEmpty) return const NotesTips();
            if (state.visibleNotes.isEmpty) {
              return Center(child: Text(L10n.of(context).notesNoMatch));
            }
            return HintBanner(
              icon: const Icon(Icons.info_outline),
              hintKey: HintKey.bookNotesOperations,
              margin: const EdgeInsets.only(bottom: 10),
              child: Text(L10n.of(context).bookNotesOperationsHint),
            );
          }
          final note = state.visibleNotes[index - 1];
          final item = _bookNoteItem(
              context,
              ref,
              state,
              note,
              note.isThought ? discussions[note.cfi] : null,
              activity(note),
              layout != NoteLayout.journal ||
                  index == 1 ||
                  !DateUtils.isSameDay(activity(note).toLocal(),
                      activity(state.visibleNotes[index - 2]).toLocal()),
              note.isThought && note.cfi.isNotEmpty
                  ? previews[note.cfi]
                  : null);
          return state.isSelecting
              ? item
              : _slidableNote(context, ref, note, item);
        },
      )),
    ]);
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
          IconButton(
              onPressed: notifier.clearSelection,
              icon: const Icon(Icons.close)),
          const Spacer(),
          IconButton(
            icon: Icon(EvaIcons.trash_2, color: buttonColor),
            tooltip: L10n.of(context).commonDelete,
            onPressed: () async {
              final notesToDelete = state.selectedNotes;
              final t = L10n.of(context);
              final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (c) => AlertDialog(
                          title: Text(t.commonDelete),
                          content: Text(t.notesDeleteSelection(
                              notesToDelete.length,
                              notesToDelete
                                  .where((n) => n.replyTo != null)
                                  .length)),
                          actions: [
                            TextButton(
                                onPressed: () => Navigator.pop(c, false),
                                child: Text(t.commonCancel)),
                            TextButton(
                                onPressed: () => Navigator.pop(c, true),
                                child: Text(t.commonDelete)),
                          ]));
              if (confirmed != true || !context.mounted) return;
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
                      activeReader.removeAnnotation(note.cfi,
                          id: note.id, type: note.type);
                    } else {
                      player?.removeAnnotation(note.cfi,
                          id: note.id, type: note.type);
                    }
                  }
                }
              }
            },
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

    final l = L10n.of(context);
    return SizedBox(
        width: double.infinity,
        child: NoteFilters(
            filter: notifier.contentFilter,
            onChange: notifier.setContentFilter,
            action: TextButton.icon(
              onPressed: () => _showFilterSheet(context, ref),
              icon: Icon(
                  notifier.hasActiveFilters ? Icons.filter_alt : Icons.sort,
                  size: 18),
              label: Text(state.viewSortMode.field == NotesSortField.cfi
                  ? l.notesPageSortChapter
                  : state.viewSortMode.direction == SortDirection.desc
                      ? l.notesLatest
                      : l.notesPageSortTime),
            )));
  }

  Widget _activeFilters(
      BuildContext context, WidgetRef ref, BookNotesState state) {
    final t = L10n.of(context);
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    Widget swatch(String type, String color) {
      final enabled = state.enabledTypeColors.contains('$type#$color');
      final ink = Color(int.parse('0xFF$color'));
      return Semantics(
        label: '#$color',
        checked: enabled,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
                color: enabled
                    ? Theme.of(context).colorScheme.outlineVariant
                    : ink,
                width: enabled ? 1 : 2),
            color: enabled ? ink : null,
          ),
          child: const SizedBox.square(dimension: 13),
        ),
      );
    }

    return Row(children: [
      Expanded(
        child: InkWell(
          onTap:
              state.isSelecting ? null : () => _showFilterSheet(context, ref),
          child: Wrap(spacing: 10, runSpacing: 4, children: [
            for (final type in notesType)
              Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(type.icon,
                    size: 18,
                    semanticLabel: type.type == 'highlight'
                        ? t.contextMenuHighlight
                        : t.contextMenuUnderline),
                const SizedBox(width: 3),
                for (final color in notesColors) swatch(type.type, color),
              ]),
            if (!state.showBookmarks)
              Tooltip(
                  message: t.notesBookmarksHidden,
                  child: const Icon(Icons.bookmark_remove_outlined, size: 18)),
          ]),
        ),
      ),
      if (!state.isSelecting)
        TextButton(
            onPressed: notifier.resetFilters,
            child: Text(t.notesPageFilterReset)),
    ]);
  }

  void _showFilterSheet(BuildContext context, WidgetRef ref) {
    showReaderSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) {
        return Consumer(
          builder: (context, ref, _) {
            final asyncState = ref.watch(bookNotesControllerProvider(book));
            return asyncState.when(
              data: (state) => SafeArea(
                  top: false,
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Wrap(
                          alignment: WrapAlignment.spaceAround,
                          children: [
                            _sortButton(
                              context: context,
                              label: L10n.of(context).notesPageSortTime,
                              field: NotesSortField.createdTime,
                              current: state.viewSortMode,
                              onPressed: () => ref
                                  .read(bookNotesControllerProvider(book)
                                      .notifier)
                                  .toggleViewSort(NotesSortField.createdTime),
                            ),
                            _sortButton(
                              context: context,
                              label: L10n.of(context).notesPageSortChapter,
                              field: NotesSortField.cfi,
                              current: state.viewSortMode,
                              onPressed: () => ref
                                  .read(bookNotesControllerProvider(book)
                                      .notifier)
                                  .toggleViewSort(NotesSortField.cfi),
                            ),
                          ],
                        ),
                        Row(
                          children: [
                            Expanded(
                              child: OutlinedButton.icon(
                                onPressed: () => ref
                                    .read(
                                      bookNotesControllerProvider(book)
                                          .notifier,
                                    )
                                    .toggleShowBookmarks(),
                                icon: Icon(
                                  state.showBookmarks
                                      ? EvaIcons.bookmark
                                      : EvaIcons.bookmark_outline,
                                  color: Theme.of(context).colorScheme.primary,
                                ),
                                label:
                                    Text(L10n.of(context).noteListShowBookmark),
                              ),
                            ),
                          ],
                        ),
                        if (ref
                                .read(
                                    bookNotesControllerProvider(book).notifier)
                                .contentFilter !=
                            NotesContentFilter.comments)
                          for (final type in notesType)
                            _filterRow(context, ref, state, type),
                        const Divider(),
                        Row(
                          children: [
                            ElevatedButton(
                              onPressed: () => ref
                                  .read(bookNotesControllerProvider(book)
                                      .notifier)
                                  .resetFilters(),
                              child:
                                  Text(L10n.of(context).notesPageFilterReset),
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
                                child: Text(L10n.of(context)
                                    .notesPageViewAllNNotes(
                                        state.visibleNotes.length)),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  )),
              loading: () => const SizedBox(
                height: 160,
                child: Center(child: RefreshProgress()),
              ),
              error: (error, stack) => TextButton.icon(
                onPressed: () =>
                    ref.invalidate(bookNotesControllerProvider(book)),
                icon: const Icon(Icons.error_outline),
                label: Text(L10n.of(context).commonRetry),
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
      mainAxisSize: MainAxisSize.min,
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
        padding: EdgeInsets.zero,
        iconSize: 32,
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
          for (final color in notesColors) Expanded(child: colorButton(color)),
        ],
      ),
    );
  }

  Widget _bookNoteItem(
    BuildContext context,
    WidgetRef ref,
    BookNotesState state,
    BookNote bookNote,
    List<BookNote>? discussion,
    DateTime activity,
    bool showJournalDate,
    BookNote? previewPost,
  ) {
    final notifier = ref.read(bookNotesControllerProvider(book).notifier);
    final regionAnchor =
        book.isPdf ? PdfLocator.decodeRegionAnchor(bookNote.cfi) : null;
    final accentColor =
        Color(int.tryParse('0xFF${bookNote.color}') ?? 0xFF66CCFF);
    void openSource() {
      final source = previewPost ?? bookNote;
      if (onOpenSource != null) {
        onOpenSource!(source);
      } else {
        openNoteSource(ref, context, book, source);
      }
    }

    Future<void> openPost(BookNote post) async {
      await openNoteDiscussion(context, book, post, reveal: true);
      if (context.mounted) await notifier.refresh();
    }

    return BookNoteTile(
      note: previewPost ?? bookNote,
      layout: layout,
      posts: discussion?.length,
      journalPosts: layout == NoteLayout.journal ? discussion : null,
      onPostTap: state.isSelecting ? null : openPost,
      activity: activity,
      showJournalDate: showJournalDate,
      onSource: bookNote.isThought && !state.isSelecting ? openSource : null,
      preview: regionAnchor != null
          ? PdfRegionNoteThumbnail(
              compact: layout == NoteLayout.compact,
              book: book,
              region: regionAnchor,
              accentColor: accentColor,
            )
          : null,
      onTap: () async {
        if (state.isSelecting) {
          notifier.toggleSelection(bookNote);
        } else if (bookNote.isThought) {
          await openPost(previewPost ?? bookNote);
        } else {
          openSource();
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
      final notifier = ref.read(bookNotesControllerProvider(book).notifier);
      openNoteDiscussion(context, book, bookNote, edit: true).then((_) {
        if (ref.context.mounted) notifier.refresh();
      });
      return;
    }
    String currentType = bookNote.type;
    String currentColor = bookNote.color;
    String? currentNote = bookNote.readerNote;
    String currentContent = bookNote.content;
    bool isEditingContent = false;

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
                          ? TextFormField(
                              initialValue: currentContent,
                              onChanged: (value) => currentContent = value,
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
                      child: TextFormField(
                        initialValue: currentNote,
                        onChanged: (value) => currentNote = value,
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
                      content: currentContent.trim(),
                      cfi: bookNote.cfi,
                      chapter: bookNote.chapter,
                      type: currentType,
                      color: currentColor,
                      readerNote: (currentNote ?? '').trim(),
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
