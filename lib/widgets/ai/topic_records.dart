import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:anx_reader/service/ai/ai_history.dart';
import 'package:anx_reader/utils/ai_reasoning_parser.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class TopicRecordsSheet extends StatefulWidget {
  const TopicRecordsSheet({super.key, required this.history});
  final List<AiChatHistoryEntry> history;
  @override
  State<TopicRecordsSheet> createState() => _TopicRecordsSheetState();
}

class _TopicRecordsSheetState extends State<TopicRecordsSheet> {
  Future<TopicRecords> _loading = TopicRecordStore.load();

  Future<void> _showRecord(TopicRecord record) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final answers = widget.history.where(record.includesChat);
    final reply = answers.firstOrNull?.messages[1];
    final answer = reply == null
        ? ''
        : chatAnswerForContext(chatMessageDisplayContent(reply));
    final selections = [record.a, record.b];
    final passages =
        selections.map((s) => s.restore().catchError((_) => null)).toList();

    String? feedback;
    var busy = false;
    Future<void> export(BuildContext ctx, StateSetter update,
        {required bool copy}) async {
      update(() {
        busy = true;
        feedback = null;
      });
      try {
        // Reuse the exact passages displayed, including any missing sources.
        final sources = await Future.wait(passages);
        if (!ctx.mounted) return;
        final markdown = [
          '# ${record.question}',
          record.savedAt.toIso8601String(),
          if (record.thoughts.isNotEmpty) ...[
            '## ${l.topicNotes}',
            record.thoughts,
          ],
          for (final (i, side) in selections.indexed) ...[
            '## ${side.book.title}',
            if (side.term.isNotEmpty) side.term,
            if (sources[i]?.length != side.anchors.length)
              l.bookEvidenceMissing,
            for (final item in sources[i] ?? const []) ...[
              if (item.chapter.isNotEmpty) '### ${item.chapter}',
              '> ${item.text.replaceAll('\n', '\n> ')}',
            ],
          ],
          if (answer.isNotEmpty) ...[
            '## ${l.topicPastAnswer}',
            answer,
          ],
        ].join('\n\n');
        if (copy) {
          await Clipboard.setData(ClipboardData(text: markdown));
        } else {
          final bytes = utf8.encode(markdown);
          final mobile = Platform.isAndroid || Platform.isIOS;
          final path = await FilePicker.platform.saveFile(
            fileName: 'topic-${record.id}.md',
            bytes: mobile ? bytes : null,
          );
          if (path == null) return;
          if (!mobile) await File(path).writeAsBytes(bytes);
        }
        feedback = copy ? l.notesPageCopied : l.commonSaved;
      } catch (_) {
        feedback = l.commonFailed;
      } finally {
        if (ctx.mounted) update(() => busy = false);
      }
    }

    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(record.question),
        insetPadding: const EdgeInsets.all(16),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (record.thoughts.isNotEmpty) ...[
              Text(l.topicNotes, style: theme.textTheme.titleSmall),
              SelectableText(record.thoughts),
            ],
            for (final (i, side) in selections.indexed) ...[
              const Divider(height: 28),
              Text(side.book.title, style: theme.textTheme.titleMedium),
              if (side.term.isNotEmpty)
                Text(side.term, style: theme.textTheme.labelMedium),
              FutureBuilder(
                  future: passages[i],
                  builder: (_, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const LinearProgressIndicator();
                    }
                    final sources = snapshot.data;
                    return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (sources == null ||
                              sources.length != side.anchors.length)
                            Text(l.bookEvidenceMissing),
                          if (sources != null)
                            for (final item in sources) ...[
                              const SizedBox(height: 8),
                              Text(item.chapter,
                                  style: theme.textTheme.labelLarge),
                              SelectableText(item.text),
                            ]
                        ]);
                  }),
            ],
            if (answer.isNotEmpty) ...[
              const Divider(height: 28),
              Text(l.topicPastAnswer, style: theme.textTheme.titleSmall),
              SelectableText(answer),
            ]
          ],
        ),
        actions: [
          StatefulBuilder(
            builder: (ctx, update) => Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (busy)
                  const SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                else if (feedback != null)
                  Semantics(liveRegion: true, child: Text(feedback!)),
                IconButton(
                  tooltip: l.aiHistoryExportMarkdown,
                  onPressed:
                      busy ? null : () => export(ctx, update, copy: true),
                  icon: const Icon(Icons.copy_outlined),
                ),
                IconButton(
                  tooltip: l.aiHistoryFile,
                  onPressed:
                      busy ? null : () => export(ctx, update, copy: false),
                  icon: const Icon(Icons.save_alt_outlined),
                ),
                const CloseButton(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _remove(TopicRecord record) async {
    final l = L10n.of(context);
    final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
              title: Text(l.topicRemove),
              scrollable: true,
              content: Text('${record.question}\n\n${l.topicRemoveHint}'),
              actions: [
                TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: Text(l.commonCancel)),
                FilledButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: Text(l.commonDelete)),
              ],
            ));
    if (!mounted || confirmed != true) return;
    try {
      await TopicRecordStore.delete(record);
      if (mounted) setState(() => _loading = TopicRecordStore.load());
    } catch (_) {
      if (mounted)
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.commonFailed)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    final dates = MaterialLocalizations.of(context);
    return SafeArea(
        child: FractionallySizedBox(
            heightFactor: .82,
            child: Column(children: [
              ListTile(
                  title:
                      Text(l.topicRecords, style: theme.textTheme.titleLarge),
                  trailing: const CloseButton()),
              Expanded(
                  child: FutureBuilder<TopicRecords>(
                      future: _loading,
                      builder: (ctx, snapshot) {
                        if (snapshot.hasError)
                          return Center(child: Text(l.topicUnreadable));
                        final records = snapshot.data;
                        if (records == null)
                          return const Center(
                              child: CircularProgressIndicator());
                        return ListView.separated(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                            itemCount: records.items.length + 1,
                            separatorBuilder: (_, __) =>
                                const Divider(height: 18),
                            itemBuilder: (context, index) {
                              if (index == 0)
                                return Text(records.unreadable
                                    ? l.topicUnreadable
                                    : records.items.isEmpty
                                        ? l.topicNoRecords
                                        : l.topicLocalHint);
                              final item = records.items[index - 1];
                              final date = dates.formatMediumDate(item.savedAt);
                              final time = dates.formatTimeOfDay(
                                  TimeOfDay.fromDateTime(item.savedAt));
                              return ListTile(
                                contentPadding: EdgeInsets.zero,
                                title: Text(item.question,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis),
                                subtitle: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                          '${item.a.book.title} · ${item.b.book.title}',
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis),
                                      if (item.thoughts.isNotEmpty)
                                        Text(item.thoughts,
                                            maxLines: 2,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.bodyMedium
                                                ?.copyWith(
                                                    color: theme
                                                        .colorScheme.primary)),
                                      const SizedBox(height: 4),
                                      Text(
                                          '$date  $time  ·  A × ${item.a.anchors.length}   B × ${item.b.anchors.length}',
                                          style: theme.textTheme.bodySmall),
                                    ]),
                                onTap: () => _showRecord(item),
                                trailing: IconButton(
                                    tooltip: l.commonDelete,
                                    icon: const Icon(Icons.delete_outline),
                                    onPressed: () => _remove(item)),
                              );
                            });
                      })),
            ])));
  }
}
