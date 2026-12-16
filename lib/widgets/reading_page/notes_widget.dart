import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/widgets/book_notes/book_notes_list.dart';
import 'package:anx_reader/widgets/reading_page/widget_title.dart';
import 'package:flutter/material.dart';

import 'package:anx_reader/models/book.dart';

class ReadingNotes extends StatelessWidget {
  const ReadingNotes({super.key, required this.book});

  final Book book;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16.0),
      height: MediaQuery.sizeOf(context).height * .65,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          widgetTitle(L10n.of(context).navBarNotes, null),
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
                book: book, reading: true, layout: Prefs().noteLayout),
          ),
        ],
      ),
    );
  }
}
