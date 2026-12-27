import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/widgets/book_notes/note_reference.dart';
import 'package:anx_reader/widgets/book_notes/note_list_view.dart';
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
    this.showJournalDate = true,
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
  final bool showJournalDate;
  final ValueChanged<BookNote>? onPostTap;
  final DateTime? activity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final card = layout == NoteLayout.cards;
    final compact = layout == NoteLayout.compact;
    final journal = layout == NoteLayout.journal;
    final meta = theme.textTheme.bodySmall!.copyWith(
      fontSize: compact ? 12 : 13,
      color: colors.onSurfaceVariant,
    );
    final date = (activity ?? note.createTime ?? note.updateTime).toLocal();
    final locale = Localizations.localeOf(context).toLanguageTag();
    final ink = Prefs().eInkMode
        ? colors.onSurface
        : Color(int.tryParse('0xff${note.color}') ?? colors.primary.toARGB32());
    final comment = note.readerNote?.trim() ?? '';
    final isMark = !note.isThought && note.type != 'bookmark';
    final t = L10n.of(context);
    final textStyle = theme.textTheme.bodyLarge!.copyWith(
      color: colors.onSurface,
      height: journal ? 1.75 : (compact ? 1.35 : 1.55),
      fontFamily: journal ? 'SourceHanSerif' : null,
      fontSize: journal ? 18 : (compact ? 16 : 17),
      fontWeight: journal ? FontWeight.normal : FontWeight.w500,
    );
    final authorStyle = theme.textTheme.labelMedium?.copyWith(
      color: colors.primary,
      fontSize: compact ? 12 : 13,
      fontWeight: FontWeight.w600,
    );
    final radius = BorderRadius.circular(card ? 14 : 0);
    final source = Text(note.content,
        maxLines: journal
            ? null
            : comment.isNotEmpty
                ? (compact ? 1 : 2)
                : (compact ? 2 : 5),
        overflow: journal ? null : TextOverflow.ellipsis,
        style: comment.isEmpty
            ? textStyle.copyWith(
                backgroundColor: isMark && note.type != 'underline'
                    ? ink.withValues(alpha: .19)
                    : null,
                decoration:
                    note.type == 'underline' ? TextDecoration.underline : null,
                decorationColor: ink,
                decorationThickness: 2)
            : theme.textTheme.bodyMedium!.copyWith(
                fontSize: journal ? 16 : (compact ? 13 : 14),
                height: journal ? 1.65 : (compact ? 1.35 : 1.5),
                color: colors.onSurfaceVariant));

    void openSource() {
      NoteListView.remember(context);
      onSource!();
    }

    Widget quote() {
      final excerpt = Container(
        decoration: BoxDecoration(
          color: card ? colors.surface : null,
          borderRadius: card
              ? const BorderRadiusDirectional.horizontal(
                  end: Radius.circular(8))
              : null,
          border: BorderDirectional(
              start:
                  BorderSide(color: isMark ? ink : colors.primary, width: 2)),
        ),
        padding: EdgeInsetsDirectional.fromSTEB(
            compact ? 7 : 10, card ? 8 : 0, card ? 8 : 0, card ? 8 : 0),
        child: Row(children: [
          Expanded(child: source),
          if (onSource != null) ...[
            const SizedBox(width: 8),
            Icon(Icons.menu_book_outlined, size: 17, color: colors.primary),
          ],
        ]),
      );
      if (onSource == null) return excerpt;
      return Tooltip(
        message: t.notesOpenSource,
        child: InkWell(
          onTap: openSource,
          onLongPress: onLongPress,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: compact ? 32 : 44),
            child: Align(
                alignment: AlignmentDirectional.centerStart, child: excerpt),
          ),
        ),
      );
    }

    final byBook = bookTitle != null;
    final bookLink = byBook
        ? InkWell(
            onTap: onBook,
            child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 3),
                child: Text(bookTitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: meta.copyWith(color: colors.primary))))
        : null;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (journal && journalPosts != null) ...[
          for (final row in ThoughtThread(journalPosts!).visible({}))
            Padding(
              padding: EdgeInsetsDirectional.only(
                  start: row.depth > 0 ? 14 : 0, bottom: 12),
              child: InkWell(
                onTap: onPostTap == null ? null : () => onPostTap!(row.post),
                onLongPress: onLongPress,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                        '${row.number} · ${row.post.isAiThought ? t.thoughtAI : t.readerSelf}',
                        style: authorStyle),
                    Text(row.post.readerNote ?? '', style: textStyle),
                    if (row.post.reference case final passage?)
                      NoteReferenceTile(passage),
                  ],
                ),
              ),
            ),
          quote(),
        ] else if (comment.isNotEmpty) ...[
          Row(children: [
            if (!compact) ...[
              Icon(
                  note.isAiThought
                      ? Icons.auto_awesome_outlined
                      : Icons.person_outline,
                  size: 16,
                  color: colors.primary),
              const SizedBox(width: 5),
            ],
            Flexible(
                child: Text(note.isAiThought ? t.thoughtAI : t.readerSelf,
                    style: authorStyle)),
          ]),
          SizedBox(height: compact ? 2 : 6),
          Text(comment,
              style: textStyle.copyWith(
                  fontSize: compact ? 16 : 18,
                  fontWeight: journal ? FontWeight.w500 : FontWeight.w600),
              maxLines: journal ? null : (compact ? 2 : 6),
              overflow: journal ? null : TextOverflow.ellipsis),
          SizedBox(height: compact ? 2 : 9),
          quote(),
        ] else
          source,
        if (!journal || journalPosts == null)
          if (note.reference case final passage?) NoteReferenceTile(passage),
        if (preview != null) preview!,
        SizedBox(height: compact ? 2 : 9),
        if (!compact && bookLink != null) bookLink,
        Row(children: [
          if (note.type == 'bookmark')
            Icon(Icons.bookmark, size: 15, color: colors.primary),
          Expanded(
              child: compact && bookLink != null
                  ? bookLink
                  : Text(note.chapter,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: meta)),
          if (posts != null && journalPosts == null) ...[
            Icon(Icons.chat_bubble_outline, size: 14, color: meta.color),
            Text(' $posts  ', style: meta),
          ],
          if (!journal)
            Text(
                DateFormat(
                        byBook
                            ? 'HH:mm'
                            : date.year == DateTime.now().year
                                ? 'MM/dd HH:mm'
                                : 'yyyy/MM/dd',
                        locale)
                    .format(date),
                style: meta),
        ]),
      ],
    );
    final content = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [Expanded(child: body), if (trailing != null) trailing!],
    );
    return Padding(
      padding: card ? margin : EdgeInsets.zero,
      child: Material(
        color: backgroundColor ??
            (card ? colors.surfaceContainer : Colors.transparent),
        shape: card
            ? RoundedRectangleBorder(
                borderRadius: radius,
                side: BorderSide(color: colors.outlineVariant))
            : compact
                ? Border(
                    bottom:
                        BorderSide(width: .75, color: colors.outlineVariant))
                : null,
        child: InkWell(
          onTap: onTap == null || note.isThought || trailing != null
              ? onTap
              : () {
                  NoteListView.remember(context);
                  onTap!();
                },
          onLongPress: onLongPress,
          onSecondaryTap: onLongPress,
          borderRadius: radius,
          child: journal
              ? _JournalEntry(
                  date: date, showDate: showJournalDate, child: content)
              : Padding(
                  padding: EdgeInsets.symmetric(
                      horizontal: card ? 16 : 4, vertical: compact ? 8 : 14),
                  child: content),
        ),
      ),
    );
  }
}

/// Drawing the rail behind the row lets the text determine its height in a
/// single layout pass, even for long discussions and large system fonts.
class _JournalEntry extends StatelessWidget {
  const _JournalEntry({
    required this.date,
    required this.showDate,
    required this.child,
  });
  final DateTime date;
  final bool showDate;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final width =
        MediaQuery.textScalerOf(context).scale(13).clamp(13, 20).toDouble() * 4;
    final meta = theme.textTheme.bodySmall!
        .copyWith(fontSize: 12, color: colors.onSurfaceVariant);
    return Stack(children: [
      PositionedDirectional(
          top: 0,
          bottom: 0,
          start: width + 7.5,
          child: ColoredBox(
              color: colors.outlineVariant, child: const SizedBox(width: 1))),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 15),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
                width: width,
                child: Column(children: [
                  if (showDate) ...[
                    Text(DateFormat('dd', locale).format(date),
                        style: theme.textTheme.headlineSmall?.copyWith(
                            height: 1.05,
                            color: colors.primary,
                            fontWeight: FontWeight.w600)),
                    Text(DateFormat.MMM(locale).format(date), style: meta),
                    if (date.year != DateTime.now().year)
                      Text('${date.year}', style: meta),
                    const SizedBox(height: 4),
                  ],
                  Text(DateFormat('HH:mm', locale).format(date), style: meta),
                ])),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 6, 12, 0),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: showDate ? colors.primary : colors.surface,
                  shape: BoxShape.circle,
                  border: Border.all(color: colors.primary, width: 1.5),
                ),
                child: const SizedBox.square(dimension: 8),
              ),
            ),
            Expanded(child: child),
          ],
        ),
      ),
    ]);
  }
}
