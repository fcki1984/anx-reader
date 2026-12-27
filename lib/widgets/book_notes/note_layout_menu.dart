import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Playback, page style and other preference writes should not rebuild a
/// long list of notes. All three entry points use the same saved layout.
final noteLayoutProvider = Provider.autoDispose<NoteLayout>((ref) {
  final prefs = Prefs();
  final layout = prefs.noteLayout;
  void refresh() {
    if (prefs.noteLayout != layout) ref.invalidateSelf();
  }

  prefs.addListener(refresh);
  ref.onDispose(() => prefs.removeListener(refresh));
  return layout;
});

class NoteLayoutMenu extends StatelessWidget {
  const NoteLayoutMenu(this.layout, {super.key});
  final NoteLayout layout;

  @override
  Widget build(BuildContext context) {
    final t = L10n.of(context);
    final theme = Theme.of(context);
    final layouts = {
      NoteLayout.cards: (Icons.view_agenda_outlined, t.notesCard),
      NoteLayout.compact: (Icons.view_list_outlined, t.notesCompact),
      NoteLayout.journal: (Icons.auto_stories_outlined, t.notesJournal),
    };
    final (icon, label) = layouts[layout]!;
    return PopupMenuButton<NoteLayout>(
      tooltip: t.notesLayout,
      initialValue: layout,
      onSelected: (next) => Prefs().noteLayout = next,
      itemBuilder: (_) => [
        for (final entry in layouts.entries)
          CheckedPopupMenuItem(
            value: entry.key,
            checked: entry.key == layout,
            child: Text(entry.value.$2),
          ),
      ],
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 48, maxWidth: 140),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: 5),
            Flexible(
                child: Text(label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelLarge
                        ?.copyWith(color: theme.colorScheme.primary))),
            Icon(Icons.arrow_drop_down,
                size: 18, color: theme.colorScheme.primary),
          ]),
        ),
      ),
    );
  }
}
