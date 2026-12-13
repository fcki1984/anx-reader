import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/service/ai/topic_record.dart';
import 'package:flutter/material.dart';

class TopicRecordsSheet extends StatefulWidget {
  const TopicRecordsSheet({super.key});
  @override
  State<TopicRecordsSheet> createState() => _TopicRecordsSheetState();
}

class _TopicRecordsSheetState extends State<TopicRecordsSheet> {
  Future<TopicRecords> _loading = TopicRecordStore.load();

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
                                onTap: () => Navigator.pop(context, item),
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
