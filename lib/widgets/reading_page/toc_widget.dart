import 'package:anx_reader/widgets/reading_page/reader_tabs.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/epub_player.dart';
import 'package:anx_reader/widgets/reading_page/widgets/book_toc.dart';
import 'package:anx_reader/widgets/reading_page/widgets/bookmark.dart';
import 'package:flutter/material.dart';

class TocWidget extends StatelessWidget {
  const TocWidget({
    super.key,
    required this.epubPlayerKey,
    required this.hideAppBarAndBottomBar,
    required this.closeDrawer,
  });

  final GlobalKey<EpubPlayerState> epubPlayerKey;
  final Function hideAppBarAndBottomBar;
  final VoidCallback closeDrawer;

  @override
  Widget build(BuildContext context) => ReaderTabs(
        tabs: [
          Tab(text: L10n.of(context).readingContents),
          Tab(text: L10n.of(context).readingBookmark),
        ],
        children: [
          BookToc(
            epubPlayerKey: epubPlayerKey,
            hideAppBarAndBottomBar: hideAppBarAndBottomBar,
            closeDrawer: closeDrawer,
          ),
          BookmarkWidget(
            epubPlayerKey: epubPlayerKey,
            onNavigate: () {
              hideAppBarAndBottomBar(false);
              closeDrawer();
            },
          ),
        ],
      );
}
