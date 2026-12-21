import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/thought_thread.dart';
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

// The sync report has only the conflicting rows. Number the whole discussion
// at this passage, just as the reader does, never the list of conflicts.
final _discussionRow =
    FutureProvider.autoDispose.family<ThoughtRow?, BookNote>((ref, note) async {
  final anchors = {note.cfi};
  final rows = await bookNoteDao.selectBookNotesByBookId(note.bookId,
      includeThoughts: true, anchors: anchors);
  return ThoughtThread(ThoughtThread.atSelection(rows, anchors))
      .visible({})
      .where((row) => row.post.id == note.id && row.post.type == note.type)
      .firstOrNull;
});

typedef ThoughtChoice = ({String? text, bool keepAll, HlcTimestamp revision});

Future<void> reviewThought(BuildContext context, ThoughtConflict conflict,
    {ThoughtRow? row}) async {
  final t = L10n.of(context);
  final messenger = ScaffoldMessenger.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final choice = await showDialog<ThoughtChoice>(
      context: context,
      builder: (_) => Consumer(builder: (_, ref, child) {
            final devices = ref.watch(_devices).valueOrNull;
            return ThoughtReviewDialog(
                conflict: conflict,
                row:
                    row ?? ref.watch(_discussionRow(conflict.note)).valueOrNull,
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
      {super.key,
      required this.conflict,
      this.row,
      this.localId,
      this.names = const {}});
  final ThoughtConflict conflict;
  final ThoughtRow? row;
  final String? localId;
  final Map<String, String> names;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final versions = conflict.versions;
    // Keep a single choice for identical versions, but credit every source.
    final groups = <(String?, String?), List<HlcTimestamp>>{};
    for (final stamp in versions.ordered) {
      (groups[versions.identity(stamp)] ??= []).add(stamp);
    }
    final note = conflict.note;
    final post = [
      if (row case final position?)
        position.depth == 0 ? t.thoughtFloor(position.floor) : position.number,
      note.isAiThought
          ? t.thoughtAI
          : note.isThought
              ? t.readerSelf
              : t.thoughtOld,
    ].join(' · ');
    String source(HlcTimestamp stamp) {
      if (stamp.nodeId == localId) return t.thoughtThisDevice;
      final name = names[stamp.nodeId]?.trim() ?? '';
      if (name.isNotEmpty &&
          !versions.heads.keys.any((other) =>
              other.nodeId != stamp.nodeId &&
              names[other.nodeId]?.trim() == name)) {
        return name;
      }
      final label = name.isEmpty ? t.thoughtOtherDevice : name;
      return '$label · ${stamp.nodeId.characters.take(8)}';
    }

    final date = DateFormat('yyyy-MM-dd HH:mm');
    List<Widget> version(List<HlcTimestamp> stamps) {
      final text = versions.heads[stamps.first];
      return [
        const Divider(height: 24),
        Text(post, style: theme.textTheme.labelLarge),
        for (final stamp in stamps)
          Text(
              [
                source(stamp),
                date.format(
                    DateTime.fromMillisecondsSinceEpoch(stamp.wallTimeMs))
              ].join(' · '),
              style: theme.textTheme.labelMedium),
        const SizedBox(height: 6),
        SelectableText(
            text == '' ? t.emptyAnnotation : text ?? t.thoughtDeleted,
            style: theme.textTheme.bodyLarge),
      ];
    }

    Future<void> choose(HlcTimestamp stamp, {bool all = false}) async {
      final text = versions.heads[stamp];
      if (text == null) {
        final yes = await showDialog<bool>(
            context: context,
            // A tombstone contains no former text. Preview only the exact
            // live revisions this decision will remove, without guessing.
            builder: (ctx) => AlertDialog(
                    scrollable: true,
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(t.thoughtConfirmDelete,
                            style: theme.textTheme.titleMedium),
                        for (final stamps in groups.values)
                          if (versions.heads[stamps.first] != null)
                            ...version(stamps),
                      ],
                    ),
                    actions: [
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
                      for (final stamps in groups.values) ...[
                        ...version(stamps),
                        Wrap(
                            alignment: WrapAlignment.end,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              // Keep the source beside the action even when
                              // a long reply has scrolled past its heading.
                              if (versions.heads[stamps.first] != null)
                                Text([post, ...stamps.map(source)].join(' · '),
                                    style: theme.textTheme.labelSmall),
                              TextButton(
                                  onPressed: () => choose(stamps.first),
                                  child: Text(
                                      versions.heads[stamps.first] == null
                                          ? t.commonDelete
                                          : t.thoughtKeep)),
                            ]),
                      ],
                      if (groups.keys.where((e) => e.$1 != null).length > 1)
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
