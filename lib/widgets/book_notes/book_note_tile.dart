import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/models/thought_thread.dart';
import 'package:anx_reader/widgets/book_notes/thought_sheet.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

Future<void> openNoteDiscussion(BuildContext context, Book book, BookNote note,
        {bool edit = false, bool reveal = false}) =>
    showThoughts(
        context,
        book,
        AiReadingQuoteContext(
          selectedText: note.content,
          bookTitle: book.title,
          bookId: book.id,
          chapterTitle: note.chapter,
          cfi: note.cfi,
        ),
        allowAI: true,
        edit: edit && !note.isAiThought ? note : null,
        revealPost: reveal ? note.id : null);

class NoteFilters extends StatelessWidget {
  const NoteFilters(
      {super.key,
      required this.filter,
      required this.onChange,
      required this.action});
  final NotesContentFilter filter;
  final ValueChanged<NotesContentFilter> onChange;
  final Widget action;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final colors = Theme.of(context).colorScheme;
    return Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(children: [
            for (final option in NotesContentFilter.values)
              Semantics(
                  selected: option == filter,
                  child: TextButton(
                      style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          foregroundColor: option == filter
                              ? colors.primary
                              : colors.onSurfaceVariant),
                      onPressed: () => onChange(option),
                      child: DecoratedBox(
                          decoration: BoxDecoration(
                              border: Border(
                                  bottom: BorderSide(
                                      width: 2,
                                      color: option == filter
                                          ? colors.primary
                                          : Colors.transparent))),
                          child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 5),
                              child: Text(
                                  switch (option) {
                                    NotesContentFilter.all => t.notesFilterAll,
                                    NotesContentFilter.comments =>
                                      t.notesFilterComments,
                                    NotesContentFilter.annotations =>
                                      t.notesFilterAnnotations,
                                  },
                                  style: TextStyle(
                                      fontWeight: option == filter
                                          ? FontWeight.bold
                                          : FontWeight.normal)))))),
          ]),
          action,
        ]);
  }
}

class BookNoteTile extends StatelessWidget {
  const BookNoteTile({
    super.key,
    required this.note,
    this.onTap,
    this.onLongPress,
    this.trailing,
    this.preview,
    this.backgroundColor,
    this.margin = const EdgeInsets.only(bottom: 10),
    this.layout = NoteLayout.cards,
    this.bookTitle,
    this.onBook,
    this.onSource,
    this.posts,
    this.journalPosts,
    this.onPostTap,
    this.activity,
  });

  final BookNote note;
  final VoidCallback? onTap, onLongPress, onBook, onSource;
  final Widget? trailing, preview;
  final Color? backgroundColor;
  final EdgeInsetsGeometry margin;
  final NoteLayout layout;
  final String? bookTitle;
  final int? posts;
  final List<BookNote>? journalPosts;
  final ValueChanged<BookNote>? onPostTap;
  final DateTime? activity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final card = layout == NoteLayout.cards;
    final compact = layout == NoteLayout.compact;
    final journal = layout == NoteLayout.journal;
    final meta =
        theme.textTheme.bodySmall!.copyWith(color: colors.onSurfaceVariant);
    final date = (activity ?? note.createTime ?? note.updateTime).toLocal();
    final locales = Localizations.localeOf(context).toLanguageTag();
    final ink =
        Color(int.tryParse('0xff${note.color}') ?? colors.primary.toARGB32());
    final comment = note.readerNote?.trim() ?? '';
    final isMark = !note.isThought && note.type != 'bookmark';
    final t = L10n.of(context);
    final author = note.isAiThought ? t.thoughtAI : t.readerSelf;
    final textStyle = theme.textTheme.bodyLarge!.copyWith(
        color: colors.onSurface,
        height: journal ? 1.8 : 1.55,
        fontFamily: journal ? 'SourceHanSerif' : null,
        fontSize: journal ? 18 : (compact ? 16 : 17),
        fontWeight: journal ? FontWeight.normal : FontWeight.w500);
    final radius = BorderRadius.circular(card ? 16 : 0);
    final source = Text(note.content,
        maxLines: journal
            ? null
            : comment.isNotEmpty
                ? (compact ? 1 : 2)
                : (compact ? 3 : 5),
        overflow: journal ? null : TextOverflow.ellipsis,
        style: comment.isEmpty
            ? textStyle.copyWith(
                backgroundColor: isMark && note.type != 'underline'
                    ? ink.withValues(alpha: .21)
                    : null,
                decoration:
                    note.type == 'underline' ? TextDecoration.underline : null,
                decorationColor: ink,
                decorationThickness: 2)
            : theme.textTheme.bodyMedium!.copyWith(
                fontSize: journal
                    ? 16
                    : compact
                        ? 13
                        : 14,
                height: journal ? 1.8 : 1.55,
                color: colors.onSurfaceVariant));
    final body =
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (journal && journalPosts != null) ...[
        source,
        for (final row in ThoughtThread(journalPosts!).visible({}))
          Padding(
            padding: EdgeInsetsDirectional.only(
                start: row.depth > 0 ? 14 : 0, top: 14),
            child: InkWell(
              onTap: onPostTap == null ? null : () => onPostTap!(row.post),
              onLongPress: onLongPress,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                      '${row.number} · ${row.post.isAiThought ? t.thoughtAI : t.readerSelf}',
                      style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.primary, fontWeight: FontWeight.w600)),
                  Text(row.post.readerNote ?? '', style: textStyle),
                  if (row.post.reference case final passage?)
                    NoteReferenceTile(passage),
                ],
              ),
            ),
          ),
      ] else if (comment.isNotEmpty) ...[
        Row(children: [
          Icon(
              note.isAiThought
                  ? Icons.auto_awesome_outlined
                  : Icons.person_outline,
              size: 16,
              color: colors.primary),
          const SizedBox(width: 5),
          Flexible(
              child: Text(author,
                  style: theme.textTheme.labelMedium?.copyWith(
                      color: colors.primary, fontWeight: FontWeight.w600))),
        ]),
        SizedBox(height: compact ? 3 : 6),
        Text(comment,
            style: textStyle.copyWith(
                fontSize: compact ? 16 : 18,
                fontWeight: journal ? FontWeight.w500 : FontWeight.w600),
            maxLines: journal ? null : (compact ? 3 : 6),
            overflow: journal ? null : TextOverflow.ellipsis),
        SizedBox(height: compact ? 4 : 9),
        Container(
            decoration: BoxDecoration(
                color: card ? colors.surfaceContainerLow : null,
                borderRadius: card
                    ? const BorderRadius.horizontal(right: Radius.circular(9))
                    : null,
                border: journal
                    ? null
                    : BorderDirectional(
                        start: BorderSide(
                            color: isMark ? ink : colors.primary, width: 2.5))),
            padding: EdgeInsets.symmetric(
                horizontal: journal ? 0 : 10, vertical: card ? 7 : 0),
            child: source),
      ] else
        source,
      if (!journal || journalPosts == null)
        if (note.reference case final passage?) NoteReferenceTile(passage),
      if (preview != null) preview!,
      SizedBox(height: compact ? 4 : 9),
      if (journal) const Divider(height: 12),
      if (bookTitle != null)
        InkWell(
            onTap: onBook,
            child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(bookTitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: meta))),
      Row(children: [
        if (note.type == 'bookmark')
          Icon(Icons.bookmark, size: 15, color: colors.primary),
        Expanded(
            child: Text(note.chapter,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: meta)),
        if (posts != null) ...[
          Icon(Icons.chat_bubble_outline, size: 14, color: meta.color),
          Text(' $posts  ', style: meta),
        ],
        Text(
            DateFormat(
                    journal || bookTitle != null
                        ? 'HH:mm'
                        : date.year == DateTime.now().year
                            ? 'MM/dd HH:mm'
                            : 'yyyy/MM/dd',
                    locales)
                .format(date),
            style: meta),
        if (onSource != null)
          IconButton(
              onPressed: onSource,
              tooltip: L10n.of(context).notesOpenSource,
              icon: const Icon(Icons.menu_book_outlined, size: 17),
              visualDensity: VisualDensity.compact),
      ]),
    ]);
    return Padding(
        padding: card ? margin : EdgeInsets.zero,
        child: Material(
            color: backgroundColor ??
                (card ? colors.surfaceContainerLowest : Colors.transparent),
            shape: card
                ? RoundedRectangleBorder(
                    borderRadius: radius,
                    side: BorderSide(
                        color: colors.outlineVariant.withValues(alpha: .7)))
                : Border(
                    bottom: BorderSide(
                        color: colors.outlineVariant.withValues(alpha: .65))),
            child: InkWell(
              onTap: onTap,
              onLongPress: onLongPress,
              onSecondaryTap: onLongPress,
              borderRadius: radius,
              child: Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: card ? 14 : 4,
                      vertical: compact ? 10 : (journal ? 21 : 13)),
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (journal) ...[
                          Container(
                              decoration: BoxDecoration(
                                  border: Border(
                                      top: BorderSide(
                                          color: colors.primary, width: 2))),
                              padding: const EdgeInsets.only(top: 5),
                              child: Column(children: [
                                Text(DateFormat('dd', locales).format(date),
                                    style: theme.textTheme.headlineSmall
                                        ?.copyWith(color: colors.primary)),
                                Text(DateFormat.MMM(locales).format(date),
                                    style: meta),
                                if (date.year != DateTime.now().year)
                                  Text('${date.year}', style: meta),
                              ])),
                          const SizedBox(width: 13),
                        ],
                        Expanded(child: body),
                        if (trailing != null) trailing!,
                      ])),
            )));
  }
}
