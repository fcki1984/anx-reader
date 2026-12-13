import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/page/thematic_reading_page.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/library_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class LibraryResults extends ConsumerStatefulWidget {
  const LibraryResults(
      {super.key,
      required this.job,
      required this.selection,
      required this.semantic,
      required this.onSemantic,
      required this.onSubmit,
      required this.onStop});

  final LibrarySearch? job;
  final LibrarySelection selection;
  final bool semantic;
  final ValueChanged<bool> onSemantic;
  final VoidCallback? onSubmit;
  final VoidCallback onStop;

  @override
  ConsumerState<LibraryResults> createState() => _LibraryResultsState();
}

class _LibraryResultsState extends ConsumerState<LibraryResults> {
  LibrarySelection get selection => widget.selection;
  L10n get l => L10n.of(context);
  bool _opening = false;

  void _message(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _open(LibraryExcerpt hit) async {
    if (_opening) return;
    _opening = true;
    try {
      final current = await hit.currentBook();
      if (!mounted || widget.job?.query != hit.query) return;
      if (current == null) {
        _message(l.topicChanged);
        return;
      }
      widget.onStop();
      await pushToReadingPage(ref, context, current, cfi: hit.passage.locator);
    } finally {
      _opening = false;
    }
  }

  void _toggle(LibraryExcerpt hit) {
    if (!selection.toggle(hit)) _message(l.libraryLimit);
    setState(() {});
  }

  void _review() {
    FocusScope.of(context).unfocus();
    showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        builder: (ctx) => StatefulBuilder(
            builder: (ctx, refresh) => SafeArea(
                    child: ConstrainedBox(
                  constraints: BoxConstraints(
                      maxHeight: MediaQuery.sizeOf(ctx).height * .72),
                  child: ListView(
                      shrinkWrap: true,
                      padding: const EdgeInsets.all(16),
                      children: [
                        Text(l.libraryLimit,
                            style: Theme.of(ctx).textTheme.bodySmall),
                        for (final hit in selection.items)
                          ListTile(
                              contentPadding: EdgeInsets.zero,
                              title: Text(hit.book.title,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: _excerpt(hit),
                              trailing: IconButton(
                                  icon: const Icon(Icons.remove_circle_outline),
                                  tooltip: MaterialLocalizations.of(ctx)
                                      .deleteButtonTooltip,
                                  onPressed: () {
                                    _toggle(hit);
                                    if (selection.bookCount == 0) {
                                      Navigator.pop(ctx);
                                    } else {
                                      refresh(() {});
                                    }
                                  })),
                      ]),
                ))));
  }

  void _compare() {
    FocusScope.of(context).unfocus();
    widget.onStop();
    final draft = selection.draft();
    Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => ThematicReadingPage(record: draft, fromLibrary: true)));
  }

  void _skipped(LibrarySearch job) {
    final entries = job.skipped.entries.toList();
    showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        builder: (ctx) => SafeArea(
            child: ListView.builder(
                shrinkWrap: true,
                itemCount: entries.length,
                itemBuilder: (_, i) => ListTile(
                      title: Text(entries[i].key.title,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      subtitle: Text(switch (entries[i].value) {
                        LibrarySkip.missing => l.libraryMissing,
                        LibrarySkip.empty => l.libraryNoText,
                        LibrarySkip.format => l.libraryFormat,
                        LibrarySkip.failed => l.libraryFailed,
                      }),
                    ))));
  }

  Widget _excerpt(LibraryExcerpt hit) {
    final text = hit.passage.text;
    final match =
        RegExp(RegExp.escape(hit.query), caseSensitive: false, unicode: true)
            .firstMatch(text);
    if (match == null) {
      return Text(text, maxLines: 4, overflow: TextOverflow.ellipsis);
    }
    final prefix =
        text.substring(0, match.start).characters.takeLast(16).toString();
    final colors = Theme.of(context).colorScheme;
    return Text.rich(
        TextSpan(children: [
          if (prefix.length < match.start) const TextSpan(text: '…'),
          TextSpan(text: prefix),
          TextSpan(
              text: match[0],
              style: TextStyle(
                  backgroundColor: colors.primaryContainer,
                  color: colors.onPrimaryContainer,
                  fontWeight: FontWeight.bold)),
          TextSpan(text: text.substring(match.end)),
        ]),
        maxLines: 4,
        overflow: TextOverflow.ellipsis);
  }

  Widget _passage(LibraryExcerpt hit) => Row(children: [
        Expanded(
            child: Semantics(
                hint: l.libraryOpen,
                button: true,
                child: InkWell(
                    onTap: () => _open(hit),
                    child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(hit.passage.chapter,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .labelMedium
                                      ?.copyWith(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .primary)),
                              const SizedBox(height: 4),
                              _excerpt(hit),
                            ]))))),
        Checkbox(
            value: selection.contains(hit),
            onChanged: (_) => _toggle(hit),
            semanticLabel: l.topicRead),
      ]);

  Future<void> _more(LibraryBookHits group) async {
    final load = group.more();
    setState(() {});
    try {
      await load;
    } catch (_) {
      if (mounted && widget.job?.results.contains(group) == true) {
        _message(l.topicChanged);
      }
    }
    if (mounted) setState(() {});
  }

  Widget _card(List<LibraryExcerpt> hits, [LibraryBookHits? group]) =>
      Card.filled(
          margin: const EdgeInsets.only(bottom: 12),
          child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 4, 4),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(children: [
                      Expanded(
                          child: Text(hits.first.book.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleMedium)),
                      if (group != null)
                        Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            child: Text(l.libraryCount(group.count),
                                style:
                                    Theme.of(context).textTheme.labelMedium)),
                    ]),
                    for (final hit in hits) _passage(hit),
                    if (group != null && group.nextCount > 0)
                      TextButton.icon(
                          onPressed: group.loading ? null : () => _more(group),
                          icon: const Icon(Icons.expand_more),
                          label: Text(l.libraryMore(group.nextCount))),
                  ])));

  Widget _summary(LibrarySearch job) {
    if (job.failed) return Text(l.librarySearchError);
    final style = Theme.of(context).textTheme.bodySmall;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (job.running) ...[
        LinearProgressIndicator(
            value: job.total == 0 ? null : job.done / job.total),
        Text(job.active?.title ?? '',
            style: style, maxLines: 1, overflow: TextOverflow.ellipsis),
      ],
      if (job.stopped) Text(l.libraryStopped, style: style),
      Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(l.libraryProgress(job.done, job.total), style: style),
            if (job.skipped.isNotEmpty)
              TextButton(
                  onPressed: () => _skipped(job),
                  child: Text(l.librarySkipped(job.skipped.length))),
          ]),
      if (job.semantic && !job.running)
        if (job.semanticBooks > 0)
          Text(l.libraryCoverage(job.semanticBooks), style: style)
        else if (!job.stopped) ...[
          Text(l.libraryFallback, style: style),
          Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) => const EmbeddingSettingsPage())),
                  child: Text(l.embeddingSettingsTitle))),
        ],
      const SizedBox(height: 12),
      if (job.results.isNotEmpty)
        Text(l.libraryMatches(job.results.length, job.count),
            style: Theme.of(context).textTheme.titleSmall)
      else if (!job.running && !job.stopped)
        Text(job.done == job.skipped.length
            ? l.topicNoBooks
            : l.libraryNoMatches),
      const SizedBox(height: 12),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final job = widget.job;
    final running = job?.running ?? false;
    return SafeArea(
        child: Center(
            child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: Column(children: [
                  Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                      child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Flexible(
                                child: FilterChip(
                                    label: Text(l.librarySemantic,
                                        overflow: TextOverflow.ellipsis),
                                    tooltip: l.librarySemanticHint,
                                    selected: widget.semantic,
                                    onSelected:
                                        running ? null : widget.onSemantic)),
                            const SizedBox(width: 8),
                            if (running)
                              OutlinedButton(
                                  onPressed: widget.onStop,
                                  child: Text(l.libraryStop))
                            else
                              FilledButton.icon(
                                  onPressed: widget.onSubmit,
                                  icon: const Icon(Icons.search, size: 18),
                                  label: Text(l.contextMenuSearch)),
                          ])),
                  Expanded(
                      child: CustomScrollView(
                          key: ObjectKey(job),
                          keyboardDismissBehavior:
                              ScrollViewKeyboardDismissBehavior.onDrag,
                          slivers: [
                        SliverPadding(
                            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                            sliver: SliverToBoxAdapter(
                                child: job == null
                                    ? Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                            Text(l.libraryHint),
                                            const SizedBox(height: 12),
                                            if (widget.semantic)
                                              Text(l.librarySemanticHint),
                                            Text(l.libraryHow,
                                                style: Theme.of(context)
                                                    .textTheme
                                                    .bodySmall),
                                          ])
                                    : _summary(job))),
                        if (job != null) ...[
                          SliverPadding(
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 16),
                              sliver: SliverList.builder(
                                  itemCount: job.results.length,
                                  itemBuilder: (_, i) => _card(
                                      job.results[i].shown, job.results[i]))),
                          if (!running && job.related.isNotEmpty)
                            SliverPadding(
                                padding: const EdgeInsets.all(16),
                                sliver: SliverList.list(children: [
                                  Text(l.librarySimilar,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall),
                                  const SizedBox(height: 12),
                                  for (final hit in job.related)
                                    _card([hit.excerpt]),
                                ])),
                        ],
                      ])),
                  if (selection.bookCount > 0)
                    Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        child: Row(children: [
                          Expanded(
                              child: TextButton(
                                  onPressed: _review,
                                  child: Text(l.librarySelected(
                                      selection.bookCount,
                                      selection.items.length)))),
                          Flexible(
                              child: FilledButton.tonal(
                                  onPressed: selection.bookCount == 2
                                      ? _compare
                                      : null,
                                  child: Text(l.topicRead))),
                        ])),
                ]))));
  }
}
