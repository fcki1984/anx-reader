import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/ai_reading_context.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/widgets/reading_page/semantic_index.dart'
    show semanticStatusMessage;
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';

import 'book_evidence_view.dart';

Future<AiReadingQuoteContext?> showBookLookup(BuildContext context, Book book,
        {required ValueChanged<BookPassage> onOpen, bool allowQuote = true}) =>
    showReaderSheet<AiReadingQuoteContext>(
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
                allowQuote: allowQuote,
                onOpen: (p) {
                  Navigator.pop(ctx);
                  onOpen(p);
                })),
      )),
    );

class BookLookup extends StatefulWidget {
  const BookLookup(
      {super.key,
      required this.book,
      required this.onOpen,
      this.allowQuote = true});
  final Book book;
  final ValueChanged<BookPassage> onOpen;
  final bool allowQuote;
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
  SemanticStatus? _status;
  int _check = 0;

  @override
  void initState() {
    super.initState();
    LocalIndex.instance.addListener(_indexChanged);
    VectorJobs.instance.addListener(_indexChanged);
    _checkAvailability();
  }

  void _indexChanged() {
    if (!LocalIndex.instance.busy && !VectorJobs.instance.running) {
      _checkAvailability();
    }
  }

  Future<void> _checkAvailability() async {
    final check = ++_check;
    final status = (await ReaderMatches.semanticIndex(widget.book)).status;
    if (!mounted || check != _check || _status == status) return;
    setState(() {
      _status = status;
      if (status != SemanticStatus.ready &&
          _mode == ReaderSearchMode.semantic) {
        _reset();
        _mode = ReaderSearchMode.keyword;
      }
    });
  }

  @override
  void dispose() {
    LocalIndex.instance.removeListener(_indexChanged);
    VectorJobs.instance.removeListener(_indexChanged);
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
        if (_mode == ReaderSearchMode.semantic) _checkAvailability();
        _error = e is NoBookText
            ? l.bookNoText
            : _mode == ReaderSearchMode.semantic
                ? l.bookVectorError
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
        onQuote: !widget.allowQuote || !EnvVar.enableAIFeature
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
    final result = _matches;
    final reason = semanticStatusMessage(l, _status);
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
                    enabled: _status == SemanticStatus.ready,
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
          if (reason != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(reason, style: Theme.of(context).textTheme.bodySmall),
            ),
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
