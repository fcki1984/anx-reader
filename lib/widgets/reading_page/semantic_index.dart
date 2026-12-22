import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/settings_page/embedding_settings.dart';
import 'package:anx_reader/page/settings_page/cloud_indexes.dart';
import 'package:anx_reader/service/book_index/reader_search.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:anx_reader/service/book_index/vector_jobs.dart';
import 'package:anx_reader/service/sync/v2/vector_cloud.dart';
import 'package:flutter/material.dart';

String? semanticStatusMessage(L10n l, SemanticStatus? status) =>
    switch (status) {
      SemanticStatus.missingFile => l.indexMissingFile,
      SemanticStatus.missingModel => l.lookupModelMissing,
      SemanticStatus.disabled => l.lookupModelDisabled,
      SemanticStatus.incomplete => l.lookupIndexIncomplete,
      SemanticStatus.editionChanged => l.lookupEditionChanged,
      SemanticStatus.modelChanged => l.lookupModelChanged,
      SemanticStatus.unavailable => l.indexUnavailable,
      SemanticStatus.ready || null => null,
    };

Future<void> showReaderIndex(BuildContext context, Book book) =>
    showDialog<void>(
        context: context,
        builder: (_) => ReaderIndex(book: book, dialog: true));

/// Read counters only when the menu opens. Subscribe to the same worker as
/// the library index page, including jobs started outside this reader.
class ReaderIndex extends StatefulWidget {
  const ReaderIndex(
      {super.key,
      required this.book,
      this.dialog = false,
      this.model = selectedLocalModel});
  final Book book;
  final bool dialog;
  final Future<LocalModel?> Function() model;
  @override
  State<ReaderIndex> createState() => _ReaderIndexState();
}

class _ReaderIndexState extends State<ReaderIndex> {
  final job = LocalIndex.instance;
  final batch = VectorJobs.instance;
  LocalModel? model;
  SemanticStatus? status;
  int done = 0, total = 0;
  bool loading = true, failed = false;
  int revision = 0;

  @override
  void initState() {
    super.initState();
    batch.addListener(_changed);
    job.addListener(_changed);
    _load();
  }

  @override
  void dispose() {
    batch.removeListener(_changed);
    job.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!job.busy && !batch.running) _load();
    setState(() {});
  }

  Future<void> _load() async {
    final token = ++revision;
    final current =
        await ReaderMatches.semanticIndex(widget.book, model: widget.model);
    if (!mounted || token != revision) return;
    setState(() {
      model = current.model;
      done = current.done;
      total = current.total;
      status = current.status;
      loading = false;
    });
  }

  Future<void> _buildIndex() async {
    if (job.busy || batch.running || model == null) return;
    setState(() => failed = false);
    try {
      await batch.build([widget.book], model);
      if (mounted && !batch.paused && batch.error != null) {
        setState(() => failed = true);
      }
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final active = job.active(widget.book, model);
    final n = active ? job.total : total;
    final count = active ? job.done : done;
    final percentage = n > 0 ? 100 * count ~/ n : 0;
    final busy = batch.running || job.busy;
    final complete = n > 0 && n == count;
    if (!widget.dialog) {
      return Row(children: [
        const Icon(Icons.manage_search_outlined),
        const SizedBox(width: 14),
        Flexible(child: Text(l.readerSemanticIndex)),
        // PopupMenuButton rounds intrinsic width to 56 px steps. Reserve
        // the complete counter before the asynchronous lookup returns.
        const SizedBox(width: 8),
        Stack(alignment: AlignmentDirectional.centerEnd, children: [
          const ExcludeSemantics(
              child: Opacity(opacity: 0, child: Text('100%'))),
          if (model != null && !loading) Text('$percentage%'),
        ]),
      ]);
    }
    return AlertDialog(
      scrollable: true,
      title: Text(l.readerSemanticIndex),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(widget.book.title, maxLines: 2, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 12),
          if (loading)
            const LinearProgressIndicator()
          else if (model == null)
            Text(semanticStatusMessage(l, status) ?? l.indexUnavailable)
          else ...[
            Text(model!.title),
            if (!active &&
                (status == SemanticStatus.editionChanged ||
                    status == SemanticStatus.modelChanged))
              Text(semanticStatusMessage(l, status)!),
            const SizedBox(height: 8),
            LinearProgressIndicator(
                value: n == 0 && busy
                    ? null
                    : n == 0
                        ? 0
                        : count / n),
            Text(n > 0 ? '$percentage% · $count / $n' : '0%'),
            if (failed && !complete) Text(l.bookIndexError),
            if (busy && !active && batch.active != widget.book.title)
              Text(l.bookVectorBusy),
            if (!complete && VectorSettings.enabled && VectorSettings.upload)
              Text(l.vectorSendHint),
          ],
          if (vectorAccount case final account?) Text(account),
          Wrap(children: [
            TextButton(
                onPressed: busy
                    ? null
                    : () async {
                        await Navigator.push(
                            context,
                            MaterialPageRoute<void>(
                                builder: (_) => const CloudIndexesPage()));
                        if (mounted) await _load();
                      },
                child: Text(l.vectorCloud)),
            if (!loading && model != null && VectorSettings.enabled)
              TextButton(
                  onPressed: busy
                      ? null
                      : () => transferBookIndex(context, widget.book, model!,
                          upload: complete),
                  child: Text(complete ? l.vectorUpload : l.vectorDownload)),
          ]),
          if (batch.singleBook == widget.book.id &&
              batch.currentModel == model &&
              batch.action != VectorAction.build)
            const IndexTaskCard(),
        ],
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(MaterialLocalizations.of(context).closeButtonLabel)),
        if (status == SemanticStatus.disabled ||
            status == SemanticStatus.missingModel)
          FilledButton(
              onPressed: () {
                final navigator = Navigator.of(context);
                navigator.pop();
                navigator.push(MaterialPageRoute<void>(
                    builder: (_) => const EmbeddingSettingsPage()));
              },
              child: Text(l.embeddingSettingsTitle))
        else if (active &&
            batch.total == 1 &&
            batch.action == VectorAction.build)
          FilledButton(
              onPressed: batch.pausing ? null : batch.pause,
              child: Text(l.bookVectorPause))
        else if (!loading && model != null && !complete)
          FilledButton(
              onPressed: busy ? null : _buildIndex,
              child:
                  Text(count > 0 ? l.bookVectorContinue : l.bookVectorBuild)),
      ],
    );
  }
}
