import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/service/ai/thematic_reading.dart';
import 'package:anx_reader/service/book.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/enums/hint_key.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/ai/ai_routing.dart';
import 'package:anx_reader/service/ai/book_discussion.dart';
import 'package:anx_reader/service/ai/book_evidence.dart';
import 'package:anx_reader/service/book_index/book_index.dart';
import 'package:flutter/material.dart';

String scopeName(L10n l, PassageScope scope, bool pdf) => switch (scope) {
      PassageScope.read => l.bookReadScope,
      PassageScope.chapter => pdf ? l.bookPageScope : l.bookChapterScope,
      PassageScope.whole => l.bookWholeScope,
    };

Future<bool> confirmBookQuestion(
    BuildContext context, BookDiscussion turn, bool pdf) async {
  final l = L10n.of(context);
  return confirmSourceRequest(
      context,
      turn.target,
      '${turn.selections == null ? scopeName(l, turn.scope, pdf) : l.bookCompare} · ${l.bookSources} (${turn.sources.length})',
      [
        Text(turn.question),
        if (turn.previous != null)
          Text('${l.bookEvidenceHistory}\n${turn.previous}'),
        if (turn.previousAnswer != null)
          Text('${l.bookPreviousAnswer}\n${turn.previousAnswer}'),
        if (turn.scope == PassageScope.read) Text(l.bookReadHint),
        for (final (i, p) in turn.sources.indexed)
          sourceDetails('[${i + 1}] ${p.chapter}', p),
      ]);
}

Widget sourceDetails(String label, BookPassage p) => ExpansionTile(
    tilePadding: EdgeInsets.zero,
    title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
    children: [SelectableText(p.text)]);

Future<bool> confirmSourceRequest(BuildContext context, AiProvider target,
    String title, List<Widget> details) async {
  final l = L10n.of(context);
  final consent = Prefs().shouldShowHint(HintKey.aiDataSharingConsent);
  final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(
                child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                  if (consent) Text(l.aiDataSharingContent),
                  Text(l.bookEvidenceSend),
                  Text('${target.title} · ${target.model}',
                      style: Theme.of(ctx).textTheme.titleSmall),
                  ...details,
                ])),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(l.commonCancel)),
              FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(l.inlineCompanionSend)),
            ],
          ));
  if (ok != true || !context.mounted) return false;
  final current = resolveAiProvider(loadAiProviders(), AiScenario.book,
      override: AiRoute(providerId: target.id, model: target.model));
  if (current == null ||
      current.url != target.url ||
      current.protocol != target.protocol) {
    throw StateError('AI destination changed');
  }
  if (consent) Prefs().setShowHint(HintKey.aiDataSharingConsent, false);
  return true;
}

class BookEvidenceView extends StatelessWidget {
  const BookEvidenceView(
      {super.key, required this.evidence, required this.book, this.onOpen});
  final BookEvidence evidence;
  final Future<Book?> Function() book;
  final ValueChanged<BookPassage>? onOpen;

  static Future<void> preview(
    BuildContext context,
    BookCitation citation, {
    required Future<Book?> Function() book,
    ValueChanged<BookPassage>? onOpen,
  }) async {
    final l = L10n.of(context);
    Future<BookPassage?> lookup() async {
      final match = await book();
      if (match == null) return null;
      return BookIndex.instance
          .resolve(match, citation.locator, citation.digest);
    }

    final result = lookup();
    final selected = await showModalBottomSheet<BookPassage>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
          child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
              child: FutureBuilder<BookPassage?>(
                  future: result,
                  builder: (ctx, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const LinearProgressIndicator();
                    }
                    final p = snapshot.data;
                    if (p == null || citation.quote(p) == null)
                      return Text(l.bookEvidenceMissing);
                    final theme = Theme.of(ctx);
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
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
                                    text: p.text.substring(0, citation.start)),
                                TextSpan(
                                    text: citation.quote(p),
                                    style: TextStyle(
                                        backgroundColor:
                                            theme.colorScheme.primaryContainer,
                                        color: theme
                                            .colorScheme.onPrimaryContainer)),
                                TextSpan(text: p.text.substring(citation.end)),
                              ])),
                          if (onOpen != null)
                            Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: TextButton.icon(
                                    icon: const Icon(Icons.menu_book_outlined),
                                    onPressed: () => Navigator.pop(ctx, p),
                                    label: Text(l.bookEvidenceOpen))),
                        ]);
                  }))),
    );
    if (context.mounted && selected != null) onOpen?.call(selected);
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final scope = PassageScope.values.byName(evidence.scope);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      const Divider(),
      Text(
          evidence.citations.first.source != null
              ? l.topicSource
              : '${l.bookSources} · ${scopeName(l, scope, !evidence.citations.first.locator.startsWith('epubcfi('))}',
          style: Theme.of(context).textTheme.labelMedium),
      for (final c in evidence.citations)
        if (c.source != null)
          TopicCitationButton(citation: c)
        else
          TextButton.icon(
              style: TextButton.styleFrom(
                  alignment: Alignment.centerLeft, padding: EdgeInsets.zero),
              icon: const Icon(Icons.format_quote_outlined, size: 16),
              onPressed: () => preview(context, c, book: book, onOpen: onOpen),
              label: Text('[${c.number}] ${c.chapter}',
                  maxLines: 2, overflow: TextOverflow.ellipsis)),
    ]);
  }
}

class TopicCitationButton extends ConsumerWidget {
  const TopicCitationButton({super.key, required this.citation});
  final BookCitation citation;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final source = citation.source!;
    return TextButton.icon(
      style: TextButton.styleFrom(alignment: Alignment.centerLeft),
      icon: const Icon(Icons.format_quote_outlined, size: 17),
      label: Text('[${citation.number}] ${source.title} · ${citation.chapter}',
          maxLines: 2, overflow: TextOverflow.ellipsis),
      onPressed: () async {
        final found = resolveTopicBook(source);
        await BookEvidenceView.preview(context, citation,
            book: () => found,
            onOpen: (p) async {
              final book = await found;
              if (context.mounted && book != null) {
                await pushToReadingPage(ref, context, book, cfi: p.locator);
              }
            });
      },
    );
  }
}
