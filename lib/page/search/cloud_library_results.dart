import 'dart:io';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/book.dart';
import 'package:anx_reader/service/book_index/cloud_library_search.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class CloudLibraryResults extends ConsumerStatefulWidget {
  const CloudLibraryResults(
      {super.key,
      required this.job,
      required this.semantic,
      required this.onSemantic,
      required this.onSubmit,
      required this.onStop});

  final CloudLibrarySearch? job;
  final bool semantic;
  final ValueChanged<bool> onSemantic;
  final VoidCallback? onSubmit;
  final VoidCallback onStop;

  @override
  ConsumerState<CloudLibraryResults> createState() =>
      _CloudLibraryResultsState();
}

class _CloudLibraryResultsState extends ConsumerState<CloudLibraryResults> {
  bool _opening = false;

  Future<void> _preview(CloudPassage hit) async {
    final job = widget.job;
    if (_opening || job == null || !job.current) return;
    _opening = true;
    bool active() => job == widget.job && job.current;
    try {
      final book = await hit.localBook();
      final downloaded = book != null && await File(book.fileFullPath).exists();
      if (!mounted || !active()) return;
      final l = L10n.of(context);
      final open = await showModalBottomSheet<bool>(
        context: context,
        useSafeArea: true,
        showDragHandle: true,
        isScrollControlled: true,
        builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('${hit.title} · ${hit.chapter}',
                  style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              SelectableText(hit.text),
              const SizedBox(height: 12),
              if (book == null)
                Text(l.libraryCloudPreviewOnly)
              else
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child:
                      Text(downloaded ? l.libraryOpen : l.libraryCloudDownload),
                ),
            ]),
          ),
        ),
      );
      if (!mounted || !active() || open != true || book == null) return;
      if (!downloaded &&
          !await ref.read(syncProvider.notifier).downloadBook(book)) return;
      if (!mounted || !active()) return;
      final current = await hit.localBook();
      final passage = current == null ? null : await hit.resolve(current);
      if (!mounted || !active()) return;
      if (current == null || passage == null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.libraryCloudPreviewOnly)));
        return;
      }
      await pushToReadingPage(ref, context, current,
          cfi: passage.locator, resumeAtCfi: true, targetText: passage.text);
    } catch (_) {
      if (mounted && active()) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(L10n.of(context).libraryCloudPreviewOnly)));
      }
    } finally {
      _opening = false;
    }
  }

  Widget _hit(CloudPassage passage) => Card.filled(
        child: ListTile(
          title: Text('${passage.title} · ${passage.chapter}',
              maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle:
              Text(passage.text, maxLines: 4, overflow: TextOverflow.ellipsis),
          onTap: () => _preview(passage),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final job = widget.job;
    final l = L10n.of(context);
    final busy = job?.loading == true;
    final style = Theme.of(context).textTheme.titleSmall;
    return SafeArea(
        child: Center(
            child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 820),
      child: ListView(padding: const EdgeInsets.all(16), children: [
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Flexible(
              child: FilterChip(
            label: Text(l.librarySimilar, overflow: TextOverflow.ellipsis),
            selected: widget.semantic,
            onSelected: busy ? null : widget.onSemantic,
          )),
          if (busy)
            OutlinedButton(onPressed: widget.onStop, child: Text(l.libraryStop))
          else
            FilledButton.icon(
                onPressed: widget.onSubmit,
                icon: const Icon(Icons.search, size: 18),
                label: Text(l.contextMenuSearch)),
        ]),
        const SizedBox(height: 8),
        if (job == null)
          Text(l.libraryCloudHint)
        else if (!job.current)
          Text(l.libraryCloudUnavailable)
        else ...[
          if (busy) const LinearProgressIndicator(),
          if (job.failed) Text(l.libraryCloudUnavailable),
          if (!job.failed && (!busy || job.total > 0)) ...[
            Text(l.libraryCloudCoverage(job.indexed, job.total)),
            if (job.partial) Text(l.libraryCloudPartial),
          ],
          if (job.direct.isNotEmpty || (!busy && !job.failed)) ...[
            const SizedBox(height: 14),
            Text(l.libraryExactLabel, style: style),
            if (job.direct.isEmpty) Text(l.libraryNoMatches),
            for (final hit in job.direct) _hit(hit),
          ],
          if (job.hasMore && !busy)
            TextButton(
                onPressed: () => job.run(() {
                      if (mounted && widget.job == job) setState(() {});
                    }),
                child: Text(l.more)),
          if (job.semantic && (!busy || job.semanticFailed)) ...[
            const SizedBox(height: 14),
            Text(l.librarySimilar, style: style),
            if (job.semanticBooks != null && job.semanticTotal != null)
              Text(l.librarySemanticCoverage(
                  job.semanticFailed ? 0 : job.semanticBooks!,
                  job.semanticBooks!,
                  job.semanticTotal!)),
            if (job.semanticFailed)
              Text(l.libraryCloudSemanticMissing)
            else if (job.related.isEmpty && !job.failed)
              Text(l.libraryNoMatches),
            for (final hit in job.related) _hit(hit),
          ],
        ],
      ]),
    )));
  }
}
