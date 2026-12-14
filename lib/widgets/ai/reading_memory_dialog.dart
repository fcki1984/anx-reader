import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/ai/reading_memory.dart';
import 'package:anx_reader/service/ai/reading_question.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

Future<void> manageReadingMemory(
    BuildContext context, Book book, BookNote note) async {
  final t = L10n.of(context);
  final memory = ReadingMemory.read(book, note);
  var labels = memory?.tags.join(' ') ?? '';
  var paused = memory?.paused ?? false;
  final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
          builder: (ctx, update) => AlertDialog(
                  scrollable: true,
                  title: Text(t.readerMemory),
                  content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text([book.title, note.chapter].join(' · '),
                            style: Theme.of(ctx).textTheme.labelLarge),
                        const SizedBox(height: 8),
                        Text(ReadingQuestion.text(note)),
                        const SizedBox(height: 8),
                        Text(t.readerMemoryLocal,
                            style: Theme.of(ctx).textTheme.bodySmall),
                        TextFormField(
                            initialValue: labels,
                            onChanged: (value) => labels = value,
                            maxLength: 100,
                            decoration: InputDecoration(
                                labelText: t.readerMemoryLabels)),
                        if (memory != null) ...[
                          SwitchListTile.adaptive(
                              contentPadding: EdgeInsets.zero,
                              title: Text(t.readerMemoryPause),
                              value: paused,
                              onChanged: (value) =>
                                  update(() => paused = value)),
                          TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: Text(t.readerMemoryForget)),
                        ],
                      ]),
                  actions: [
                    TextButton(
                        onPressed: () => Navigator.pop(ctx),
                        child: Text(t.commonCancel)),
                    FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: Text(t.commonSave))
                  ])));
  if (save == null) return;
  try {
    if (save) {
      await ReadingMemory.save(book, note, labels, paused: paused);
    } else {
      await ReadingMemory.forget(book, note);
    }
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(t.inlineCompanionSaveFailed)));
    }
  }
}

Future<Set<String>?> chooseReadingMemories(
    BuildContext context, Book book, Set<String> previous) async {
  final t = L10n.of(context);
  final selected = Set.of(previous);
  var entries = await ReadingMemory.list(book);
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
                            Row(children: [
                              Expanded(
                                  child: Text(
                                      [
                                        entry.source.chapter,
                                        DateFormat('yyyy-MM-dd HH:mm')
                                            .format(entry.savedAt),
                                        ...entry.tags.map((tag) => '#$tag'),
                                        if (!entry.confirmed)
                                          t.readerMemoryChanged
                                        else if (entry.paused)
                                          t.readerMemoryPause
                                      ].where((s) => s.isNotEmpty).join(' · '),
                                      style:
                                          Theme.of(ctx).textTheme.bodySmall)),
                              IconButton(
                                  tooltip: t.readerMemoryManage,
                                  icon: const Icon(Icons.edit_outlined),
                                  onPressed: () async {
                                    await manageReadingMemory(
                                        ctx, book, entry.source);
                                    final next = await ReadingMemory.list(book);
                                    if (ctx.mounted) {
                                      update(() => entries = next);
                                    }
                                  })
                            ]),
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
