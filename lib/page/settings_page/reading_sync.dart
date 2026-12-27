import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/service/book_player/epub_outline.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/service/sync/v2/reading_data.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class ReadingSyncPage extends ConsumerStatefulWidget {
  const ReadingSyncPage({super.key});
  @override
  ConsumerState<ReadingSyncPage> createState() => _ReadingSyncPageState();
}

class _ReadingSyncPageState extends ConsumerState<ReadingSyncPage> {
  Future<void> _toggle(ReadingData kind, String scope, bool enabled) async {
    final l = L10n.of(context);
    if (enabled && kind == ReadingData.memories) {
      final consent = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
                title: Text(kind.label(l)),
                content: Text(l.syncReadingMemoryInfo),
                actions: [
                  TextButton(
                      onPressed: () => Navigator.pop(ctx, false),
                      child: Text(l.commonCancel)),
                  FilledButton(
                      onPressed: () => Navigator.pop(ctx, true),
                      child: Text(l.syncReadingConfirm)),
                ],
              ));
      if (!mounted || consent != true) return;
    }
    try {
      await kind.enable(scope, enabled);
      if (!mounted) return;
      ref.invalidate(readingConflictsProvider);
      setState(() {});
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(l.commonFailed)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = L10n.of(context);
    final theme = Theme.of(context);
    return Scaffold(
        appBar: AppBar(title: Text(l.syncReadingData)),
        body: ListenableBuilder(
          listenable: Prefs(),
          builder: (context, _) {
            final scope = ReadingData.account;
            Widget toggle(ReadingData kind, {String? hint}) =>
                SwitchListTile.adaptive(
                  title: Text(kind.label(l)),
                  subtitle: hint == null ? null : Text(hint),
                  value: scope != null && kind.allowed(scope),
                  onChanged: scope == null
                      ? null
                      : (value) => _toggle(kind, scope, value),
                );
            Widget note(String text) => Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(text,
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant)));
            return ListView(
                padding: const EdgeInsets.symmetric(vertical: 12),
                children: [
                  note(l.syncReadingScope),
                  toggle(ReadingData.roles),
                  toggle(ReadingData.skills),
                  note(l.syncReadingDefinitions),
                  const Divider(),
                  toggle(ReadingData.chapters),
                  if (scope != null &&
                      ReadingData.chapters.allowed(scope) &&
                      Prefs()
                          .prefs
                          .getKeys()
                          .any((key) => key.startsWith('localEpubOutline.')))
                    FutureBuilder(
                        future: BookDao().selectNotDeleteBooks(),
                        builder: (ctx, snap) {
                          if (snap.hasError) return note(l.commonFailed);
                          if (!snap.hasData) return const SizedBox.shrink();
                          final changed = EpubOutline.outdatedRules(snap.data!);
                          if (changed.isEmpty) return const SizedBox.shrink();
                          return ExpansionTile(
                              title: Text(l.syncOutlineReview),
                              trailing: Text('${changed.length} ▾'),
                              children: [
                                note(l.syncOutlineHint),
                                for (final book in changed)
                                  ListTile(
                                      title: Text(book.title),
                                      subtitle: Text(book.rule)),
                              ]);
                        }),
                  toggle(ReadingData.replacements),
                  note(l.syncReadingRulesInfo),
                  toggle(ReadingData.glossaries),
                  const Divider(),
                  toggle(ReadingData.corrections, hint: l.syncReadingOcrInfo),
                  toggle(ReadingData.memories, hint: l.syncReadingMemoryInfo),
                ]);
          },
        ));
  }
}
