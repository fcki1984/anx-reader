import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:flutter/material.dart';

import 'book_evidence_view.dart';
import 'reading_questions.dart';

typedef ReadingComparison = ({BookNote note, AiReadingQuoteContext current});

Future<AiReadingQuoteContext?> showBookLookup(BuildContext context, Book book,
        {required ValueChanged<BookPassage> onOpen,
        ReadingComparison? comparison}) =>
    showModalBottomSheet<AiReadingQuoteContext>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 720),
      builder: (ctx) => SafeArea(
          child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
        child: FractionallySizedBox(
            heightFactor: .78,
            child: BookLookup(
                book: book,
                comparison: comparison,
                onOpen: (p) {
                  Navigator.pop(ctx);
                  onOpen(p);
                })),
      )),
    );

class BookLookup extends StatefulWidget {
  const BookLookup(
      {super.key, required this.book, required this.onOpen, this.comparison});
  final Book book;
  final ValueChanged<BookPassage> onOpen;
  final ReadingComparison? comparison;
  @override
  State<BookLookup> createState() => _BookLookupState();
}

class _BookLookupState extends State<BookLookup> {
  final _query = TextEditingController();
  var _mode = ReaderSearchMode.keyword;
  ReaderMatches? _matches;
  String? _error;
  bool _busy = false;
  int _revision = 0;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  void _reset() {
    _revision++;
    _matches = null;
    _error = null;
    _busy = false;
  }

  Future<void> _submit({bool more = false}) async {
    if (_query.text.trim().isEmpty || _busy) return;
    final l = L10n.of(context);
    FocusScope.of(context).unfocus();
    final revision = ++_revision;
    setState(() {
      if (!more) _matches = null;
      _busy = true;
      _error = null;
    });
    try {
      final result = more
          ? _matches!
          : await ReaderMatches.find(widget.book, _query.text, _mode);
      if (more) await result.more();
      if (mounted && revision == _revision) _matches = result;
    } catch (e) {
      if (mounted && revision == _revision) {
        _error = e is NoBookText
            ? l.bookNoText
            : _mode == ReaderSearchMode.semantic
                ? l.readerLocalMissing
                : l.commonFailed;
      }
    } finally {
      if (mounted && revision == _revision) setState(() => _busy = false);
    }
  }

  void _preview(BookPassage p) {
    final query = _query.text.trim();
    final offset = _mode == ReaderSearchMode.keyword
        ? p.text.toLowerCase().indexOf(query.toLowerCase())
        : -1;
    final citation = BookCitation(
        number: 1,
        locator: p.locator,
        digest: BookCitation.hash(p),
        chapter: p.chapter,
        start: offset < 0 ? 0 : offset,
        end: offset < 0
            ? p.text.length
            : (offset + query.length).clamp(0, p.text.length));
    BookEvidenceView.preview(context, citation,
        book: () async => widget.book,
        onOpen: widget.onOpen,
        onQuote: !EnvVar.enableAIFeature
            ? null
            : (passage) {
                Navigator.pop(
                    context,
                    AiReadingQuoteContext(
                        bookId: widget.book.id,
                        bookTitle: widget.book.title,
                        chapterTitle: passage.chapter,
                        cfi: passage.locator,
                        selectedText: passage.text));
              });
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final pair = widget.comparison;
    if (pair != null) {
      return ListView(
          padding: const EdgeInsets.symmetric(horizontal: 20),
          children: [
            Text(l.bookCompare, style: Theme.of(context).textTheme.titleLarge),
            for (final (chapter, text) in [
              (pair.note.chapter, pair.note.content),
              (pair.current.chapterTitle ?? '', pair.current.selectedText ?? '')
            ])
              ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(chapter),
                  subtitle: SelectableText(text)),
            TextButton.icon(
                icon: const Icon(Icons.edit_note_outlined),
                label: Text(l.readingQuestionReflection),
                onPressed: () => showReadingQuestions(context, widget.book,
                    reflectOn: pair.note,
                    onOpenSource: () => Navigator.pop(context))),
            if (EnvVar.enableAIFeature)
              FilledButton(
                  onPressed: () => Navigator.pop(
                      context,
                      AiReadingQuoteContext(
                          bookId: widget.book.id,
                          bookTitle: widget.book.title,
                          selectedText: [
                            pair.note.chapter,
                            pair.note.content,
                            pair.current.chapterTitle,
                            pair.current.selectedText
                          ].whereType<String>().join('\n'))),
                  child: Text(l.readerSearchQuestion)),
          ]);
    }
    final result = _matches;
    return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child:
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          TextField(
              controller: _query,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: (_) => setState(_reset),
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                  hintText: l.readerFind,
                  suffixIcon: IconButton(
                      tooltip: l.readerFind,
                      icon: const Icon(Icons.search),
                      onPressed: _busy ? null : () => _submit()))),
          const SizedBox(height: 8),
          SegmentedButton<ReaderSearchMode>(
              segments: [
                ButtonSegment(
                    value: ReaderSearchMode.keyword,
                    label: Text(l.embeddingKeywords)),
                ButtonSegment(
                    value: ReaderSearchMode.semantic,
                    label: Text(l.bookSemantic)),
              ],
              selected: {
                _mode
              },
              onSelectionChanged: (choice) {
                setState(() {
                  _reset();
                  _mode = choice.single;
                });
                _submit();
              }),
          if (_busy) const LinearProgressIndicator(),
          Expanded(
              child: ListView.builder(
                  key: ValueKey((_mode, result)),
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: _error != null ||
                          result == null ||
                          result.passages.isEmpty
                      ? 1
                      : result.passages.length + (result.hasMore ? 1 : 0),
                  itemBuilder: (_, i) {
                    if (_error != null ||
                        result == null ||
                        result.passages.isEmpty) {
                      return Padding(
                          padding: const EdgeInsets.all(14),
                          child: Text(_error ??
                              (result == null ? '' : l.bookNoMatches)));
                    }
                    if (i == result.passages.length)
                      return TextButton(
                          onPressed: _busy ? null : () => _submit(more: true),
                          child: Text(l.more));
                    final p = result.passages[i];
                    final match = p.text
                        .toLowerCase()
                        .indexOf(_query.text.trim().toLowerCase());
                    return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(p.chapter,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text(
                            match > 26
                                ? '…${p.text.substring(match - 26)}'
                                : p.text,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis),
                        onTap: () => _preview(p));
                  })),
        ]));
  }
}
