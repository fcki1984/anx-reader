import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/book_notes/book_notes_list.dart';
import 'package:anx_reader/widgets/book_notes/note_layout_menu.dart';
import 'package:anx_reader/widgets/book_notes/note_source.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/service/book_index/book_passage.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';

import 'package:anx_reader/models/book.dart';

class ReadingNotes extends ConsumerWidget {
  const ReadingNotes({super.key, required this.book, this.onOpenSource});
  final ValueChanged<BookNote>? onOpenSource;

  final Book book;

  Future<void> _openEpubSource(BookNote note) async {
    final player = epubPlayerKey.currentState;
    if (player == null || player.book.id != book.id) return;
    readingPageKey.currentState?.hideBottomBar();
    final text = noteSourceText(note);
    if (text == null) {
      player.goToCfi(note.cfi);
    } else {
      final found = await player.showBookPassage(
          BookPassage(text: text, chapter: note.chapter, locator: note.cfi));
      if (!found &&
          player.mounted &&
          ModalRoute.isCurrentOf(player.context) == true) {
        AnxToast.show(L10n.of(player.context).bookPassageUnavailable);
      }
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final layout = ref.watch(noteLayoutProvider);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16.0),
      height: MediaQuery.sizeOf(context).height * .65,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            Expanded(
              child: Text(L10n.of(context).navBarNotes,
                  style: const TextStyle(
                      fontSize: 28,
                      fontFamily: 'SourceHanSerif',
                      fontWeight: FontWeight.bold)),
            ),
            NoteLayoutMenu(layout),
          ]),
          const Divider(),
          if (!book.isPdf)
            StatefulBuilder(
                builder: (context, update) => SwitchListTile.adaptive(
                      contentPadding: EdgeInsets.zero,
                      title: Text(L10n.of(context).thoughtCounts),
                      value: Prefs().prefs.getBool('showThoughtCounts') ?? true,
                      onChanged: (value) async {
                        await Prefs().prefs.setBool('showThoughtCounts', value);
                        if (context.mounted) update(() {});
                        epubPlayerKey.currentState?.refreshThoughts();
                      },
                    )),
          Expanded(
            child: BookNotesList(
                book: book,
                reading: true,
                layout: layout,
                onOpenSource: onOpenSource ?? _openEpubSource),
          ),
        ],
      ),
    );
  }
}
