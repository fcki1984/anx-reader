import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/book_notes.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/thought_conflicts.dart';
import 'package:anx_reader/service/sync/v2/hlc.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

final pendingThoughtsProvider = FutureProvider.autoDispose((ref) async {
  final sub = bookNoteDao.changesFor(null).listen((_) => ref.invalidateSelf());
  ref.onDispose(sub.cancel);
  return bookNoteDao.thoughtReviews();
});

final _devices = FutureProvider.autoDispose((ref) async {
  final sync = ref.read(syncProvider.notifier);
  final local = await sync.getLocalDeviceId();
  final peers = await sync.listKnownDevices();
  return (
    local: local,
    names: {for (final peer in peers) peer.deviceId: peer.deviceName}
  );
});

typedef ThoughtChoice = ({String? text, bool keepAll, HlcTimestamp revision});

Future<void> reviewThought(
    BuildContext context, ThoughtConflict conflict) async {
  final t = L10n.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final choice = await showDialog<ThoughtChoice>(
      context: context,
      builder: (_) => Consumer(builder: (_, ref, child) {
            final devices = ref.watch(_devices).valueOrNull;
            return ThoughtReviewDialog(
                conflict: conflict,
                localId: devices?.local,
                names: devices?.names ?? const {});
          }));
  if (choice == null || !context.mounted) return;
  try {
    await bookNoteDao.resolveThought(conflict, choice.text,
        keepAll: choice.keepAll, revision: choice.revision);
    if (!context.mounted) return;
    container.invalidate(bookNotesControllerProvider);
    messenger.showSnackBar(SnackBar(content: Text(t.thoughtHandled)));
  } catch (e) {
    if (!context.mounted) return;
    container.invalidate(pendingThoughtsProvider);
    messenger.showSnackBar(SnackBar(
        content: Text(e is StateError
            ? t.thoughtReviewFirst
            : t.inlineCompanionSaveFailed)));
  }
}

class ThoughtReviewDialog extends StatelessWidget {
  const ThoughtReviewDialog(
      {super.key, required this.conflict, this.localId, this.names = const {}});
  final ThoughtConflict conflict;
  final String? localId;
  final Map<String, String> names;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final versions = conflict.versions;
    final texts = <(String?, String?)>{};
    final entries =
        versions.ordered.where((s) => texts.add(versions.identity(s))).toList();
    Future<void> choose(HlcTimestamp stamp, {bool all = false}) async {
      final text = versions.heads[stamp];
      if (text == null) {
        final yes = await showDialog<bool>(
            context: context,
            builder: (ctx) =>
                AlertDialog(content: Text(t.thoughtConfirmDelete), actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(t.commonCancel)),
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(t.commonDelete))
                ]));
        if (yes != true || !context.mounted) return;
      }
      Navigator.pop(context, (text: text, keepAll: all, revision: stamp));
    }

    return Dialog(
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: SingleChildScrollView(
                padding: const EdgeInsets.all(18),
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(children: [
                        Expanded(
                            child: Text(t.thoughtReview,
                                style: theme.textTheme.titleLarge)),
                        const CloseButton()
                      ]),
                      Text(
                          [conflict.title, conflict.note.chapter]
                              .where((s) => s.isNotEmpty)
                              .join(' · '),
                          style: theme.textTheme.labelLarge),
                      const SizedBox(height: 6),
                      SelectableText(conflict.note.content,
                          style: theme.textTheme.bodyMedium
                              ?.copyWith(color: theme.colorScheme.primary)),
                      const SizedBox(height: 10),
                      Text(t.thoughtReviewHelp,
                          style: theme.textTheme.bodySmall),
                      for (final stamp in entries) ...[
                        const Divider(height: 24),
                        Text(
                            [
                              stamp.nodeId == localId
                                  ? t.thoughtThisDevice
                                  : names[stamp.nodeId] ?? t.thoughtOtherDevice,
                              DateFormat('yyyy-MM-dd HH:mm').format(
                                  DateTime.fromMillisecondsSinceEpoch(
                                      stamp.wallTimeMs))
                            ].join(' · '),
                            style: theme.textTheme.labelMedium),
                        const SizedBox(height: 6),
                        SelectableText(
                            versions.heads[stamp] == ''
                                ? t.emptyAnnotation
                                : versions.heads[stamp] ?? t.thoughtDeleted,
                            style: theme.textTheme.bodyLarge),
                        Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: TextButton(
                                onPressed: () => choose(stamp),
                                child: Text(versions.heads[stamp] == null
                                    ? t.commonDelete
                                    : t.thoughtKeep))),
                      ],
                      if (texts.where((e) => e.$1 != null).length > 1)
                        FilledButton.tonal(
                            onPressed: () =>
                                choose(versions.primary, all: true),
                            child: Text(t.thoughtKeepAll,
                                textAlign: TextAlign.center)),
                      TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(t.thoughtReviewLater)),
                    ]))));
  }
}

class ThoughtReviewList extends StatelessWidget {
  const ThoughtReviewList({super.key, required this.reviews});
  final List<ThoughtConflict> reviews;
  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final groups = <int, List<ThoughtConflict>>{};
    for (final item in reviews) {
      groups.putIfAbsent(item.note.bookId, () => []).add(item);
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final items in groups.values)
        ExpansionTile(
            tilePadding: EdgeInsets.zero,
            leading: const Icon(Icons.rate_review_outlined),
            title: Text(items.first.title,
                maxLines: 2, overflow: TextOverflow.ellipsis),
            subtitle: Text('${t.thoughtPending} · ${items.length}'),
            children: [
              for (final item in items)
                ListTile(
                    title: Text(item.note.chapter,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text(item.note.content,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => reviewThought(context, item))
            ])
    ]);
  }
}
