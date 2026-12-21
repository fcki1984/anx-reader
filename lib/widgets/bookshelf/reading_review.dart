import 'package:anx_reader/service/book_player/text_replacement.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data_sync.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

class ReadingReview extends ConsumerWidget {
  const ReadingReview({super.key, required this.conflict});
  final ReadingConflict conflict;

  Future<void> _review(BuildContext context, WidgetRef ref) async {
    final l = L10n.of(context);
    final (:account, :kind, :id, :versions, :local) = conflict;
    final options = {
      local: versions.ordered.firstWhere((s) => versions.heads[s] == local),
      for (final stamp in versions.ordered.reversed)
        versions.heads[stamp]: stamp
    };
    final rules = kind == ReadingData.replacements
        ? TextReplacement.load()
        : const <TextReplacement>[];
    final at = rules.indexWhere((r) => r.id == id);
    final choice = await showDialog<int>(
        context: context,
        builder: (ctx) {
          final theme = Theme.of(ctx);
          return AlertDialog(
            title: Text(kind.label(l)),
            scrollable: true,
            content: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(l.syncReadingReview),
                  if (kind == ReadingData.replacements) ...[
                    const SizedBox(height: 12),
                    Text(at < 0 ? l.syncRuleRestored : l.syncRuleOrder),
                    if (at >= 0)
                      for (final i in [at - 1, at, at + 1])
                        if (i >= 0 && i < rules.length)
                          Text(
                              '${i + 1}. ${rules[i].enabled ? "✓" : "–"} ${rules[i].find} → ${rules[i].replacement}',
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: i == at
                                  ? theme.textTheme.titleSmall?.copyWith(
                                      color: theme.colorScheme.primary)
                                  : theme.textTheme.bodySmall),
                  ],
                  for (final (index, v) in options.keys.indexed)
                    Container(
                      margin: const EdgeInsets.only(top: 12),
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: v == local
                            ? theme.colorScheme.primaryContainer
                            : theme.colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                                '${v == local ? l.syncReadingHere : l.syncReadingPeer}  ·  ${DateFormat.yMd().add_Hm().format(DateTime.fromMillisecondsSinceEpoch(options[v]!.wallTimeMs))}',
                                style: theme.textTheme.labelLarge),
                            const SizedBox(height: 8),
                            SelectableText(kind.describe(id, v, l)),
                            Align(
                                alignment: AlignmentDirectional.centerEnd,
                                child: TextButton(
                                    onPressed: () => Navigator.pop(ctx, index),
                                    child: Text(v == null
                                        ? l.syncReadingRemove
                                        : l.syncReadingChoose)))
                          ]),
                    ),
                ]),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(l.commonCancel))
            ],
          );
        });
    if (!context.mounted || choice == null || !kind.allowed(account)) return;
    try {
      await ref
          .read(syncProvider.notifier)
          .chooseReadingVersion(conflict, options.keys.elementAt(choice));
    } catch (_) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.syncReadingStale)));
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = L10n.of(context);
    final kind = conflict.kind;
    if (!kind.allowed(conflict.account)) return const SizedBox.shrink();
    return Card(
        child: ListTile(
      leading: const Icon(Icons.difference_outlined),
      title: Text('${kind.label(l)} · ${l.syncV2PendingTab}'),
      subtitle: Text(
          kind.describe(
              conflict.id, conflict.local ?? conflict.versions.visible, l),
          maxLines: 2,
          overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right),
      onTap: ref.watch(syncProvider.select((s) => s.isSyncing))
          ? null
          : () => _review(context, ref),
    ));
  }
}
