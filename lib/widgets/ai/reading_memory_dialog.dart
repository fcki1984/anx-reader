import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

Future<Set<String>?> chooseReadingMemories(
    BuildContext context, Book book, Set<String> previous) async {
  final t = L10n.of(context);
  final selected = Set.of(previous);
  final entries = await ReadingMemory.list(book);
  if (!context.mounted) return null;
  return showDialog<Set<String>>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, update) {
            selected.retainAll(
                entries.where((m) => m.available).map((m) => m.token));
            return AlertDialog(
                title: Text(t.readerMemory),
                scrollable: true,
                insetPadding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 24),
                content: SizedBox(
                    width: 460,
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(book.title,
                              style: Theme.of(ctx).textTheme.titleSmall),
                          const SizedBox(height: 6),
                          Text(
                              entries.isEmpty
                                  ? t.readerMemoryNone
                                  : t.readerMemoryScope,
                              style: Theme.of(ctx).textTheme.bodySmall),
                          for (final entry in entries) ...[
                            const Divider(),
                            Text(
                              [
                                entry.source.chapter,
                                DateFormat('yyyy-MM-dd HH:mm')
                                    .format(entry.savedAt),
                                ...entry.tags.map((tag) => '#$tag'),
                                if (!entry.confirmed)
                                  t.readerMemoryChanged
                                else if (entry.paused)
                                  t.aiMemoryPaused,
                              ].where((s) => s.isNotEmpty).join(' · '),
                              style: Theme.of(ctx).textTheme.bodySmall,
                            ),
                            CheckboxListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(entry.text),
                                value: selected.contains(entry.token),
                                onChanged: !entry.available
                                    ? null
                                    : (checked) => update(() {
                                          if (checked == true) {
                                            selected.add(entry.token);
                                          } else {
                                            selected.remove(entry.token);
                                          }
                                        })),
                          ]
                        ])),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: Text(t.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, selected),
                      child: Text(t.commonConfirm))
                ]);
          }));
}
