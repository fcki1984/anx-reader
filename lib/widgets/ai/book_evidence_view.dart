import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/widgets/markdown/styled_markdown.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/book.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart'
    show showReaderSheet;
import 'package:flutter/material.dart';

class BookEvidenceView extends StatelessWidget {
  const BookEvidenceView(
      {super.key,
      required this.evidence,
      required this.book,
      this.onOpen,
      this.citedNumbers = const {}});

  /// Listed separately from other passages the tools consulted. A source
  /// number here indicates a reference, not verification of the claim.
  final Set<int> citedNumbers;
  final BookEvidence evidence;
  final Future<Book?> Function() book;
  final ValueChanged<BookPassage>? onOpen;

  static Future<void> preview(
    BuildContext context,
    BookCitation citation, {
    required Future<Book?> Function() book,
    ValueChanged<BookPassage>? onOpen,
    ValueChanged<BookPassage>? onQuote,
  }) async {
    final l = L10n.of(context);
    final excerpt = citation.snapshot;
    if (citation.isNote) {
      final match = citation.source == null
          ? await book()
          : await resolveNoteSource(citation.source!);
      final notes = match == null || match.isDeleted
          ? null
          : await bookNoteDao.selectBookNotesByBookId(match.id,
              includeThoughts: true);
      if (!context.mounted) return;
      final matches = notes?.where(citation.matchesNote).toList();
      final note = matches?.length == 1 ? matches!.single : null;
      await showReaderSheet<void>(
        context: context,
        useSafeArea: true,
        showDragHandle: true,
        builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: note == null
                ? Text(l.aiNoteExpired)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                          '[${citation.number}] ${match!.title} · ${note.chapter}',
                          style: Theme.of(ctx).textTheme.titleMedium),
                      if (note.hasThought) ...[
                        const SizedBox(height: 12),
                        Text(
                            note.isAiThought
                                ? l.thoughtAI
                                : note.isThought
                                    ? l.topicNotes
                                    : l.notes,
                            style: Theme.of(ctx).textTheme.labelMedium),
                        StyledMarkdown(
                            data: note.readerNote!, allowRemoteImages: false),
                        const Divider(height: 28),
                      ],
                      SelectableText(note.content),
                    ],
                  ),
          ),
        ),
      );
      return;
    }
    Future<BookPassage?> lookup() async {
      if (excerpt != null && onOpen == null) return null;
      final match = await book();
      if (match == null) return null;
      if (excerpt != null) {
        return BookIndex.instance
            .resolveExcerpt(match, citation.source!.fingerprint, excerpt);
      }
      return BookIndex.instance
          .resolve(match, citation.locator, citation.digest);
    }

    final result = lookup();
    var quoteOnly = false;
    final selected = await showReaderSheet<BookPassage>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: FutureBuilder<BookPassage?>(
                  future: result,
                  builder: (ctx, snapshot) {
                    final loading =
                        snapshot.connectionState != ConnectionState.done;
                    final p = snapshot.data;
                    if (excerpt == null &&
                        (p == null || citation.quote(p) == null)) {
                      return loading
                          ? const LinearProgressIndicator()
                          : Text(l.bookEvidenceMissing);
                    }
                    final theme = Theme.of(ctx);
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (excerpt != null) ...[
                            Text(
                                '[${citation.number}] ${citation.source?.title ?? ''} · ${citation.chapter}',
                                style: theme.textTheme.titleMedium),
                            const SizedBox(height: 12),
                            SelectableText(excerpt,
                                style: theme.textTheme.bodyLarge),
                            if (onOpen != null && p == null)
                              loading
                                  ? const LinearProgressIndicator()
                                  : Text(l.bookEvidenceMissing),
                          ] else if (p != null) ...[
                            Text(
                                citation.source == null
                                    ? p.chapter
                                    : '${citation.source!.title} · ${p.chapter}',
                                style: theme.textTheme.titleMedium),
                            const SizedBox(height: 12),
                            SelectableText.rich(TextSpan(
                                style: theme.textTheme.bodyLarge
                                    ?.copyWith(height: 1.6),
                                children: [
                                  TextSpan(
                                      text:
                                          p.text.substring(0, citation.start)),
                                  TextSpan(
                                      text: citation.quote(p),
                                      style: TextStyle(
                                          backgroundColor: theme
                                              .colorScheme.primaryContainer,
                                          color: theme
                                              .colorScheme.onPrimaryContainer)),
                                  TextSpan(
                                      text: p.text.substring(citation.end)),
                                ])),
                          ],
                          if (p != null)
                            Wrap(alignment: WrapAlignment.end, children: [
                              if (onQuote != null)
                                TextButton.icon(
                                    icon:
                                        const Icon(Icons.add_comment_outlined),
                                    label: Text(l.readerSearchQuestion),
                                    onPressed: () {
                                      quoteOnly = true;
                                      Navigator.pop(ctx, p);
                                    }),
                              if (onOpen != null)
                                TextButton.icon(
                                    icon: const Icon(Icons.menu_book_outlined),
                                    label: Text(l.readerSourcePreview),
                                    onPressed: () async {
                                      final match = await book();
                                      if (match == null || !ctx.mounted) return;
                                      final selected =
                                          await Navigator.push<BookPassage>(
                                              ctx,
                                              MaterialPageRoute(
                                                  builder: (_) => SourceChapter(
                                                      book: match,
                                                      anchor: p,
                                                      fingerprint: citation
                                                          .source
                                                          ?.fingerprint)));
                                      if (ctx.mounted && selected != null) {
                                        Navigator.pop(ctx, selected);
                                      }
                                    }),
                              if (onOpen != null)
                                TextButton.icon(
                                    icon: const Icon(Icons.arrow_forward),
                                    label: Text(l.readerResumeHere),
                                    onPressed: () => Navigator.pop(ctx, p)),
                            ]),
                        ]);
                  }))),
    );
    if (context.mounted && selected != null) {
      (quoteOnly ? onQuote : onOpen)?.call(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);

    final citations = evidence.citations;
    final hasNotes = citations.any((c) => c.isNote);
    final cited = citations.where((c) => citedNumbers.contains(c.number));
    final compact = cited.isEmpty ? citations : cited;
    final visible = hasNotes ? 4 : 8;
    Widget button(BuildContext ctx, BookCitation c) {
      if (!c.isNote && c.source != null) {
        return TopicCitationButton(citation: c);
      }
      final label = [
        if (c.isNote) l.aiSeeNote,
        if (c.source case final source?) source.title,
        c.chapter,
      ].join(' · ');
      return TextButton.icon(
          style: TextButton.styleFrom(
              alignment: Alignment.centerLeft, padding: EdgeInsets.zero),
          icon: Icon(
              c.isNote
                  ? Icons.sticky_note_2_outlined
                  : Icons.format_quote_outlined,
              size: 16),
          onPressed: () => preview(ctx, c, book: book, onOpen: onOpen),
          label: Text('[${c.number}] $label',
              maxLines: 2, overflow: TextOverflow.ellipsis));
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Divider(),
      Text(
          cited.isNotEmpty
              ? l.aiReplyCitedSources
              : hasNotes
                  ? l.notesSourceHeading
                  : citations.first.source != null
                      ? l.topicSource
                      : l.readerSourceList,
          style: Theme.of(context).textTheme.labelMedium),
      for (final c in compact.take(visible)) button(context, c),
      if (citations.length > visible || compact.length < citations.length)
        TextButton.icon(
            icon: const Icon(Icons.list_alt_outlined, size: 16),
            label: Text(l.notesShowSources(citations.length)),
            onPressed: () => showReaderSheet<void>(
                  context: context,
                  useSafeArea: true,
                  showDragHandle: true,
                  builder: (ctx) => SafeArea(
                      child: ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    itemCount: citations.length,
                    itemBuilder: (ctx, i) => button(ctx, citations[i]),
                  )),
                )),
    ]);
  }
}

class TopicCitationButton extends ConsumerWidget {
  const TopicCitationButton({super.key, required this.citation});
  final BookCitation citation;

  static Future<void> preview(
      BuildContext context, WidgetRef ref, BookCitation citation) async {
    final found = resolveTopicBook(citation.source!);
    await BookEvidenceView.preview(context, citation,
        book: () => found,
        onOpen: (p) async {
          var book = await found;
          if (citation.snapshot != null && book != null) {
            // A download can be replaced while the preview is open.
            book = await LibraryExcerpt(
                    book, '${book.id}:${citation.source!.fingerprint}', '', p)
                .currentBook();
            if (context.mounted && book == null) {
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(
                  content: Text(L10n.of(context).bookEvidenceMissing)));
            }
          }
          if (context.mounted && book != null) {
            final resume =
                ref.read(currentReadingProvider.notifier).resumeCitation;
            if (resume != null) {
              resume(book, p);
              return;
            }
            await pushToReadingPage(ref, context, book,
                cfi: p.locator, resumeAtCfi: true, targetText: p.text);
          }
        });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = citation.source!;
    return TextButton.icon(
      style: TextButton.styleFrom(alignment: Alignment.centerLeft),
      icon: const Icon(Icons.format_quote_outlined, size: 17),
      label: Text('[${citation.number}] ${source.title} · ${citation.chapter}',
          maxLines: 2, overflow: TextOverflow.ellipsis),
      onPressed: () => preview(context, ref, citation),
    );
  }
}

/// A text-only chapter view never mounts a second player or publishes progress.
/// The active reader only receives a passage after an explicit selection.
class SourceChapter extends StatefulWidget {
  const SourceChapter(
      {super.key, required this.book, required this.anchor, this.fingerprint});
  final Book book;
  final BookPassage anchor;
  final String? fingerprint;

  @override
  State<SourceChapter> createState() => _SourceChapterState();
}

class _SourceChapterState extends State<SourceChapter> {
  late final _rows = _load();
  final _center = GlobalKey();

  Future<List<BookPassage>> _load() async {
    final index = BookIndex.instance;
    final key = await index.ensure(widget.book);
    if (widget.fingerprint != null &&
        key != '${widget.book.id}:${widget.fingerprint}') {
      return const [];
    }
    return index.chapter(key, widget.anchor.locator);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(widget.anchor.chapter)),
        body: SafeArea(
            child: FutureBuilder<List<BookPassage>>(
                future: _rows,
                builder: (_, snapshot) {
                  if (snapshot.connectionState != ConnectionState.done) {
                    return const LinearProgressIndicator();
                  }
                  final rows = snapshot.data ?? [];
                  final start = rows.indexWhere((p) =>
                      p.locator == widget.anchor.locator &&
                      p.text == widget.anchor.text);
                  if (start < 0) {
                    return Center(child: Text(l.bookEvidenceMissing));
                  }
                  Widget row(int i) {
                    final p = rows[i];
                    return Container(
                        color: i == start
                            ? Theme.of(context).colorScheme.surfaceContainer
                            : null,
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              SelectableText(p.text,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyLarge
                                      ?.copyWith(height: 1.65)),
                              Align(
                                  alignment: AlignmentDirectional.centerEnd,
                                  child: TextButton(
                                      onPressed: () =>
                                          Navigator.pop(context, p),
                                      child: Text(l.readerResumeHere))),
                            ]));
                  }

                  return CustomScrollView(center: _center, slivers: [
                    SliverList.builder(
                        itemCount: start,
                        itemBuilder: (_, i) => row(start - i - 1)),
                    SliverList.builder(
                        key: _center,
                        itemCount: rows.length - start,
                        itemBuilder: (_, i) => row(start + i)),
                  ]);
                })));
  }
}
