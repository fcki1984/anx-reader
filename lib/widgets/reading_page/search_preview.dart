import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/search_result_model.dart';
import 'package:anx_reader/widgets/reading_page/reader_panel.dart';
import 'package:flutter/material.dart';

Future<bool?> previewReaderMatch(
    BuildContext context, String chapter, SearchResultSubitemModel match) {
  final l = L10n.of(context);
  return showReaderSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(chapter, style: Theme.of(ctx).textTheme.titleMedium),
              const SizedBox(height: 12),
              SelectableText.rich(
                  TextSpan(style: Theme.of(ctx).textTheme.bodyLarge, children: [
                TextSpan(text: match.pre),
                TextSpan(
                    text: match.match,
                    style: TextStyle(
                        color: Theme.of(ctx).colorScheme.primary,
                        fontWeight: FontWeight.bold)),
                TextSpan(text: match.post),
              ])),
              TextButton.icon(
                  icon: const Icon(Icons.arrow_forward),
                  onPressed: () => Navigator.pop(ctx, true),
                  label: Text(l.readerResumeHere)),
            ]))),
  );
}

Future<void> previewReaderMatchAndResume(
  BuildContext context,
  String chapter,
  SearchResultSubitemModel match, {
  required Future<bool> Function() onResume,
}) async {
  final resume = await previewReaderMatch(context, chapter, match);
  if (resume == true && context.mounted) await onResume();
}
